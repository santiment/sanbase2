defmodule Sanbase.Accounts.Deletion.Steps do
  @moduledoc """
  The places a user is deleted from, in the order it happens.

  Access is cut off first, so nothing new is recorded while the rest runs. Postgres is
  last: it holds the ids and the email that the other steps need to find the user.

  Every step can run again after a failure, and finding nothing to delete is a success.
  A step returns `{:ok, detail}` or `{:error, reason}`. Both are stored and shown to the
  admin, so they must not contain personal data.
  """

  import Ecto.Query

  alias Sanbase.Accounts.Ban
  alias Sanbase.Accounts.Deletion.{PostgresData, UserDeletion}
  alias Sanbase.Accounts.User
  alias Sanbase.Email.MailjetApi
  alias Sanbase.FileStore
  alias Sanbase.Insight.{Post, PostImage}
  alias Sanbase.Repo
  alias Sanbase.StripeApi
  alias Sanbase.Utils.Config

  @steps [
    access: "Account access",
    stripe: "Stripe",
    intercom: "Intercom",
    mailjet: "Mailjet",
    posthog: "PostHog",
    google_analytics: "Google Analytics",
    images: "Uploaded images",
    postgres: "Sanbase database"
  ]

  # The steps that change only our own database, so they are safe in every environment
  @local_steps [:access, :postgres]

  def all(), do: @steps
  def keys(), do: Keyword.keys(@steps)
  def external_keys(), do: keys() -- @local_steps
  def name(key), do: Keyword.fetch!(@steps, key)

  @doc "What the step deletes, for the admin who is about to start."
  def description(:access), do: "Block every request and login, end open sessions"
  def description(:stripe), do: "Delete the customer and cards, cancel subscriptions now"
  def description(:intercom), do: "Delete the contact and its conversations"
  def description(:mailjet), do: "Delete the contact from every mailing list"
  def description(:posthog), do: "Delete the person, events and recordings"
  def description(:google_analytics), do: "Request the deletion of everything under the user id"
  def description(:images), do: "Delete the avatar and insight images from S3"
  def description(:postgres), do: "Anonymize comments, then delete the account and all it owns"

  @doc """
  Whether the step must be skipped because this is not production.

  Stage and dev can hold the credentials of the production services, and their user ids
  are the ids of other, real users there.
  """
  def skip?(key) when key in @local_steps, do: false

  def skip?(_key) do
    not Keyword.get(
      Application.get_env(:sanbase, Sanbase.Accounts.Deletion, []),
      :delete_external?,
      Config.module_get(Sanbase, :deployment_env) == "prod"
    )
  end

  @doc "Why the step cannot run, or nil. Known before the deletion starts."
  @spec missing_config(atom()) :: String.t() | nil
  def missing_config(:posthog) do
    if not Sanbase.PostHog.configured?(),
      do: "POSTHOG_PERSONAL_API_KEY and POSTHOG_PROJECT_ID are not set"
  end

  def missing_config(:google_analytics) do
    if not Sanbase.GoogleAnalytics.configured?(),
      do: "GA_PROPERTY_IDS and GA_SERVICE_ACCOUNT_JSON are not set"
  end

  def missing_config(:intercom) do
    if not Sanbase.Intercom.has_intercom_api_key?(), do: "INTERCOM_API_KEY is not set"
  end

  def missing_config(_key), do: nil

  @spec run(atom(), UserDeletion.t(), User.t()) :: {:ok, String.t()} | {:error, String.t()}
  def run(key, %UserDeletion{} = deletion, %User{} = user) do
    case missing_config(key) do
      nil -> do_run(key, deletion, user)
      reason -> {:error, reason}
    end
  end

  defp do_run(:access, _deletion, user) do
    with :ok <- Ban.block_access(user.id, "Account deletion") do
      {:ok, "Access blocked, sessions ended"}
    end
  end

  defp do_run(:stripe, deletion, user) do
    with {:ok, ids} <- stripe_customer_ids(user) do
      # Stored before deleting: a deleted customer is no longer found by email, and the
      # ids are needed later to clean up our copies of the Stripe data
      ids = Enum.uniq(deletion.stripe_customer_ids ++ ids)
      deletion |> UserDeletion.changeset(%{stripe_customer_ids: ids}) |> Repo.update!()

      case each_ok(ids, &StripeApi.delete_customer_by_id/1) do
        :ok when ids == [] -> {:ok, "No customer found"}
        :ok -> {:ok, "Deleted #{count(ids, "customer")}. Past invoices stay in Stripe"}
        {:error, error} -> {:error, error}
      end
    end
  end

  defp do_run(:intercom, _deletion, user) do
    case Sanbase.Intercom.delete_user_data(user.id, user.email) do
      {:ok, 0} ->
        {:ok, "No contact found"}

      {:ok, n} ->
        {:ok, "Deleted #{count(n, "contact")}. Intercom erases all its data within 90 days"}

      {:error, error} ->
        {:error, error}
    end
  end

  defp do_run(:mailjet, _deletion, %User{email: nil}), do: {:ok, "The user has no email"}

  defp do_run(:mailjet, _deletion, user) do
    case MailjetApi.client().delete_contact(user.email) do
      {:ok, :not_found} -> {:ok, "No contact found"}
      {:ok, :deleted} -> {:ok, "Contact anonymized. Its records are erased after 30 days"}
      {:error, error} -> {:error, error}
    end
  end

  defp do_run(:posthog, _deletion, user) do
    case Sanbase.PostHog.delete_user_data(user.id) do
      {:ok, 0} -> {:ok, "No person found"}
      {:ok, _} -> {:ok, "Deletion accepted. Events are erased in PostHog's next batch"}
      {:error, error} -> {:error, error}
    end
  end

  defp do_run(:google_analytics, _deletion, user) do
    with :ok <- Sanbase.GoogleAnalytics.delete_user_data(user.id) do
      {:ok, "Request accepted. Covers only data recorded under the user id"}
    end
  end

  defp do_run(:images, _deletion, user) do
    images = user_images(user)
    avatar_keys = avatar_keys(user)
    total = length(images) + if(avatar_keys == [], do: 0, else: 1)

    with :ok <- each_ok(images, &FileStore.delete_all_versions(&1.file_name, &1.content_hash)),
         :ok <- FileStore.delete_s3_keys(avatar_keys) do
      Repo.delete_all(from(i in PostImage, where: i.id in ^Enum.map(images, & &1.id)))
      {:ok, if(total == 0, do: "No images found", else: "Deleted #{count(total, "image")}")}
    end
  end

  defp do_run(:postgres, deletion, user), do: PostgresData.delete(deletion, user)

  # An invoice raised by hand in Stripe creates a customer we have no id of, so the email
  # is searched too. A customer another user pays with is not this user's to delete.
  defp stripe_customer_ids(user) do
    with {:ok, by_email} <-
           if(user.email, do: StripeApi.customer_ids_by_email(user.email), else: {:ok, []}) do
      of_others =
        from(u in User,
          where: u.stripe_customer_id in ^by_email and u.id != ^user.id,
          select: u.stripe_customer_id
        )
        |> Repo.all()

      {:ok, Enum.uniq(List.wrap(user.stripe_customer_id) ++ (by_email -- of_others))}
    end
  end

  defp user_images(user) do
    avatar_url = if avatar_of_others?(user), do: "", else: user.avatar_url || ""

    from(i in PostImage,
      left_join: p in Post,
      on: p.id == i.post_id,
      where: p.user_id == ^user.id or (i.image_url == ^avatar_url and is_nil(i.post_id)),
      where: not is_nil(i.file_name)
    )
    |> Repo.all()
  end

  # Not every uploaded avatar has a row in `post_images`
  defp avatar_keys(%User{avatar_url: nil}), do: []

  defp avatar_keys(user) do
    recorded? = Repo.exists?(from(i in PostImage, where: i.image_url == ^user.avatar_url))

    if recorded? or avatar_of_others?(user),
      do: [],
      else: FileStore.s3_keys_from_url(user.avatar_url)
  end

  # Users can share one picture, like a default one
  defp avatar_of_others?(user) do
    Repo.exists?(
      from(u in User, where: u.avatar_url == ^(user.avatar_url || "") and u.id != ^user.id)
    )
  end

  defp each_ok(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp count(items, noun) when is_list(items), do: count(length(items), noun)
  defp count(1, noun), do: "1 #{noun}"
  defp count(n, noun), do: "#{n} #{noun}s"
end

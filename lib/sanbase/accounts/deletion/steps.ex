defmodule Sanbase.Accounts.Deletion.Steps do
  @moduledoc """
  The places a user is deleted from, in the order it happens.

  Access is cut off first, so nothing new is recorded while the rest runs. Postgres is
  last: it holds the ids and the email that the other steps need to find the user.

  Every step can run again after a failure, and finding nothing to delete is a success.
  A step returns `{:ok, :deleted | :nothing_found, detail}` or `{:error, reason}`. The
  images step can also return `{:deferred, detail}`: S3 refused to delete the files, so
  their keys are stored and they are deleted later. Results are stored and shown to the
  admin, so they must not contain personal data.

  Google Analytics is not a step: we store no identifier that links a user to its data.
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
    firstpromoter: "FirstPromoter",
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
  def description(:firstpromoter), do: "Delete the affiliate and the referral records"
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

  def missing_config(:intercom) do
    if not Sanbase.Intercom.has_intercom_api_key?(), do: "INTERCOM_API_KEY is not set"
  end

  def missing_config(:firstpromoter) do
    if not Sanbase.Affiliate.FirstPromoterApi.has_api_key?(),
      do: "FIRST_PROMOTER_API_KEY is not set"
  end

  def missing_config(_key), do: nil

  @type outcome :: :deleted | :nothing_found

  @spec run(atom(), UserDeletion.t(), User.t()) ::
          {:ok, outcome(), String.t()} | {:deferred, String.t()} | {:error, String.t()}
  def run(key, %UserDeletion{} = deletion, %User{} = user) do
    case missing_config(key) do
      nil -> do_run(key, deletion, user)
      reason -> {:error, reason}
    end
  end

  defp do_run(:access, _deletion, user) do
    with :ok <- Ban.block_access(user.id, "Account deletion") do
      {:ok, :deleted, "Access blocked, sessions ended"}
    end
  end

  defp do_run(:stripe, deletion, user) do
    with {:ok, ids} <- stripe_customer_ids(user) do
      # Stored before deleting: a deleted customer is no longer found by email, and the
      # ids are needed later to clean up our copies of the Stripe data
      ids = Enum.uniq(deletion.stripe_customer_ids ++ ids)

      with {:ok, _} <- save_customer_ids(deletion, ids),
           :ok <- each_ok(ids, &StripeApi.delete_customer_by_id/1) do
        stripe_result(ids)
      end
    end
  end

  defp do_run(:intercom, _deletion, user) do
    case Sanbase.Intercom.delete_user_data(user.id, user.email) do
      {:ok, 0} ->
        {:ok, :nothing_found, "No contact found"}

      {:ok, n} ->
        {:ok, :deleted,
         "Deleted #{count(n, "contact")}. Intercom erases all its data within 90 days"}

      {:error, error} ->
        {:error, error}
    end
  end

  defp do_run(:mailjet, _deletion, %User{email: nil}),
    do: {:ok, :nothing_found, "The user has no email"}

  defp do_run(:mailjet, _deletion, user) do
    case MailjetApi.client().delete_contact(user.email) do
      {:ok, :not_found} ->
        {:ok, :nothing_found, "No contact found"}

      {:ok, :deleted} ->
        {:ok, :deleted, "Contact anonymized. Its records are erased after 30 days"}

      {:error, error} ->
        {:error, error}
    end
  end

  defp do_run(:posthog, _deletion, user) do
    case Sanbase.PostHog.delete_user_data(user.id) do
      {:ok, 0} -> {:ok, :nothing_found, "No person found"}
      {:ok, _} -> {:ok, :deleted, "Deletion accepted. Events are erased in PostHog's next batch"}
      {:error, error} -> {:error, error}
    end
  end

  defp do_run(:firstpromoter, _deletion, user) do
    case Sanbase.Affiliate.FirstPromoterApi.delete_user_data(user.id, user.email) do
      {:ok, 0} -> {:ok, :nothing_found, "No affiliate or referral found"}
      {:ok, n} -> {:ok, :deleted, "Deleted #{count(n, "record")}"}
      {:error, error} -> {:error, error}
    end
  end

  # When S3 refuses, the S3 keys are stored for `Deletion.delete_pending_files/0` and the
  # deletion goes on. After the user is deleted nothing else leads to the files: the
  # avatar URL is on the user and the images lose their insight.
  defp do_run(:images, deletion, user) do
    images = user_images(user)
    avatar_keys = avatar_keys(user)
    total = length(images) + if(avatar_keys == [], do: 0, else: 1)

    with {:error, reason} <- delete_files(images, avatar_keys) do
      keys = Enum.flat_map(images, &FileStore.s3_keys(&1.file_name, &1.content_hash))

      with {:ok, _} <- save_pending_files(deletion, keys ++ avatar_keys) do
        delete_image_rows(images)
        {:deferred, "#{reason}. #{count(total, "image")} will be deleted when S3 allows it"}
      end
    else
      :ok ->
        delete_image_rows(images)

        if total == 0,
          do: {:ok, :nothing_found, "No images found"},
          else: {:ok, :deleted, "Deleted #{count(total, "image")}"}
    end
  end

  defp do_run(:postgres, deletion, user) do
    with {:ok, detail} <- PostgresData.delete(deletion, user), do: {:ok, :deleted, detail}
  end

  defp delete_files(images, avatar_keys) do
    with :ok <- each_ok(images, &FileStore.delete_all_versions(&1.file_name, &1.content_hash)),
         do: FileStore.delete_s3_keys(avatar_keys)
  end

  defp delete_image_rows(images),
    do: Repo.delete_all(from(i in PostImage, where: i.id in ^Enum.map(images, & &1.id)))

  defp save_pending_files(deletion, keys) do
    keys = Enum.uniq(deletion.pending_files ++ keys)

    case UserDeletion.update_in_own_run(deletion, %{pending_files: keys}) do
      {:ok, deletion} -> {:ok, deletion}
      {:error, :taken_over} -> {:error, "A newer run of the deletion took over"}
    end
  end

  defp save_customer_ids(deletion, ids) do
    case UserDeletion.update_in_own_run(deletion, %{stripe_customer_ids: ids}) do
      {:ok, deletion} -> {:ok, deletion}
      {:error, :taken_over} -> {:error, "A newer run of the deletion took over"}
    end
  end

  defp stripe_result([]), do: {:ok, :nothing_found, "No customer found"}

  defp stripe_result(ids),
    do: {:ok, :deleted, "Deleted #{count(ids, "customer")}. Past invoices stay in Stripe"}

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
    from(i in PostImage,
      join: p in Post,
      on: p.id == i.post_id,
      where: p.user_id == ^user.id,
      where: not is_nil(i.file_name)
    )
    |> Repo.all()
    |> Enum.concat(avatar_images(user))
    |> Enum.uniq_by(& &1.id)
  end

  # Uploads record no owner and the avatar URL is whatever the user sent, so it can
  # point to someone else's image, in any of its versions. The avatar file is deleted
  # only when nothing of another user uses any version of it.

  # The uploaded rows of the avatar, which are not attached to an insight
  defp avatar_images(user) do
    urls = avatar_urls(user)

    if urls == [] or avatar_of_others?(user, urls) do
      []
    else
      from(i in PostImage, where: is_nil(i.post_id) and not is_nil(i.file_name))
      |> where_any_version(urls)
      |> Repo.all()
    end
  end

  # Not every uploaded avatar has a row in `post_images`
  defp avatar_keys(user) do
    urls = avatar_urls(user)

    if urls == [] or avatar_of_others?(user, urls) or
         Repo.exists?(where_any_version(PostImage, urls)),
       do: [],
       else: FileStore.s3_keys_from_url(user.avatar_url)
  end

  defp avatar_urls(%User{avatar_url: nil}), do: []
  defp avatar_urls(%User{avatar_url: url}), do: Enum.uniq([url | FileStore.version_urls(url)])

  # Users can share one picture, like a default one, or use an image of an insight
  defp avatar_of_others?(user, urls) do
    Repo.exists?(from(u in User, where: u.avatar_url in ^urls and u.id != ^user.id)) or
      Repo.exists?(
        from(i in PostImage, join: p in Post, on: p.id == i.post_id, where: p.user_id != ^user.id)
        |> where_any_version(urls)
      )
  end

  defp where_any_version(query, urls) do
    where(
      query,
      [i],
      i.image_url in ^urls or i.image_url_w400 in ^urls or i.image_url_w800 in ^urls or
        i.image_url_w1200 in ^urls or i.image_url_w2000 in ^urls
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

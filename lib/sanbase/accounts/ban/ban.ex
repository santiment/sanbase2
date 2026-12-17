defmodule Sanbase.Accounts.Ban do
  @moduledoc ~s"""
  Monitoring suspicious accounts and banning them.

  A ban is total. `User.is_banned` is checked wherever a request is
  authenticated - GraphQL (JWT and API key), MCP and the user socket - and
  `SanbaseWeb.Guardian.get_jwt_tokens/2` refuses to issue tokens, so a banned
  user can neither use an existing session nor log in again. The flag arrives
  with the user row that authentication already loads, so checking it costs no
  query.

  Banning also cancels the user's live Stripe subscriptions immediately, with
  no proration. Unbanning restores access only: cancelled subscriptions stay
  cancelled.
  """

  import Ecto.Query

  require Logger

  alias Sanbase.Accounts.Ban.MonitoredUser
  alias Sanbase.Accounts.User
  alias Sanbase.Billing.Subscription
  alias Sanbase.Repo
  alias Sanbase.StripeApi

  @suspended_message "Account suspended, contact support."

  # Subscriptions that still grant access or can still be charged.
  @live_statuses [:active, :past_due, :trialing, :incomplete, :unpaid]

  @doc "The message a banned user gets on every request."
  def suspended_message(), do: @suspended_message

  @doc "Whether the user is banned. Reads the loaded struct only - never the database."
  def banned?(%User{is_banned: true}), do: true
  def banned?(_), do: false

  @doc "All monitored users, banned first, then most recently added."
  def list_monitored_users() do
    from(m in MonitoredUser,
      order_by: [desc: m.status == "banned", desc: m.inserted_at, desc: m.id],
      preload: [:user, :added_by, :banned_by]
    )
    |> Repo.all()
  end

  def get_monitored_user(id) do
    case Repo.get(MonitoredUser, id) do
      nil -> {:error, "Monitored user #{id} not found."}
      monitored_user -> {:ok, Repo.preload(monitored_user, [:user, :added_by, :banned_by])}
    end
  end

  @doc "Starts monitoring a user. A user can be on the list only once."
  def add(%User{} = user, attrs, %User{} = added_by) do
    %MonitoredUser{user_id: user.id, added_by_id: added_by.id, status: "watching"}
    |> MonitoredUser.notes_changeset(attrs)
    |> Ecto.Changeset.unique_constraint(:user_id,
      name: :monitored_users_user_id_index,
      message: "is already monitored"
    )
    |> Repo.insert()
  end

  @doc "Updates the reason and the evidence."
  def update_notes(%MonitoredUser{} = monitored_user, attrs) do
    monitored_user
    |> MonitoredUser.notes_changeset(attrs)
    |> Repo.update()
  end

  @doc "Stops monitoring a user. A banned user must be unbanned first."
  def remove(%MonitoredUser{status: "banned"}),
    do: {:error, "Unban the user before removing them from monitoring."}

  # Deletes only while the entry is still "watching": another admin may have
  # banned the user since the entry was loaded.
  def remove(%MonitoredUser{id: id} = monitored_user) do
    case from(m in MonitoredUser, where: m.id == ^id and m.status == "watching")
         |> Repo.delete_all() do
      {1, _} -> {:ok, monitored_user}
      {0, _} -> {:error, "Unban the user before removing them from monitoring."}
    end
  end

  @doc ~s"""
  Bans the monitored user: sets the ban on the user row, then cancels their live
  Stripe subscriptions immediately.

  The ban itself is committed before Stripe is called, so a Stripe failure never
  leaves the user unbanned. Each subscription that could not be cancelled is
  listed in the result and in `ban_summary`, to be cancelled by hand.

  Returns `{:ok, %{monitored_user: _, cancelled: [stripe_id], failed: [{id, reason}]}}`.
  """
  def ban(%MonitoredUser{status: "banned"}, _banned_by),
    do: {:error, "The user is already banned."}

  def ban(%MonitoredUser{} = monitored_user, %User{} = banned_by) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    result =
      Repo.transaction(fn ->
        {1, _} =
          from(u in User, where: u.id == ^monitored_user.user_id)
          |> Repo.update_all(
            set: [is_banned: true, banned_at: now, banned_reason: monitored_user.reason]
          )

        monitored_user
        |> MonitoredUser.status_changeset(%{
          status: "banned",
          banned_by_id: banned_by.id,
          banned_at: now
        })
        |> Repo.update!()
      end)

    with {:ok, monitored_user} <- result do
      # Sockets opened before the ban would otherwise stay connected
      SanbaseWeb.Endpoint.broadcast("users_socket:#{monitored_user.user_id}", "disconnect", %{})

      %{cancelled: cancelled, failed: failed} = cancel_subscriptions(monitored_user.user_id)
      update_api_call_limits(monitored_user.user_id)

      {:ok, monitored_user} =
        monitored_user
        |> MonitoredUser.status_changeset(%{ban_summary: ban_summary(now, cancelled, failed)})
        |> Repo.update()

      {:ok,
       %{
         monitored_user:
           Repo.preload(monitored_user, [:user, :added_by, :banned_by], force: true),
         cancelled: cancelled,
         failed: failed
       }}
    end
  end

  @doc ~s"""
  Cuts off all access of a user whose account is being deleted: blocks every request
  and login like a ban does, and ends the sessions they have open.

  Unlike `ban/2` it needs no monitoring entry and leaves the subscriptions alone.
  """
  @spec block_access(non_neg_integer(), String.t()) :: :ok | {:error, String.t()}
  def block_access(user_id, reason) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    {count, _} =
      from(u in User, where: u.id == ^user_id)
      |> Repo.update_all(set: [is_banned: true, banned_at: now, banned_reason: reason])

    if count == 1 do
      {:ok, _} = SanbaseWeb.Guardian.Token.revoke_all_with_user_id(user_id)
      SanbaseWeb.Endpoint.broadcast("users_socket:#{user_id}", "disconnect", %{})
      :ok
    else
      {:error, "The user does not exist"}
    end
  end

  @doc "Lifts the ban. Subscriptions cancelled by the ban are not restored."
  def unban(%MonitoredUser{status: "banned"} = monitored_user) do
    Repo.transaction(fn ->
      {1, _} =
        from(u in User, where: u.id == ^monitored_user.user_id)
        |> Repo.update_all(set: [is_banned: false, banned_at: nil, banned_reason: nil])

      monitored_user
      |> MonitoredUser.status_changeset(%{status: "watching", banned_by_id: nil, banned_at: nil})
      |> Repo.update!()
      |> Repo.preload([:user, :added_by, :banned_by], force: true)
    end)
  end

  def unban(%MonitoredUser{}), do: {:error, "The user is not banned."}

  @doc "The live subscriptions of a user - what a ban would cancel."
  def live_subscriptions(user_id) do
    from(s in Subscription,
      where: s.user_id == ^user_id and s.status in ^@live_statuses,
      preload: [plan: :product]
    )
    |> Repo.all()
  end

  # The plan limits are stored per user and would otherwise keep the cancelled
  # plan, which matters if the user is unbanned.
  defp update_api_call_limits(user_id) do
    with {:ok, user} <- User.by_id(user_id),
         {:ok, _} <- Sanbase.ApiCallLimit.update_user_plan(user) do
      :ok
    else
      error ->
        Logger.error(
          "[Ban] Could not update the API call limits of user #{user_id}: #{inspect(error)}"
        )
    end
  end

  defp cancel_subscriptions(user_id) do
    user_id
    |> live_subscriptions()
    |> Enum.reduce(%{cancelled: [], failed: []}, fn subscription, acc ->
      case cancel_subscription(subscription) do
        :ok ->
          %{
            acc
            | cancelled: [subscription.stripe_id || "local:#{subscription.id}" | acc.cancelled]
          }

        {:error, reason} ->
          Logger.error(
            "[Ban] Could not cancel subscription #{subscription.id} of user #{user_id}: #{inspect(reason)}"
          )

          %{acc | failed: [{subscription.stripe_id || subscription.id, reason} | acc.failed]}
      end
    end)
  end

  # A subscription without a Stripe object (a promo or a manually created one) is
  # only ours, so it is cancelled locally.
  defp cancel_subscription(%Subscription{stripe_id: nil} = subscription),
    do: mark_canceled(subscription)

  # Once Stripe confirms, the local row is marked cancelled straight away rather
  # than waiting for the webhook, so the subscription stops counting at once.
  defp cancel_subscription(%Subscription{stripe_id: stripe_id} = subscription) do
    case StripeApi.cancel_subscription_immediately(stripe_id) do
      {:ok, _stripe_subscription} -> mark_canceled(subscription)
      {:error, %Stripe.Error{message: message}} -> {:error, message}
      {:error, reason} -> {:error, inspect(reason)}
    end
  end

  defp mark_canceled(%Subscription{} = subscription) do
    subscription
    |> Ecto.Changeset.change(status: :canceled)
    |> Repo.update()
    |> case do
      {:ok, _} -> :ok
      {:error, changeset} -> {:error, inspect(changeset.errors)}
    end
  end

  defp ban_summary(now, cancelled, failed) do
    cancelled_line =
      case cancelled do
        [] -> "No live subscriptions to cancel."
        ids -> "Cancelled: #{Enum.join(Enum.reverse(ids), ", ")}."
      end

    failed_line =
      case failed do
        [] ->
          nil

        list ->
          "NOT cancelled, cancel by hand: " <>
            Enum.map_join(list, "; ", fn {id, r} -> "#{id} (#{r})" end)
      end

    ["Banned at #{now}.", cancelled_line, failed_line]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end
end

defmodule Sanbase.Accounts.Deletion.PostgresData do
  @moduledoc """
  Deletes a user from our own database, in one transaction.

  The foreign keys delete everything that references the user. This module takes care of
  the rest: what must stay but without its author (comments), and personal data stored
  in tables that do not reference the user.

  Invoices and payments stay for accounting, without the email of the customer.
  """

  import Ecto.Query

  alias Sanbase.Accounts.{EthAccount, EthLoginChallenge, User}
  alias Sanbase.Accounts.Deletion.UserDeletion
  alias Sanbase.Billing.BusinessClients.ClientSnapshot
  alias Sanbase.Billing.CreditPayments.CreditInvoice
  alias Sanbase.Billing.InvoiceMirror.Invoice
  alias Sanbase.Billing.StripeEvent
  alias Sanbase.Comment
  alias Sanbase.Repo

  # An old account can own millions of events and alert activities
  @timeout :timer.minutes(10)

  @user_workers ~w(Sanbase.Mailer Sanbase.Queries.RefreshWorker Sanbase.Queries.RefreshSchedulerWorker)

  # What the admin is told was deleted with the account: the main things a user creates.
  # The foreign keys delete much more.
  @owned [
    {"user_lists", "watchlist", "watchlists"},
    {"user_triggers", "alert", "alerts"},
    {"posts", "insight", "insights"},
    {"chart_configurations", "chart layout", "chart layouts"},
    {"queries", "query", "queries"},
    {"dashboards", "dashboard", "dashboards"},
    {"user_api_key_tokens", "API key", "API keys"},
    {"subscriptions", "subscription", "subscriptions"}
  ]

  # Tables that hold an email and no user id
  @email_tables ~w(newsletter_tokens sanr_emails alpha_naratives_emails ses_email_events email_exclusion_list)

  @doc """
  Deletes the user and marks the deletion as completed, or changes nothing.
  """
  @spec delete(UserDeletion.t(), User.t()) :: {:ok, String.t()} | {:error, String.t()}
  def delete(%UserDeletion{} = deletion, %User{id: user_id}) do
    Repo.transaction(
      fn ->
        # Waits for the Stripe data that is being written right now, so it is erased too
        Sanbase.Accounts.Deletion.lock_stripe_data()

        # Read again under a lock: the account may have changed since the deletion started
        user = Repo.one(from(u in User, where: u.id == ^user_id, lock: "FOR UPDATE"))
        if is_nil(user), do: Repo.rollback("The user does not exist")

        owned = count_owned(user_id)
        comments = Comment.anonymize_all_by_user(user_id)
        delete_tokens(user_id)
        delete_wallet_logins(user_id)
        delete_jobs(user_id)
        delete_by_email(user.email)
        erase_billing_copies(user, deletion.stripe_customer_ids)

        {1, _} = Repo.delete_all(from(u in User, where: u.id == ^user_id), timeout: @timeout)

        detail = detail(owned, comments)

        completed = %{
          status: "completed",
          completed_at: DateTime.utc_now(),
          steps: UserDeletion.put_step(deletion, :postgres, "done", detail, :deleted)
        }

        case UserDeletion.update_in_own_run(deletion, completed) do
          {:ok, _} -> detail
          {:error, :taken_over} -> Repo.rollback("A newer run of the deletion took over")
        end
      end,
      timeout: @timeout
    )
  end

  defp count_owned(user_id) do
    for {table, one, many} <- @owned,
        count = Repo.one(from(t in table, where: t.user_id == ^user_id, select: count())),
        count > 0,
        do: if(count == 1, do: "1 #{one}", else: "#{count} #{many}")
  end

  defp detail([], comments), do: "Account deleted. #{comments(comments)}"

  defp detail(owned, comments),
    do: "Account deleted with #{Enum.join(owned, ", ")}. #{comments(comments)}"

  defp comments(1), do: "1 comment anonymized"
  defp comments(n), do: "#{n} comments anonymized"

  # Both token tables keep the user id as text in `sub`
  defp delete_tokens(user_id) do
    for table <- ~w(guardian_tokens oauth_tokens) do
      delete_all(from(t in table, where: t.sub == ^to_string(user_id)))
    end
  end

  defp delete_wallet_logins(user_id) do
    addresses =
      from(e in EthAccount, where: e.user_id == ^user_id, select: fragment("lower(?)", e.address))

    delete_all(
      from(c in EthLoginChallenge, where: fragment("lower(?)", c.address) in subquery(addresses))
    )
  end

  # Emails waiting to be sent and scheduled query refreshes
  defp delete_jobs(user_id) do
    delete_all(
      from(j in "oban_jobs",
        where: j.worker in @user_workers,
        where: fragment("?->>'user_id' = ?", j.args, ^to_string(user_id))
      )
    )
  end

  defp delete_by_email(nil), do: :ok

  defp delete_by_email(email) do
    for table <- @email_tables do
      delete_all(
        from(t in table, where: fragment("lower(?)", t.email) == ^String.downcase(email))
      )
    end
  end

  defp erase_billing_copies(user, customer_ids) do
    customer_ids = Enum.uniq(List.wrap(user.stripe_customer_id) ++ customer_ids)
    email = String.downcase(user.email || "")

    for schema <- [Invoice, CreditInvoice] do
      from(i in schema,
        where:
          i.user_id == ^user.id or i.stripe_customer_id in ^customer_ids or
            fragment("lower(?)", i.customer_email) == ^email
      )
      |> Repo.update_all([set: [customer_email: nil]], timeout: @timeout)
    end

    from(s in ClientSnapshot,
      where: s.user_id == ^user.id,
      update: [set: [data: fragment("? - 'email' - 'username'", s.data)]]
    )
    |> Repo.update_all([], timeout: @timeout)

    # Written like the expression of stripe_events_customer_index, or it is not used
    delete_all(
      from(e in StripeEvent,
        where: fragment("(? #>> '{data,object,customer}')", e.payload) in ^customer_ids
      )
    )
  end

  defp delete_all(query), do: Repo.delete_all(query, timeout: @timeout)
end

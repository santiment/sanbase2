defmodule Sanbase.Accounts.Deletion.PostgresDataTest do
  use Sanbase.DataCase, async: true

  import Sanbase.Factory

  alias Sanbase.Accounts.Deletion.{PostgresData, UserDeletion}
  alias Sanbase.Accounts.User
  alias Sanbase.Comment
  alias Sanbase.Comments.EntityComment
  alias Sanbase.Repo

  @email "to-delete@example.com"

  setup do
    user = insert(:user, email: @email, stripe_customer_id: "cus_1")
    deletion = Repo.insert!(%UserDeletion{user_id: user.id, status: "running"})
    %{user: user, other: insert(:user), deletion: deletion}
  end

  test "no foreign key can stop the deletion of a user" do
    # Follows the cascades from `users`. A foreign key with NO ACTION or RESTRICT
    # anywhere on the way makes the database refuse to delete a user who has such a row.
    # If this fails, set on_delete in the migration that added the reference.
    %{rows: blocking} =
      Repo.query!("""
      WITH RECURSIVE deleted(id) AS (
        SELECT 'users'::regclass::oid
        UNION
        SELECT c.conrelid FROM pg_constraint c
        JOIN deleted d ON c.confrelid = d.id
        WHERE c.contype = 'f' AND c.confdeltype = 'c'
      )
      SELECT c.conrelid::regclass::text, c.conname::text FROM pg_constraint c
      JOIN deleted d ON c.confrelid = d.id
      WHERE c.contype = 'f' AND (
        c.confdeltype IN ('a', 'r')
        -- SET NULL on a NOT NULL column fails as well
        OR (c.confdeltype = 'n' AND EXISTS (
          SELECT 1 FROM pg_attribute a
          WHERE a.attrelid = c.conrelid AND a.attnum = ANY(c.conkey) AND a.attnotnull
        ))
      )
      """)

    assert blocking == []
  end

  test "tells what the account owned", %{user: user, other: other, deletion: deletion} do
    insert(:watchlist, user: user)
    insert(:watchlist, user: user)
    insert(:watchlist, user: other)
    insert(:post, user: user)

    assert {:ok, "Account deleted with 2 watchlists, 1 insight. 0 comments anonymized"} =
             PostgresData.delete(deletion, user)
  end

  test "tells when the account owned none of the main things", context do
    assert {:ok, "Account deleted. 0 comments anonymized"} =
             PostgresData.delete(context.deletion, context.user)

    assert %{"outcome" => "deleted"} = Repo.reload(context.deletion).steps["postgres"]
  end

  test "comments are anonymized and the replies of others stay", context do
    %{user: user, other: other, deletion: deletion} = context
    anonymous = insert(:insights_fallback_user)
    post = insert(:published_post, user: other)

    {:ok, comment} = EntityComment.create_and_link(:insight, post.id, user.id, nil, "my secret")
    {:ok, reply} = EntityComment.create_and_link(:insight, post.id, other.id, comment.id, "reply")

    assert {:ok, _} = PostgresData.delete(deletion, user)

    anonymized = Repo.get(Comment, comment.id)
    assert anonymized.user_id == anonymous.id
    refute anonymized.content =~ "secret"

    assert %{content: "reply", parent_id: parent_id} = Repo.get(Comment, reply.id)
    assert parent_id == comment.id
  end

  test "data in tables that do not reference the user is deleted, only theirs", context do
    %{user: user, other: other, deletion: deletion} = context
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    for %{id: id} <- [user, other] do
      Repo.insert_all("guardian_tokens", [
        %{jti: "jti#{id}", aud: "a", sub: "#{id}", inserted_at: now, updated_at: now}
      ])

      %{"user_id" => id}
      |> Oban.Job.new(worker: "Sanbase.Mailer", queue: :email)
      |> Repo.insert!()
    end

    for email <- [String.upcase(@email), other.email] do
      Repo.insert_all("email_exclusion_list", [%{email: email, inserted_at: now, updated_at: now}])
    end

    assert {:ok, _} = PostgresData.delete(deletion, user)

    assert Repo.all(from(t in "guardian_tokens", select: t.sub)) == ["#{other.id}"]
    assert Repo.all(from(j in "oban_jobs", select: j.args)) == [%{"user_id" => other.id}]
    assert Repo.all(from(e in "email_exclusion_list", select: e.email)) == [other.email]
  end

  test "invoices stay without the email, Stripe events are deleted", context do
    for {id, customer} <- [{"evt_1", "cus_1"}, {"evt_2", "cus_2"}] do
      {:ok, _} =
        Sanbase.Billing.StripeEvent.create(%{
          "id" => id,
          "type" => "invoice.paid",
          "data" => %{"object" => %{"customer" => customer, "customer_email" => @email}}
        })
    end

    now = DateTime.utc_now() |> DateTime.truncate(:second)

    Repo.insert!(%Sanbase.Billing.InvoiceMirror.Invoice{
      stripe_invoice_id: "in_1",
      stripe_customer_id: "cus_1",
      customer_email: @email,
      user_id: context.user.id,
      status: "paid",
      total: 100,
      invoiced_at: now,
      synced_at: now
    })

    assert {:ok, _} = PostgresData.delete(context.deletion, context.user)

    assert Repo.all(from(e in "stripe_events", select: e.event_id)) == ["evt_2"]

    assert [%{total: 100, customer_email: nil, user_id: nil}] =
             Repo.all(Sanbase.Billing.InvoiceMirror.Invoice)
  end

  test "completes the record in the same transaction", %{user: user, deletion: deletion} do
    assert {:ok, _} = PostgresData.delete(deletion, user)
    assert %{status: "completed", completed_at: %DateTime{}} = Repo.reload(deletion)
    refute Repo.get(User, user.id)
    assert {:error, "The user does not exist"} = PostgresData.delete(deletion, user)
  end
end

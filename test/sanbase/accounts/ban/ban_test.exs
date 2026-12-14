defmodule Sanbase.Accounts.BanTest do
  use Sanbase.DataCase, async: false

  @moduletag capture_log: true

  import Sanbase.Factory

  alias Sanbase.Accounts.Ban
  alias Sanbase.Accounts.User
  alias Sanbase.Billing.Subscription
  alias Sanbase.Repo
  alias Sanbase.StripeApi

  setup do
    admin = insert(:user)
    user = insert(:user)

    {:ok, monitored_user} =
      Ban.add(user, %{"reason" => "Probing the API", "evidence" => "Sentry issue links"}, admin)

    %{admin: admin, user: user, monitored_user: monitored_user}
  end

  describe "monitoring" do
    test "a user is added with the reason, the evidence and who added them", context do
      %{admin: admin, user: user, monitored_user: monitored_user} = context

      assert monitored_user.user_id == user.id
      assert monitored_user.added_by_id == admin.id
      assert monitored_user.status == "watching"
      assert monitored_user.reason == "Probing the API"
      assert monitored_user.evidence == "Sentry issue links"
    end

    test "a user can be monitored only once", %{admin: admin, user: user} do
      assert {:error, changeset} = Ban.add(user, %{"reason" => "Again"}, admin)
      assert {"is already monitored", _} = changeset.errors[:user_id]
    end

    test "the reason is required", %{admin: admin} do
      assert {:error, changeset} = Ban.add(insert(:user), %{"reason" => "  "}, admin)
      assert changeset.errors[:reason]
    end

    test "an emptied reason is a validation error, not a crash", %{monitored_user: m} do
      assert {:error, changeset} = Ban.update_notes(m, %{"reason" => ""})
      assert {"can't be blank", _} = changeset.errors[:reason]
    end

    test "removing refuses an entry banned since it was loaded", context do
      %{admin: admin, monitored_user: stale} = context

      {:ok, _} = Ban.ban(stale, admin)

      assert {:error, _} = Ban.remove(stale)
      assert {:ok, %{status: "banned"}} = Ban.get_monitored_user(stale.id)
    end

    test "the notes can be updated", %{monitored_user: monitored_user} do
      assert {:ok, updated} =
               Ban.update_notes(monitored_user, %{"reason" => "New", "evidence" => "More"})

      assert updated.reason == "New"
      assert updated.evidence == "More"
    end
  end

  describe "ban" do
    test "sets the ban on the user and cancels live Stripe subscriptions", context do
      %{admin: admin, user: user, monitored_user: monitored_user} = context

      stripe_sub = insert(:subscription_pro_sanbase, user: user, stripe_id: "sub_ban_1")
      local_sub = insert(:subscription_pro_sanbase, user: user, stripe_id: nil)

      old_sub =
        insert(:subscription_pro_sanbase, user: user, stripe_id: "sub_old", status: "canceled")

      test_pid = self()

      Mimic.stub(StripeApi, :cancel_subscription_immediately, fn stripe_id ->
        send(test_pid, {:cancelled, stripe_id})
        {:ok, %Stripe.Subscription{id: stripe_id, status: "canceled"}}
      end)

      assert {:ok, result} = Ban.ban(monitored_user, admin)

      assert_received {:cancelled, "sub_ban_1"}
      refute_received {:cancelled, "sub_old"}
      assert result.failed == []
      assert length(result.cancelled) == 2

      assert %User{is_banned: true, banned_reason: "Probing the API"} = Repo.get!(User, user.id)
      assert result.monitored_user.status == "banned"
      assert result.monitored_user.banned_by_id == admin.id
      assert result.monitored_user.ban_summary =~ "Cancelled: "

      assert Repo.get!(Subscription, stripe_sub.id).status == :canceled
      assert Repo.get!(Subscription, local_sub.id).status == :canceled
      assert Repo.get!(Subscription, old_sub.id).status == :canceled
    end

    test "disconnects the user's open sockets and refreshes the API call limits", context do
      %{admin: admin, user: user, monitored_user: monitored_user} = context

      SanbaseWeb.Endpoint.subscribe("users_socket:#{user.id}")
      test_pid = self()

      Mimic.stub(Sanbase.ApiCallLimit, :update_user_plan, fn %User{id: id} ->
        send(test_pid, {:limits_updated, id})
        {:ok, nil}
      end)

      {:ok, _} = Ban.ban(monitored_user, admin)

      assert_received %Phoenix.Socket.Broadcast{event: "disconnect"}
      user_id = user.id
      assert_received {:limits_updated, ^user_id}
    end

    test "a Stripe failure leaves the user banned and lists the subscription", context do
      %{admin: admin, user: user, monitored_user: monitored_user} = context

      stripe_sub = insert(:subscription_pro_sanbase, user: user, stripe_id: "sub_ban_2")

      Mimic.stub(StripeApi, :cancel_subscription_immediately, fn _ ->
        {:error, %Stripe.Error{source: :stripe, code: :network_error, message: "Stripe is down"}}
      end)

      assert {:ok, %{failed: [{"sub_ban_2", "Stripe is down"}]} = result} =
               Ban.ban(monitored_user, admin)

      assert Repo.get!(User, user.id).is_banned
      assert result.monitored_user.ban_summary =~ "NOT cancelled, cancel by hand: sub_ban_2"
      assert Repo.get!(Subscription, stripe_sub.id).status == :active
    end

    test "a banned user cannot be banned again or removed", context do
      %{admin: admin, monitored_user: monitored_user} = context

      {:ok, %{monitored_user: banned}} = Ban.ban(monitored_user, admin)

      assert {:error, _} = Ban.ban(banned, admin)
      assert {:error, "Unban the user before removing them from monitoring."} = Ban.remove(banned)
    end

    test "unban lifts the ban and keeps the evidence", context do
      %{admin: admin, user: user, monitored_user: monitored_user} = context

      {:ok, %{monitored_user: banned}} = Ban.ban(monitored_user, admin)
      assert {:ok, unbanned} = Ban.unban(banned)

      assert unbanned.status == "watching"
      assert unbanned.evidence == "Sentry issue links"
      assert %User{is_banned: false, banned_at: nil} = Repo.get!(User, user.id)
    end
  end
end

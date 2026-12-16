defmodule Sanbase.Billing.PromoTrialTest do
  use Sanbase.DataCase, async: true

  import Sanbase.Factory

  alias Sanbase.Billing.Subscription
  alias Sanbase.Billing.Subscription.PromoTrial
  alias Sanbase.Repo
  alias Sanbase.StripeApi
  alias Sanbase.StripeApiTestResponse

  setup context do
    user = insert(:user, stripe_customer_id: "cus_test_promo")
    Map.put(context, :user, user)
  end

  describe "create_promo_trial/1 cancels at trial end" do
    setup context do
      Sanbase.MimicHelpers.stub_mocks([
        {StripeApi, [:passthrough],
         [
           create_subscription: fn args ->
             send(self(), {:stripe_create_subscription, args})
             StripeApiTestResponse.create_subscription_resp(status: "trialing")
           end
         ]}
      ])

      {:ok, context}
    end

    test "passes cancel_at 60s before trial_end for list-of-plans variant", context do
      plan = context.plans.plan_pro_sanbase

      assert {:ok, [_subscription]} =
               PromoTrial.create_promo_trial(%{
                 user_id: context.user.id,
                 plans: [plan.id],
                 trial_days: 14
               })

      assert_receive {:stripe_create_subscription, args}
      assert is_integer(args.trial_end)
      assert args.cancel_at == args.trial_end - 60
      assert args.customer == "cus_test_promo"

      promo_trial = Repo.get_by(PromoTrial, user_id: context.user.id)
      assert promo_trial.trial_days == 14
      assert promo_trial.plans == ["Sanbase by Santiment / PRO (month)"]
    end

    test "passes cancel_at 60s before trial_end for single plan_id variant", context do
      plan = context.plans.plan_pro_sanbase

      assert {:ok, _subscription} =
               PromoTrial.create_promo_trial(%{
                 user_id: context.user.id,
                 plan_id: plan.id,
                 trial_days: 7
               })

      assert_receive {:stripe_create_subscription, args}
      assert args.cancel_at == args.trial_end - 60

      promo_trial = Repo.get_by(PromoTrial, user_id: context.user.id)
      assert promo_trial.trial_days == 7
      assert promo_trial.plans == ["Sanbase by Santiment / PRO (month)"]
    end

    test "string-keyed params variant also sets cancel_at 60s before trial_end", context do
      plan = context.plans.plan_pro_sanbase

      assert {:ok, [_subscription]} =
               PromoTrial.create_promo_trial(%{
                 "user_id" => context.user.id,
                 "plans" => [plan.id],
                 "trial_days" => 30
               })

      assert_receive {:stripe_create_subscription, args}
      assert args.cancel_at == args.trial_end - 60

      promo_trial = Repo.get_by(PromoTrial, user_id: context.user.id)
      assert promo_trial.trial_days == 30
      assert promo_trial.plans == ["Sanbase by Santiment / PRO (month)"]
    end

    test "persists one promo_trials row for multiple plans", context do
      sanbase_plan = context.plans.plan_pro_sanbase
      api_plan = context.plans.plan_pro

      assert {:ok, subscriptions} =
               PromoTrial.create_promo_trial(%{
                 user_id: context.user.id,
                 plans: [sanbase_plan.id, api_plan.id],
                 trial_days: 14
               })

      assert length(subscriptions) == 2
      assert Repo.aggregate(PromoTrial, :count, :id) == 1

      promo_trial = Repo.get_by(PromoTrial, user_id: context.user.id)
      assert promo_trial.trial_days == 14
      assert length(promo_trial.plans) == 2
      assert "Sanbase by Santiment / PRO (month)" in promo_trial.plans
      assert "Sanapi by Santiment / PRO (month)" in promo_trial.plans
    end

    test "links the created subscriptions to the promo trial record", context do
      plan = context.plans.plan_pro_sanbase

      assert {:ok, [subscription]} =
               PromoTrial.create_promo_trial(%{
                 user_id: context.user.id,
                 plans: [plan.id],
                 trial_days: 14
               })

      promo_trial = Repo.get_by(PromoTrial, user_id: context.user.id)
      assert promo_trial.subscription_ids == [subscription.id]
      assert [%{id: id}] = PromoTrial.subscriptions(promo_trial)
      assert id == subscription.id
    end

    test "trial_end timestamp roughly matches requested trial_days", context do
      plan = context.plans.plan_pro_sanbase
      trial_days = 14

      {:ok, [_subscription]} =
        PromoTrial.create_promo_trial(%{
          user_id: context.user.id,
          plans: [plan.id],
          trial_days: trial_days
        })

      assert_receive {:stripe_create_subscription, args}
      expected = DateTime.utc_now() |> DateTime.add(trial_days * 24 * 3600, :second)
      delta = abs(args.trial_end - DateTime.to_unix(expected))
      assert delta < 60
    end
  end

  describe "grant_as_active" do
    setup context do
      test_pid = self()

      Sanbase.MimicHelpers.stub_mocks([
        {StripeApi, [:passthrough],
         [
           create_promo_coupon: fn args ->
             send(test_pid, {:stripe_create_coupon, args})
             {:ok, %Stripe.Coupon{id: "promo_coupon"}}
           end,
           create_subscription: fn args ->
             send(test_pid, {:stripe_create_subscription, args})
             StripeApiTestResponse.create_subscription_resp(status: "active")
           end,
           update_subscription: fn stripe_id, params ->
             send(test_pid, {:stripe_update_subscription, stripe_id, params})
             StripeApiTestResponse.update_subscription_resp(status: "active")
           end,
           cancel_subscription_immediately: fn stripe_id, _params ->
             send(test_pid, {:stripe_cancel, stripe_id})
             StripeApiTestResponse.cancel_subscription_immediately_resp(stripe_id: stripe_id)
           end
         ]}
      ])

      {:ok, context}
    end

    test "creates active subscriptions with a 100% coupon and no trial", context do
      plans = [context.plans.plan_pro_sanbase.id, context.plans.plan_pro.id]

      assert {:ok, [_, _] = subscriptions} = grant_as_active(context, plans)
      assert Enum.all?(subscriptions, &(&1.status == :active and is_nil(&1.trial_end)))

      assert_receive {:stripe_create_coupon,
                      %{percent_off: 100, duration: "forever", max_redemptions: 2}}

      assert_receive {:stripe_create_subscription, args}
      assert args.coupon == "promo_coupon"
      refute Map.has_key?(args, :trial_end)
      expected_end = DateTime.utc_now() |> DateTime.add(14, :day) |> DateTime.to_unix()
      assert_in_delta args.cancel_at, expected_end, 60

      promo_trial = Repo.get_by(PromoTrial, user_id: context.user.id)
      assert promo_trial.grant_as_active

      assert Enum.sort(promo_trial.subscription_ids) ==
               subscriptions |> Enum.map(& &1.id) |> Enum.sort()
    end

    test "works for the single plan_id and the string-keyed variants", context do
      plan_id = context.plans.plan_pro_sanbase.id

      assert {:ok, %{status: :active}} =
               PromoTrial.create_promo_trial(%{
                 user_id: context.user.id,
                 plan_id: plan_id,
                 trial_days: 14,
                 grant_as_active: true
               })

      assert {:ok, [%{status: :active}]} =
               PromoTrial.create_promo_trial(%{
                 "user_id" => context.user.id,
                 "plans" => [plan_id],
                 "trial_days" => 14,
                 "grant_as_active" => "true"
               })
    end

    test "when one plan fails, the created active subscriptions are cancelled", context do
      test_pid = self()
      failing_stripe_id = context.plans.plan_pro.stripe_id

      Sanbase.MimicHelpers.stub_mocks([
        {StripeApi, [:passthrough],
         [
           create_subscription: fn
             %{items: [%{plan: ^failing_stripe_id}]} ->
               {:error, %Stripe.Error{source: :stripe, code: :api_error, message: "failed"}}

             _ ->
               send(test_pid, :created)

               StripeApiTestResponse.create_subscription_resp(
                 status: "active",
                 stripe_id: "sub_created"
               )
           end
         ]}
      ])

      plans = [context.plans.plan_pro_sanbase.id, context.plans.plan_pro.id]
      assert {:error, "failed"} = grant_as_active(context, plans)

      assert_receive :created
      assert_receive {:stripe_cancel, "sub_created"}
      refute Repo.get_by(PromoTrial, user_id: context.user.id)
    end

    test "a created subscription that cannot be cancelled stays tracked", context do
      failing_stripe_id = context.plans.plan_pro.stripe_id

      stub_stripe(
        create_subscription: fn
          %{items: [%{plan: ^failing_stripe_id}]} ->
            {:error, stripe_error("plan failed")}

          _ ->
            StripeApiTestResponse.create_subscription_resp(
              status: "active",
              stripe_id: "sub_left"
            )
        end,
        cancel_subscription_immediately: fn _, _ -> {:error, stripe_error("stripe is down")} end
      )

      plans = [context.plans.plan_pro_sanbase.id, context.plans.plan_pro.id]
      assert {:error, error} = grant_as_active(context, plans)
      assert error =~ "plan failed"
      assert error =~ "sub_left"
      assert error =~ "promo trials page"

      subscription = Subscription.by_stripe_id("sub_left")
      assert PromoTrial.active_grant?(subscription)

      # The admin retries from the promo trials page, without a new grant.
      stub_stripe(
        cancel_subscription_immediately: fn stripe_id, _ ->
          StripeApiTestResponse.cancel_subscription_immediately_resp(stripe_id: stripe_id)
        end
      )

      promo_trial = Repo.get_by(PromoTrial, user_id: context.user.id)
      assert promo_trial.subscription_ids == [subscription.id]
      assert {:ok, 1} = PromoTrial.cancel_subscriptions(promo_trial)
    end

    test "when the promo trial is not stored, the subscriptions are cancelled", context do
      plan = insert_unstorable_plan(context)

      assert {:error, _} = grant_as_active(context, [plan.id])
      assert_receive {:stripe_cancel, _}

      assert {:error, _} =
               PromoTrial.create_promo_trial(%{
                 user_id: context.user.id,
                 plan_id: plan.id,
                 trial_days: 14,
                 grant_as_active: true
               })

      assert_receive {:stripe_cancel, _}
      refute Repo.get_by(PromoTrial, user_id: context.user.id)
    end

    test "when neither storing nor cancelling works, the error names the subscription", context do
      plan = insert_unstorable_plan(context)

      stub_stripe(
        create_subscription: fn _ ->
          StripeApiTestResponse.create_subscription_resp(status: "active", stripe_id: "sub_left")
        end,
        cancel_subscription_immediately: fn _, _ -> {:error, stripe_error("stripe is down")} end
      )

      assert {:error, error} = grant_as_active(context, [plan.id])
      assert error =~ "sub_left"
      assert error =~ "cancel them in Stripe"
    end

    test "a subscription that is not stored locally is cancelled in Stripe", context do
      stub_stripe(
        create_subscription: fn _ ->
          {:ok, subscription} =
            StripeApiTestResponse.create_subscription_resp(stripe_id: "sub_not_stored")

          {:ok, %{subscription | status: "not_a_status"}}
        end
      )

      assert {:error, _} = grant_as_active(context, [context.plans.plan_pro_sanbase.id])
      assert_receive {:stripe_cancel, "sub_not_stored"}
    end

    test "links the subscription when Stripe's webhook stores it first", context do
      %{user: user, plans: %{plan_pro_sanbase: plan}} = context

      stub_stripe(
        create_subscription: fn _ ->
          {:ok, stripe_subscription} =
            StripeApiTestResponse.create_subscription_resp(status: "active")

          {:ok, _} = Subscription.create_subscription_db(stripe_subscription, user, plan)
          {:ok, stripe_subscription}
        end
      )

      assert {:ok, [%{id: id} = subscription]} = grant_as_active(context, [plan.id])
      assert is_integer(id)
      assert PromoTrial.active_grant?(subscription)

      assert {:ok, %{id: id} = subscription} =
               PromoTrial.create_promo_trial(%{
                 user_id: user.id,
                 plan_id: plan.id,
                 trial_days: 14,
                 grant_as_active: true
               })

      assert is_integer(id)
      assert PromoTrial.active_grant?(subscription)
    end

    test "changing the length moves only cancel_at", context do
      assert {:ok, [subscription]} = grant_as_active(context, [context.plans.plan_pro_sanbase.id])
      promo_trial = Repo.get_by(PromoTrial, user_id: context.user.id)

      assert {:ok, promo_trial} = PromoTrial.update_trial_days(promo_trial, 30)
      assert promo_trial.trial_days == 30

      stripe_id = subscription.stripe_id
      assert_receive {:stripe_update_subscription, ^stripe_id, params}

      assert params == %{
               cancel_at: PromoTrial.trial_end_for(promo_trial, 30) |> DateTime.to_unix(),
               proration_behavior: "none"
             }
    end

    test "the user cannot change the plan or the end of the free subscription", context do
      assert {:ok, [subscription]} = grant_as_active(context, [context.plans.plan_pro_sanbase.id])

      subscription = %{
        subscription
        | current_period_end: DateTime.utc_now() |> DateTime.add(14, :day)
      }

      for result <- [
            Subscription.update_subscription(subscription, context.plans.plan_pro_sanbase_yearly),
            Subscription.cancel_subscription_at_period_end(subscription),
            Subscription.renew_cancelled_subscription(subscription)
          ] do
        assert {:error, %Subscription.Error{message: message}} = result
        assert message =~ "free promotional subscription"
      end

      refute_receive {:stripe_update_subscription, _, _}, 50
    end

    test "other subscriptions are not active grants", context do
      subscription = insert_promo_subscription(context, "sub_trialing")
      insert_promo_trial(context, 14, [subscription.id], 0)

      refute PromoTrial.active_grant?(subscription)
    end

    defp stub_stripe(stubs),
      do: Sanbase.MimicHelpers.stub_mocks([{StripeApi, [:passthrough], stubs}])

    defp stripe_error(message),
      do: %Stripe.Error{source: :stripe, code: :api_error, message: message}

    # The promo trial stores "product / plan (interval)", which does not fit in the column.
    defp insert_unstorable_plan(context) do
      Repo.insert!(%Sanbase.Billing.Plan{
        id: 99_001,
        name: String.duplicate("A", 255),
        amount: 100,
        currency: "USD",
        interval: "month",
        stripe_id: "plan_unstorable",
        product_id: context.plans.plan_pro_sanbase.product_id
      })
    end

    defp grant_as_active(context, plans) do
      PromoTrial.create_promo_trial(%{
        user_id: context.user.id,
        plans: plans,
        trial_days: 14,
        grant_as_active: true
      })
    end
  end

  describe "managing granted promo trials" do
    setup context do
      subscription = insert_promo_subscription(context, "sub_promo_test")
      promo_trial = insert_promo_trial(context, 14, [subscription.id], 0)

      context
      |> Map.put(:subscription, subscription)
      |> Map.put(:promo_trial, promo_trial)
    end

    test "extending the trial moves trial_end and cancel_at in Stripe", context do
      Sanbase.MimicHelpers.stub_mocks([
        {StripeApi, [:passthrough],
         [
           update_subscription: fn stripe_id, params ->
             send(self(), {:stripe_update_subscription, stripe_id, params})
             StripeApiTestResponse.update_subscription_resp(status: "trialing")
           end
         ]}
      ])

      assert {:ok, promo_trial} = PromoTrial.update_trial_days(context.promo_trial, 30)
      assert promo_trial.trial_days == 30

      assert_receive {:stripe_update_subscription, "sub_promo_test", params}
      expected_trial_end = PromoTrial.trial_end_for(promo_trial, 30) |> DateTime.to_unix()
      assert params.trial_end == expected_trial_end
      assert params.cancel_at == expected_trial_end - 60
    end

    test "shortening the trial is applied to Stripe as well", context do
      Sanbase.MimicHelpers.stub_mocks([
        {StripeApi, [:passthrough],
         [
           update_subscription: fn _stripe_id, params ->
             send(self(), {:stripe_update_subscription, params})
             StripeApiTestResponse.update_subscription_resp(status: "trialing")
           end
         ]}
      ])

      assert {:ok, promo_trial} = PromoTrial.update_trial_days(context.promo_trial, 3)
      assert promo_trial.trial_days == 3

      assert_receive {:stripe_update_subscription, params}
      assert params.trial_end == PromoTrial.trial_end_for(promo_trial, 3) |> DateTime.to_unix()
    end

    test "a new trial length that already lies in the past is refused", context do
      # Granted 40 days ago - a 10 day trial would have ended 30 days ago.
      promo_trial = insert_promo_trial(context, 60, [context.subscription.id], -40)

      Sanbase.MimicHelpers.stub_mocks([
        {StripeApi, [:passthrough],
         [
           update_subscription: fn _stripe_id, _params ->
             send(self(), :stripe_called)
             StripeApiTestResponse.update_subscription_resp(status: "trialing")
           end
         ]}
      ])

      assert {:error, error} = PromoTrial.update_trial_days(promo_trial, 10)
      assert error =~ "Cancel the subscriptions instead"
      refute_receive :stripe_called

      assert Repo.get(PromoTrial, promo_trial.id).trial_days == 60
    end

    test "trials that are no longer trialing cannot be changed", context do
      context.subscription
      |> Ecto.Changeset.change(status: :canceled)
      |> Repo.update!()

      assert {:error, error} = PromoTrial.update_trial_days(context.promo_trial, 30)
      assert error =~ "No trialing subscriptions left"
    end

    test "cancelling cancels every subscription in Stripe and syncs them", context do
      Sanbase.MimicHelpers.stub_mocks([
        {StripeApi, [:passthrough],
         [
           cancel_subscription_immediately: fn stripe_id, _params ->
             send(self(), {:stripe_cancel, stripe_id})
             StripeApiTestResponse.cancel_subscription_immediately_resp(stripe_id: stripe_id)
           end
         ]}
      ])

      assert {:ok, 1} = PromoTrial.cancel_subscriptions(context.promo_trial)

      assert_receive {:stripe_cancel, "sub_promo_test"}
      assert Repo.get(Sanbase.Billing.Subscription, context.subscription.id).status == :canceled
    end

    test "cancelling an already cancelled promo trial is a no-op error", context do
      context.subscription
      |> Ecto.Changeset.change(status: :canceled)
      |> Repo.update!()

      assert {:error, error} = PromoTrial.cancel_subscriptions(context.promo_trial)
      assert error =~ "already cancelled"
    end

    test "records without stored subscription ids match by creation time", context do
      promo_trial = insert_promo_trial(context, 14, [], 0)

      assert [%{id: id}] = PromoTrial.subscriptions(promo_trial)
      assert id == context.subscription.id

      # A subscription created long before the promo trial is not a match.
      old_promo_trial = insert_promo_trial(context, 14, [], -40)
      assert PromoTrial.subscriptions(old_promo_trial) == []
    end

    test "a paid subscription bought at the same time is not taken for a promo trial", context do
      insert(:subscription,
        user: context.user,
        plan: context.plans.plan_pro_sanbase,
        stripe_id: "sub_paid",
        status: "active",
        trial_end: nil
      )

      promo_trial = insert_promo_trial(context, 14, [], 0)

      assert [%{stripe_id: "sub_promo_test"}] = PromoTrial.subscriptions(promo_trial)
    end

    test "list_with_subscriptions paginates and filters by user", context do
      {rows, total} = PromoTrial.list_with_subscriptions(search: context.user.email)

      assert total == 1
      assert [%{promo_trial: promo_trial, subscriptions: [subscription]}] = rows
      assert promo_trial.id == context.promo_trial.id
      assert subscription.id == context.subscription.id
      assert subscription.plan.product.name

      assert {[], 0} = PromoTrial.list_with_subscriptions(search: "no-such-user@example.com")
    end
  end

  defp insert_promo_subscription(context, stripe_id) do
    insert(:subscription,
      user: context.user,
      plan: context.plans.plan_pro_sanbase,
      stripe_id: stripe_id,
      status: "trialing",
      trial_end: Timex.shift(Timex.now(), days: 14) |> DateTime.truncate(:second)
    )
  end

  defp insert_promo_trial(context, trial_days, subscription_ids, days_ago) do
    granted_at =
      NaiveDateTime.utc_now()
      |> NaiveDateTime.add(days_ago * 24 * 3600, :second)
      |> NaiveDateTime.truncate(:second)

    Repo.insert!(%PromoTrial{
      user_id: context.user.id,
      trial_days: trial_days,
      plans: ["Sanbase by Santiment / PRO (month)"],
      subscription_ids: subscription_ids,
      inserted_at: granted_at,
      updated_at: granted_at
    })
  end
end

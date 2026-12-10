defmodule Sanbase.Billing.SubscriptionTest do
  use Sanbase.DataCase, async: true

  import Sanbase.Factory

  alias Sanbase.Billing.{Subscription, Plan.AccessChecker, Plan}
  alias Sanbase.StripeApiTestResponse
  alias Sanbase.StripeApi

  setup do
    %{user: insert(:user)}
  end

  describe "#maybe_validate_san_holder_coupon" do
    setup context do
      Sanbase.MimicHelpers.stub_mocks([
        {StripeApi, [:passthrough],
         [create_product: fn _ -> StripeApiTestResponse.create_product_resp() end]},
        {StripeApi, [:passthrough],
         [create_plan: fn _ -> StripeApiTestResponse.create_plan_resp() end]},
        {StripeApi, [:passthrough],
         [
           create_customer_with_card: fn _, _ ->
             StripeApiTestResponse.create_or_update_customer_resp()
           end
         ]},
        {StripeApi, [:passthrough],
         [create_coupon: fn _ -> StripeApiTestResponse.create_coupon_resp() end]},
        {StripeApi, [:passthrough],
         [
           retrieve_coupon: fn coupon ->
             {:ok, %Stripe.Coupon{id: coupon, percent_off: 20}}
           end
         ]},
        {StripeApi, [:passthrough],
         [create_subscription: fn _ -> StripeApiTestResponse.create_subscription_resp() end]},
        {Sanbase.Messaging.Discord, [:passthrough], [send_notification: fn _, _, _ -> :ok end]},
        {Sanbase.TemplateMailer, [:passthrough],
         send: fn _, _, _ -> {:ok, %{"status" => "sent"}} end}
      ])

      {:ok, context}
    end

    test "SAN_HOLDER_1000 coupon with sufficient balance retrieves Stripe coupon", context do
      user = insert(:staked_user, email: unique_str("test") <> "@example.com")
      plan = context.plans.plan_pro_sanbase

      {:ok, subscription} = Subscription.subscribe(user, plan, "card_token", "SAN_HOLDER_1000")

      assert subscription.status == :active
      assert Sanbase.MimicHelpers.called?(StripeApi, :retrieve_coupon, ["SAN_HOLDER_1000"])
    end

    test "SAN_HOLDER_1000 coupon with insufficient balance returns error", context do
      user = insert(:user, email: unique_str("test") <> "@example.com")
      plan = context.plans.plan_pro_sanbase

      result = Subscription.subscribe(user, plan, "card_token", "SAN_HOLDER_1000")

      assert {:error, "You need at least 1000 SAN tokens to use this discount code"} = result
      refute Sanbase.MimicHelpers.called?(StripeApi, :retrieve_coupon, ["SAN_HOLDER_1000"])
    end

    test "automatic discount (no coupon) with sufficient balance creates coupon", context do
      user = insert(:staked_user, email: unique_str("test") <> "@example.com")
      plan = context.plans.plan_pro_sanbase

      {:ok, subscription} = Subscription.subscribe(user, plan, "card_token", nil)

      assert subscription.status == :active

      assert Sanbase.MimicHelpers.called?(StripeApi, :create_coupon, [
               %{percent_off: 20, duration: "forever"}
             ])
    end

    test "automatic discount (no coupon) with insufficient balance applies no discount",
         context do
      user = insert(:user, email: unique_str("test") <> "@example.com")
      plan = context.plans.plan_pro_sanbase

      {:ok, subscription} = Subscription.subscribe(user, plan, "card_token", nil)

      assert subscription.status == :active
      refute Sanbase.MimicHelpers.called?(StripeApi, :create_coupon, [:_])
    end

    test "user with exactly 1000 SAN qualifies for SAN_HOLDER_1000 coupon", context do
      user =
        insert(:user, email: unique_str("test") <> "@example.com", san_balance: Decimal.new(1000))

      plan = context.plans.plan_pro_sanbase

      {:ok, subscription} = Subscription.subscribe(user, plan, "card_token", "SAN_HOLDER_1000")

      assert subscription.status == :active
      assert Sanbase.MimicHelpers.called?(StripeApi, :retrieve_coupon, ["SAN_HOLDER_1000"])
    end

    test "user with 999 SAN does not qualify for SAN_HOLDER_1000 coupon", context do
      user =
        insert(:user, email: unique_str("test") <> "@example.com", san_balance: Decimal.new(999))

      plan = context.plans.plan_pro_sanbase

      result = Subscription.subscribe(user, plan, "card_token", "SAN_HOLDER_1000")

      assert {:error, "You need at least 1000 SAN tokens to use this discount code"} = result
    end

    test "automatic discount (no coupon) is not applied to SanAPI plans", context do
      user = insert(:staked_user, email: unique_str("test") <> "@example.com")
      plan = context.plans.plan_business_pro_monthly

      {:ok, subscription} = Subscription.subscribe(user, plan, "card_token", nil)

      assert subscription.status == :active
      refute Sanbase.MimicHelpers.called?(StripeApi, :create_coupon, [:_])
    end

    test "SAN_HOLDER_1000 coupon is dropped for SanAPI plans", context do
      user = insert(:staked_user, email: unique_str("test") <> "@example.com")
      plan = context.plans.plan_business_pro_monthly

      {:ok, subscription} = Subscription.subscribe(user, plan, "card_token", "SAN_HOLDER_1000")

      assert subscription.status == :active
      refute Sanbase.MimicHelpers.called?(StripeApi, :retrieve_coupon, [:_])
      refute Sanbase.MimicHelpers.called?(StripeApi, :create_coupon, [:_])
    end

    test "other coupons pass through unchanged", context do
      user = insert(:user, email: unique_str("test") <> "@example.com")
      plan = context.plans.plan_pro_sanbase

      Sanbase.MimicHelpers.stub_mocks([
        {StripeApi, [:passthrough],
         [
           create_customer_with_card: fn _, _ ->
             StripeApiTestResponse.create_or_update_customer_resp()
           end,
           retrieve_coupon: fn "OTHER_COUPON" -> {:ok, %Stripe.Coupon{id: "OTHER_COUPON"}} end,
           create_subscription: fn _ -> StripeApiTestResponse.create_subscription_resp() end
         ]}
      ])

      {:ok, subscription} = Subscription.subscribe(user, plan, "card_token", "OTHER_COUPON")

      assert subscription.status == :active
      assert Sanbase.MimicHelpers.called?(StripeApi, :retrieve_coupon, ["OTHER_COUPON"])
    end
  end

  describe "#update_subscription - SAN holder discount on plan change" do
    test "adds the SAN holder coupon on a Sanbase plan change", context do
      user = insert(:staked_user, email: unique_str("test") <> "@example.com")
      subscription = insert(:subscription_pro_sanbase, user: user, stripe_id: "sub_plan_change")

      params = change_plan(subscription, context.plans.plan_pro_sanbase_yearly)

      assert params[:coupon] == "SAN_HOLDER_1000"
    end

    test "keeps an existing discount on a Sanbase plan change", context do
      user = insert(:staked_user, email: unique_str("test") <> "@example.com")
      subscription = insert(:subscription_pro_sanbase, user: user, stripe_id: "sub_plan_change")
      discount = %{coupon: %{id: "existing_coupon", percent_off: 10}}

      params = change_plan(subscription, context.plans.plan_pro_sanbase_yearly, discount)

      refute Map.has_key?(params, :coupon)
    end

    test "adds no coupon when the user holds less than 1000 SAN", context do
      user =
        insert(:user, email: unique_str("test") <> "@example.com", san_balance: Decimal.new(999))

      subscription = insert(:subscription_pro_sanbase, user: user, stripe_id: "sub_plan_change")

      params = change_plan(subscription, context.plans.plan_pro_sanbase_yearly)

      refute Map.has_key?(params, :coupon)
    end

    test "adds no coupon on a SanAPI plan change", context do
      user = insert(:staked_user, email: unique_str("test") <> "@example.com")

      subscription =
        insert(:subscription_business_max_monthly, user: user, stripe_id: "sub_plan_change")

      params = change_plan(subscription, context.plans.plan_business_max_yearly)

      refute Map.has_key?(params, :coupon)
    end

    # Changes the plan against a stubbed Stripe and returns the params sent to
    # Stripe's subscription update.
    defp change_plan(subscription, plan, discount \\ nil) do
      {:ok, stripe_subscription} =
        StripeApiTestResponse.retrieve_subscription_resp(stripe_id: subscription.stripe_id)

      stripe_subscription = %{stripe_subscription | discount: discount}
      test_pid = self()

      Sanbase.Mock.prepare_mock(Stripe.Subscription, :retrieve, fn _id, _opts ->
        send(test_pid, :retrieved)
        {:ok, stripe_subscription}
      end)
      |> Sanbase.Mock.prepare_mock(Stripe.Subscription, :update, fn _id, params, _opts ->
        send(test_pid, {:update_params, params})
        StripeApiTestResponse.update_subscription_resp()
      end)
      |> Sanbase.Mock.run_with_mocks(fn ->
        assert {:ok, _} = Subscription.update_subscription(subscription, plan)
      end)

      # The subscription is fetched from Stripe once per plan change
      assert_received :retrieved
      refute_received :retrieved

      assert_receive {:update_params, params}
      params
    end
  end

  describe "#sync_subscription_with_stripe" do
    setup(context) do
      stripe_base_subscription =
        StripeApiTestResponse.create_subscription_resp(stripe_id: "test stripe id") |> elem(1)

      stripe_subscription =
        stripe_base_subscription
        |> Map.merge(%{
          status: "trialing",
          trial_end: Timex.now() |> DateTime.to_unix()
        })

      {:ok,
       stripe_subscription: stripe_subscription,
       db_subscription:
         insert(:subscription_pro_sanbase, user: context.user, stripe_id: "test stripe id")}
    end

    test "copy fields from existing Stripe subscription", context do
      Subscription.sync_subscription_with_stripe(
        context.stripe_subscription,
        context.db_subscription
      )

      subscription = Subscription.by_id(context.db_subscription.id)
      assert subscription.status == :trialing

      assert subscription.trial_end ==
               context.stripe_subscription.trial_end |> DateTime.from_unix!()

      stripe_plan_id = (context.stripe_subscription.items.data |> hd()).plan.id
      assert subscription.plan_id == Plan.by_stripe_id(stripe_plan_id).id
      assert subscription.cancel_at_period_end == context.stripe_subscription.cancel_at_period_end

      assert subscription.current_period_end ==
               context.stripe_subscription.current_period_end |> DateTime.from_unix!()
    end

    test "retrieve Stripe subscription and copy fields", context do
      Sanbase.MimicHelpers.stub_mocks([
        {StripeApi, [:passthrough],
         [retrieve_subscription: fn _ -> {:ok, context.stripe_subscription} end]}
      ])

      Subscription.sync_subscription_with_stripe(context.db_subscription)
      subscription = Subscription.by_id(context.db_subscription.id)
      assert subscription.status == :trialing

      assert subscription.trial_end ==
               context.stripe_subscription.trial_end |> DateTime.from_unix!()

      stripe_plan_id = (context.stripe_subscription.items.data |> hd()).plan.id
      assert subscription.plan_id == Plan.by_stripe_id(stripe_plan_id).id

      assert subscription.cancel_at_period_end ==
               context.stripe_subscription.cancel_at_period_end

      assert subscription.current_period_end ==
               context.stripe_subscription.current_period_end |> DateTime.from_unix!()
    end

    test "when there is no stripe_id, do nothing", context do
      db_subscription = context.db_subscription |> Map.put(:stripe_id, nil)
      assert Subscription.sync_subscription_with_stripe(db_subscription) == :ok
    end
  end

  describe "#restricted?" do
    test "network_growth and daily_active_deposits are restricted" do
      assert AccessChecker.restricted?({:query, :network_growth})
      assert AccessChecker.restricted?({:query, :daily_active_deposits})
    end

    test "all_projects and history_price are not restricted" do
      refute AccessChecker.restricted?({:query, :all_projects})
      refute AccessChecker.restricted?({:query, :history_price})
    end
  end

  describe "#user_subscriptions" do
    test "when there are subscriptions - currentUser return list of subscriptions", context do
      insert(:subscription_essential, user: context.user)

      subscription = Subscription.user_subscriptions(context.user) |> hd()
      assert subscription.plan.name == "ESSENTIAL"
    end

    test "when there are no subscriptions - return []", context do
      assert Subscription.user_subscriptions(context.user) == []
    end

    test "only active subscriptions", context do
      insert(:subscription_essential,
        user: context.user,
        cancel_at_period_end: true,
        status: "canceled"
      )

      assert Subscription.user_subscriptions(context.user) == []
    end
  end

  describe "#current_subscription" do
    test "when there is subscription - return it", context do
      insert(:subscription_essential, user: context.user)

      current_subscription =
        Subscription.current_subscription(context.user, context.product_api.id)

      assert current_subscription.plan.id == context.plans.plan_essential.id
    end

    test "when there isn't - return nil", context do
      current_subscription =
        Subscription.current_subscription(context.user, context.product_api.id)

      assert current_subscription == nil
    end

    test "only active subscriptions", context do
      insert(:subscription_essential,
        user: context.user,
        cancel_at_period_end: true,
        status: "canceled"
      )

      current_subscription =
        Subscription.current_subscription(context.user, context.product_api.id)

      assert current_subscription == nil
    end
  end
end

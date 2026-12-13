defmodule SanbaseWeb.Graphql.Billing.SubscribeApiTest do
  use SanbaseWeb.ConnCase

  import Sanbase.Factory
  import Mock
  import Mox
  import SanbaseWeb.Graphql.TestHelpers
  import ExUnit.CaptureLog

  alias Sanbase.Accounts.User
  alias Sanbase.StripeApi
  alias Sanbase.StripeApiTestResponse

  @coupon_code "test_coupon"

  setup :set_mox_from_context
  setup :verify_on_exit!

  setup_all do
    subscriber = Sanbase.EventBus.BillingEventSubscriber
    Sanbase.EventBus.subscribe_subscriber(subscriber)

    on_exit(fn ->
      Sanbase.EventBus.drain_topics(subscriber.topics(), 10_000)
      Sanbase.EventBus.unsubscribe_subscriber(subscriber)
    end)
  end

  setup do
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
       [
         update_customer_card: fn _, _ ->
           StripeApiTestResponse.create_or_update_customer_resp()
         end
       ]},
      {StripeApi, [:passthrough],
       [create_coupon: fn _ -> StripeApiTestResponse.create_coupon_resp() end]},
      {StripeApi, [:passthrough],
       [create_subscription: fn _ -> StripeApiTestResponse.create_subscription_resp() end]},
      {StripeApi, [:passthrough],
       [retrieve_coupon: fn _ -> {:ok, %Stripe.Coupon{id: @coupon_code}} end]},
      {StripeApi, [:passthrough], [delete_default_card: fn _ -> :ok end]},
      {Sanbase.StripeApi, [:passthrough],
       [
         upgrade_downgrade: fn _, _, _ ->
           StripeApiTestResponse.update_subscription_resp()
         end
       ]},
      {Sanbase.StripeApi, [:passthrough],
       [
         update_subscription: fn _, _ ->
           StripeApiTestResponse.update_subscription_resp()
         end
       ]},
      {Sanbase.StripeApi, [:passthrough],
       [
         cancel_subscription_at_period_end: fn _ ->
           StripeApiTestResponse.update_subscription_resp()
         end
       ]},
      {Sanbase.StripeApi, [:passthrough],
       [cancel_subscription_immediately: fn _ -> {:ok, %{}} end]},
      {Sanbase.Messaging.Discord, [:passthrough],
       [
         send_notification: fn _, _, _ -> :ok end
       ]},
      {Sanbase.TemplateMailer, [:passthrough],
       send: fn _, _, _ -> {:ok, %{"status" => "sent"}} end}
    ])

    # Needs to be staked to apply the discount
    user = insert(:staked_user, email: "test@example.com")
    conn = setup_jwt_auth(build_conn(), user)

    {:ok, conn: conn, user: user}
  end

  test "check coupon", context do
    Sanbase.MimicHelpers.stub_mocks([
      {StripeApi, [:passthrough],
       [
         retrieve_coupon: fn _ ->
           {:ok,
            %Stripe.Coupon{
              id: @coupon_code,
              name: "alabala",
              valid: true,
              percent_off: 50,
              amount_off: nil
            }}
         end
       ]}
    ])

    query = check_coupon(@coupon_code)

    coupon = execute_query(context.conn, query, "getCoupon")

    assert coupon["percentOff"] == 50
    assert coupon["isValid"]
  end

  test "a coupon missing in Stripe is reported, with the code as a tag", context do
    Sanbase.MimicHelpers.stub_mocks([
      {StripeApi, [:passthrough],
       [
         retrieve_coupon: fn coupon ->
           {:error,
            %Stripe.Error{
              source: :stripe,
              code: :invalid_request_error,
              message: "No such coupon: '#{coupon}'",
              extra: %{card_code: :resource_missing, http_status: 404}
            }}
         end
       ]},
      {Sentry, [], [capture_message: fn _, _ -> {:ok, ""} end]}
    ])

    capture_log(fn ->
      error_msg = execute_mutation_with_error(context.conn, check_coupon("spring26"))
      assert error_msg =~ "No such coupon"
    end)

    assert [["Coupon code not found in Stripe", opts]] =
             Sanbase.MimicHelpers.calls(Sentry, :capture_message, 2)

    assert opts[:fingerprint] == ["stripe_coupon_missing"]
    assert opts[:tags] == %{coupon: "SPRING26"}
  end

  test "check coupon returns error on too many attempts", context do
    with_mocks([
      {Sanbase.Accounts.CouponAttempt, [],
       [
         check_attempt_limit: fn _, _ -> {:error, :too_many_attempts} end
       ]}
    ]) do
      query = check_coupon(@coupon_code)

      error_msg = execute_mutation_with_error(context.conn, query)
      assert error_msg =~ "Too many coupon attempts. Please try again later."
    end
  end

  test "update customer card", context do
    query = update_customer_card()
    response = execute_mutation(context.conn, query)

    assert response
  end

  test "delete customer card", context do
    query = delete_customer_card()
    response = execute_mutation(context.conn, query, "deleteDefaultPaymentInstrument")

    assert response
  end

  test "list products with plans", context do
    query = products_with_plans_query()

    result =
      context.conn
      |> execute_query(query, "productsWithPlans")
      |> hd()

    assert result["name"] == "Sanapi by Santiment"
    assert length(result["plans"]) == 11

    limits_by_name =
      Map.new(result["plans"], fn plan -> {plan["name"], plan["apiCallLimits"]} end)

    assert limits_by_name["FREE"] == %{"month" => 1000, "hour" => 500, "minute" => 100}
    assert limits_by_name["PRO"] == %{"month" => 600_000, "hour" => 30_000, "minute" => 600}

    # ESSENTIAL is metered as BASIC
    assert limits_by_name["ESSENTIAL"] == %{"month" => 300_000, "hour" => 20_000, "minute" => 300}

    # the CUSTOM rung publishes no numbers - each contract sets its own
    assert limits_by_name["CUSTOM"] == nil

    assert Enum.all?(result["plans"], fn plan ->
             plan["product"] == %{"id" => result["id"], "name" => result["name"]}
           end)
  end

  describe "#productsWithPlans and the new offering" do
    setup context do
      Sanbase.Repo.query!("ALTER SEQUENCE plans_id_seq RESTART WITH 9950")

      institutional =
        insert(:plan_pro,
          id: 9951,
          name: "INSTITUTIONAL",
          product_id: context.product_api.id,
          interval: "month",
          amount: 79_900,
          is_private: true,
          is_deprecated: false,
          stripe_id: "plan_institutional_" <> Ecto.UUID.generate()
        )

      %{institutional: institutional}
    end

    test "hides Institutional while the offering is off sale", context do
      names = listed_plan_names(context.conn)

      refute "INSTITUTIONAL" in names
    end

    test "lists Institutional with its id for a team member before go-live", context do
      role(:san_team)

      {:ok, _} =
        Sanbase.Accounts.UserRole.create(
          context.user.id,
          Sanbase.Accounts.Role.san_team_role_id()
        )

      plans =
        context.conn
        |> execute_query(products_with_plans_query(), "productsWithPlans")
        |> Enum.flat_map(& &1["plans"])

      institutional = Enum.find(plans, &(&1["name"] == "INSTITUTIONAL"))
      assert institutional["id"] == to_string(context.institutional.id)
    end

    test "lists Institutional for everyone once the offering is activated", _context do
      role(:san_team)
      {:ok, _} = Sanbase.Billing.Plan.SaleControls.activate_bundle_plans()

      assert "INSTITUTIONAL" in listed_plan_names(build_conn())
    end
  end

  describe "#currentUser[subscriptions]" do
    test "when there are subscriptions - currentUser return list of subscriptions", context do
      insert(:subscription_essential, user: context.user)

      current_user = execute_query(context.conn, current_user_query(), "currentUser")
      subscription = current_user["subscriptions"] |> hd()

      assert subscription["plan"]["name"] == "ESSENTIAL"
    end

    test "when there are no subscriptions - return []", context do
      current_user = execute_query(context.conn, current_user_query(), "currentUser")
      assert current_user["subscriptions"] == []
    end

    test "when there are no active subscriptions - return []", context do
      insert(:subscription_essential,
        user: context.user,
        status: "canceled"
      )

      current_user = execute_query(context.conn, current_user_query(), "currentUser")
      assert current_user["subscriptions"] == []
    end
  end

  describe "subscribe mutation" do
    test "successful subscribe returns subscription", context do
      query = subscribe_mutation(context.plans.plan_essential.id)
      response = execute_mutation(context.conn, query, "subscribe")

      assert response["status"] == "ACTIVE"
      assert response["plan"]["name"] == context.plans.plan_essential.name
    end

    test "successful subscribe when user has stripe_customer_id", context do
      context.user |> User.changeset(%{stripe_customer_id: "alabala"}) |> Sanbase.Repo.update!()

      query = subscribe_mutation(context.plans.plan_essential.id)
      response = execute_mutation(context.conn, query, "subscribe")

      assert response["plan"]["name"] == context.plans.plan_essential.name
    end

    test "when subscribing to Sanbase/API, the user is subscribed to metric updates", context do
      query = subscribe_mutation(context.plans.plan_pro_sanbase.id)
      execute_mutation(context.conn, query, "subscribe")

      Sanbase.EventBus.drain_topics(Sanbase.EventBus.BillingEventSubscriber.topics(), 10_000)

      updated_settings = Sanbase.Accounts.UserSettings.settings_for(context.user, force: true)
      assert updated_settings.is_subscribed_metric_updates
    end

    test "the first subscription does not override an explicit opt-out from metric updates",
         context do
      {:ok, _} =
        Sanbase.Accounts.UserSettings.update_settings(context.user, %{
          is_subscribed_metric_updates: true
        })

      {:ok, _} =
        Sanbase.Accounts.UserSettings.update_settings(context.user, %{
          is_subscribed_metric_updates: false
        })

      query = subscribe_mutation(context.plans.plan_pro_sanbase.id)
      execute_mutation(context.conn, query, "subscribe")

      Sanbase.EventBus.drain_topics(Sanbase.EventBus.BillingEventSubscriber.topics(), 10_000)

      updated_settings = Sanbase.Accounts.UserSettings.settings_for(context.user, force: true)
      refute updated_settings.is_subscribed_metric_updates
      assert updated_settings.metric_updates_opted_out_at
    end

    test "a later subscription does not override an opt-out from metric updates", context do
      insert(:subscription_essential, user: context.user, status: "canceled")

      insert(:user_settings,
        user: context.user,
        settings: %{is_subscribed_metric_updates: false}
      )

      query = subscribe_mutation(context.plans.plan_pro_sanbase.id)
      execute_mutation(context.conn, query, "subscribe")

      Sanbase.EventBus.drain_topics(Sanbase.EventBus.BillingEventSubscriber.topics(), 10_000)

      updated_settings = Sanbase.Accounts.UserSettings.settings_for(context.user, force: true)
      refute updated_settings.is_subscribed_metric_updates
    end

    test "annual subscription gets discounted", context do
      context.user |> User.changeset(%{stripe_customer_id: "alabala"}) |> Sanbase.Repo.update!()

      insert(:subscription_pro_sanbase,
        user: context.user,
        status: "trialing",
        trial_end: DateTime.add(Timex.now(), 10 * 24 * 3600)
      )

      query = subscribe_without_card_mutation(context.plans.plan_pro_sanbase_yearly.id)
      response = execute_mutation(context.conn, query)

      assert response["status"] == "ACTIVE"
    end

    test "when not existing plan provided - returns proper error", context do
      query = subscribe_mutation(-1)

      assert capture_log(fn ->
               error_msg = execute_mutation_with_error(context.conn, query)

               assert error_msg =~ "Cannot find plan with id -1"
             end) =~ "Cannot find plan with id -1"
    end

    test "when creating customer in Stripe fails - logs the error and returns generic error",
         context do
      Sanbase.MimicHelpers.stub_mocks([
        {StripeApi, [:passthrough],
         [
           create_customer_with_card: fn _, _ ->
             {:error, %Stripe.Error{message: "test error", source: "ala", code: "bala"}}
           end
         ]}
      ])

      query = subscribe_mutation(context.plans.plan_essential.id)

      assert capture_log(fn ->
               error_msg = execute_mutation_with_error(context.conn, query)

               assert error_msg =~ "test error"
             end) =~ "test error"
    end

    test "when creating coupon fails - logs the error and returns generic error", context do
      Sanbase.MimicHelpers.stub_mocks([
        {StripeApi, [:passthrough],
         [
           create_customer_with_card: fn _, _ ->
             StripeApiTestResponse.create_or_update_customer_resp()
           end
         ]},
        {StripeApi, [:passthrough],
         [
           create_coupon: fn _ ->
             {:error, %Stripe.Error{message: "invalid coupon", source: "ala", code: "bala"}}
           end
         ]}
      ])

      # The SAN holder discount coupon is only created for Sanbase plans
      query = subscribe_mutation(context.plans.plan_pro_sanbase.id)

      assert capture_log(fn ->
               error_msg = execute_mutation_with_error(context.conn, query)

               assert error_msg =~ "invalid coupon"
             end) =~ "invalid coupon"
    end

    test "when creating subscription in Stripe fails - logs the error and returns generic error",
         context do
      Sanbase.MimicHelpers.stub_mocks([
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
           create_subscription: fn _ ->
             {:error, %Stripe.Error{message: "test error", source: "ala", code: "bala"}}
           end
         ]}
      ])

      query = subscribe_mutation(context.plans.plan_essential.id)

      assert capture_log(fn ->
               error_msg = execute_mutation_with_error(context.conn, query)

               assert error_msg =~ "test error"
             end) =~ "test error"
    end

    test "subscribe with coupon works", context do
      query = subscribe_with_coupon_mutation(context.plans.plan_essential.id, @coupon_code)
      response = execute_mutation(context.conn, query, "subscribe")

      assert Sanbase.MimicHelpers.called?(StripeApi, :retrieve_coupon, [@coupon_code])
      assert response["status"] == "ACTIVE"
      assert response["plan"]["name"] == context.plans.plan_essential.name
    end

    test "a coupon limited to annual plans is rejected on a monthly plan", context do
      stub_coupon_interval("year")

      query = subscribe_with_coupon_mutation(context.plans.plan_pro_sanbase.id, @coupon_code)

      assert capture_log(fn ->
               error_msg = execute_mutation_with_error(context.conn, query)
               assert error_msg =~ "The coupon is valid only for annual subscriptions."
             end) =~ "The coupon is valid only for annual subscriptions."

      refute Sanbase.MimicHelpers.called?(StripeApi, :create_subscription, [:_])
    end

    test "a coupon limited to annual plans works on an annual plan", context do
      stub_coupon_interval("Annual")

      query =
        subscribe_with_coupon_mutation(context.plans.plan_pro_sanbase_yearly.id, @coupon_code)

      response = execute_mutation(context.conn, query, "subscribe")

      assert Sanbase.MimicHelpers.called?(StripeApi, :create_subscription, [
               %{coupon: @coupon_code}
             ])

      assert response["plan"]["name"] == context.plans.plan_pro_sanbase_yearly.name
    end

    test "a coupon limited to monthly plans is rejected on an annual plan", context do
      stub_coupon_interval("month")

      query =
        subscribe_with_coupon_mutation(context.plans.plan_pro_sanbase_yearly.id, @coupon_code)

      assert capture_log(fn ->
               error_msg = execute_mutation_with_error(context.conn, query)
               assert error_msg =~ "The coupon is valid only for monthly subscriptions."
             end) =~ "The coupon is valid only for monthly subscriptions."

      refute Sanbase.MimicHelpers.called?(StripeApi, :create_subscription, [:_])
    end

    test "subscribe to Sanbase PRO plan gives 14 days free trial", context do
      query = subscribe_mutation(context.plans.plan_pro_sanbase.id)
      response = execute_mutation(context.conn, query, "subscribe")

      assert Sanbase.MimicHelpers.called?(StripeApi, :create_subscription, [%{trial_end: :_}])
      assert response["plan"]["name"] == context.plans.plan_pro_sanbase.name
    end

    test "subscribe to Sanbase MAX plan doesn't give free trial", context do
      query = subscribe_mutation(context.plans.plan_max_sanbase.id)
      response = execute_mutation(context.conn, query, "subscribe")

      # The existing assert_called for PRO plan checks for trial_end being set
      # For MAX plan, we verify trial_end is NOT called in the subscription
      refute Sanbase.MimicHelpers.called?(StripeApi, :create_subscription, [%{trial_end: :_}])
      assert response["plan"]["name"] == context.plans.plan_max_sanbase.name
    end

    test "subscribe to Sanbase PRO_PLUS plan doesn't give free trial", context do
      query = subscribe_mutation(context.plans.plan_pro_plus_sanbase.id)
      response = execute_mutation(context.conn, query, "subscribe")

      # Only PRO plans get trials, PRO_PLUS should not
      refute Sanbase.MimicHelpers.called?(StripeApi, :create_subscription, [%{trial_end: :_}])
      assert response["plan"]["name"] == context.plans.plan_pro_plus_sanbase.name
    end

    test "subscribe to SanAPI PRO plan doesn't give free trial", context do
      query = subscribe_mutation(context.plans.plan_pro.id)
      response = execute_mutation(context.conn, query, "subscribe")

      assert response["plan"]["name"] == context.plans.plan_pro.name
    end

    test "cannot subscribe to a custom plan", context do
      bespoke =
        insert(:plan_custom, id: 1_500, name: "CUSTOM_ACME", product: context.plans.product_api)

      for plan <- [context.plans.plan_custom, bespoke] do
        query = subscribe_mutation(plan.id)

        capture_log(fn ->
          assert execute_mutation_with_error(context.conn, query) =~
                   "Custom plans cannot be subscribed to directly"
        end)
      end

      refute Sanbase.MimicHelpers.called?(StripeApi, :create_subscription, [:_])
    end

    test "subscribe to SanAPI BUSINESS_MAX plan doesn't give free trial", context do
      query = subscribe_mutation(context.plans.plan_business_max_monthly.id)
      execute_mutation(context.conn, query, "subscribe")

      assert Sanbase.MimicHelpers.called?(StripeApi, :create_subscription, [:_])
      refute Sanbase.MimicHelpers.called?(StripeApi, :create_subscription, [%{trial_end: :_}])
    end

    test "a trial is not started without a card", context do
      query = subscribe_without_card_mutation(context.plans.plan_pro_sanbase.id)

      capture_log(fn ->
        assert execute_mutation_with_error(context.conn, query) =~
                 "A card is required to start the free trial."
      end)

      refute Sanbase.MimicHelpers.called?(StripeApi, :create_customer_with_card, [:_, :_])
      refute Sanbase.MimicHelpers.called?(StripeApi, :create_subscription, [:_])
    end

    test "a trial is not started when the saved customer has no card", context do
      set_stripe_customer(context.user)
      stub_customer_has_payment_method({:ok, false})

      query = subscribe_without_card_mutation(context.plans.plan_pro_sanbase.id)

      capture_log(fn ->
        assert execute_mutation_with_error(context.conn, query) =~
                 "A card is required to start the free trial."
      end)

      refute Sanbase.MimicHelpers.called?(StripeApi, :create_subscription, [:_])
    end

    test "a trial is not started when the saved card cannot be checked", context do
      set_stripe_customer(context.user)

      stub_customer_has_payment_method(
        {:error, %Stripe.Error{source: :network, code: :network_error, message: "timeout"}}
      )

      query = subscribe_without_card_mutation(context.plans.plan_pro_sanbase.id)

      capture_log(fn ->
        assert execute_mutation_with_error(context.conn, query) =~
                 "A card is required to start the free trial."
      end)

      refute Sanbase.MimicHelpers.called?(StripeApi, :create_subscription, [:_])
    end

    test "a trial is started with the card the customer already has saved", context do
      set_stripe_customer(context.user)
      stub_customer_has_payment_method({:ok, true})

      query = subscribe_without_card_mutation(context.plans.plan_pro_sanbase.id)
      response = execute_mutation(context.conn, query, "subscribe")

      assert Sanbase.MimicHelpers.called?(StripeApi, :create_subscription, [%{trial_end: :_}])
      assert response["plan"]["name"] == context.plans.plan_pro_sanbase.name
    end

    test "no card is asked for when the plan gives no trial", context do
      query = subscribe_without_card_mutation(context.plans.plan_max_sanbase.id)
      execute_mutation(context.conn, query, "subscribe")

      assert Sanbase.MimicHelpers.called?(StripeApi, :create_subscription, [:_])
      refute Sanbase.MimicHelpers.called?(StripeApi, :create_subscription, [%{trial_end: :_}])
    end

    test "no card is asked for when the user has already used the trial", context do
      insert(:subscription_pro_sanbase, status: :canceled, user: context.user)

      query = subscribe_without_card_mutation(context.plans.plan_pro_sanbase.id)
      execute_mutation(context.conn, query, "subscribe")

      assert Sanbase.MimicHelpers.called?(StripeApi, :create_subscription, [:_])
      refute Sanbase.MimicHelpers.called?(StripeApi, :create_subscription, [%{trial_end: :_}])
    end

    test "subscribe when already subscribed to this plan", context do
      insert(:subscription_pro_sanbase, status: :active, user: context.user)

      capture_log(fn ->
        query = subscribe_mutation(context.plans.plan_pro_sanbase.id)
        error_msg = execute_mutation_with_error(context.conn, query)
        assert error_msg =~ "You are already subscribed to Sanbase by Santiment / PRO"
      end)
    end
  end

  describe "update_subscription mutation" do
    test "successfully upgrade plan from ESSENTIAL to PRO", context do
      subscription = insert(:subscription_essential, user: context.user, stripe_id: "stripe_id")
      query = update_subscription_mutation(subscription.id, context.plans.plan_pro.id)
      response = execute_mutation(context.conn, query, "updateSubscription")

      assert response["plan"]["name"] == context.plans.plan_pro.name
    end

    test "cannot move a subscription onto a custom plan", context do
      subscription = insert(:subscription_essential, user: context.user, stripe_id: "stripe_id")

      bespoke =
        insert(:plan_custom, id: 1_501, name: "CUSTOM_ACME", product: context.plans.product_api)

      for plan <- [context.plans.plan_custom, bespoke] do
        query = update_subscription_mutation(subscription.id, plan.id)

        capture_log(fn ->
          assert execute_mutation_with_error(context.conn, query) =~
                   "Custom plans cannot be subscribed to directly"
        end)
      end

      refute Sanbase.MimicHelpers.called?(StripeApi, :upgrade_downgrade, [:_, :_, :_])
    end

    test "returns error if subscription is scheduled for cancellation", context do
      subscription =
        insert(:subscription_essential,
          user: context.user,
          stripe_id: "stripe_id",
          cancel_at_period_end: true,
          current_period_end: Timex.now()
        )

      query = update_subscription_mutation(subscription.id, context.plans.plan_pro.id)

      assert capture_log(fn ->
               error_msg = execute_mutation_with_error(context.conn, query)

               assert error_msg =~
                        "Subscription is scheduled for cancellation at the end of the paid period"
             end) =~ "Subscription is scheduled for cancellation at the end of the paid period"
    end

    for status <- [:incomplete, :incomplete_expired, :canceled, :unpaid] do
      test "returns error if subscription status is #{status}", context do
        subscription =
          insert(:subscription_essential,
            user: context.user,
            stripe_id: "stripe_id",
            status: unquote(status)
          )

        query = update_subscription_mutation(subscription.id, context.plans.plan_pro.id)

        error = "Cannot upgrade or downgrade a subscription with status #{unquote(status)}"

        assert capture_log(fn ->
                 assert execute_mutation_with_error(context.conn, query) == error
               end) =~ error

        refute Sanbase.MimicHelpers.called?(StripeApi, :upgrade_downgrade, [:_, :_, :_])
      end
    end

    test "when not existing plan provided - returns proper error", context do
      subscription = insert(:subscription_essential, user: context.user, stripe_id: "stripe_id")
      query = update_subscription_mutation(subscription.id, -1)

      assert capture_log(fn ->
               error_msg = execute_mutation_with_error(context.conn, query)

               assert error_msg =~
                        "Cannot find plan with id -1"
             end) =~ "Cannot find plan with id -1"
    end

    test "when not existing subscription provided - returns proper error", context do
      query = update_subscription_mutation(-1, context.plans.plan_pro.id)

      assert capture_log(fn ->
               error_msg = execute_mutation_with_error(context.conn, query)

               assert error_msg =~ "Cannot find subscription with id -1"
             end) =~ "Cannot find subscription with id -1"
    end

    test "when updating not own subscription - returns error", context do
      user2 = insert(:user)

      subscription = insert(:subscription_essential, user: user2, stripe_id: "stripe_id")

      query = update_subscription_mutation(subscription.id, context.plans.plan_pro.id)

      assert capture_log(fn ->
               error_msg = execute_mutation_with_error(context.conn, query)

               assert error_msg =~
                        "Cannot find subscription with id #{subscription.id} for user with id #{context.user.id}. Either this subscription doesn not exist or it does not belong to the user."
             end) =~ "Cannot find subscription with id"
    end

    test "when retrieving subscription from Stripe fails - returns generic error", context do
      Sanbase.MimicHelpers.stub_mocks([
        {StripeApi, [],
         [
           upgrade_downgrade: fn _, _, _ ->
             {:error, %Stripe.Error{message: "test error", source: "ala", code: "bala"}}
           end
         ]}
      ])

      subscription = insert(:subscription_essential, user: context.user, stripe_id: "stripe_id")
      query = update_subscription_mutation(subscription.id, context.plans.plan_pro.id)

      assert capture_log(fn ->
               error_msg = execute_mutation_with_error(context.conn, query)

               assert error_msg =~ "test error"
             end) =~ "test error"
    end

    test "when updating subscription in Stripe fails - returns generic error", context do
      Sanbase.MimicHelpers.stub_mocks([
        {Sanbase.StripeApi, [],
         [
           upgrade_downgrade: fn _, _, _ ->
             {:error, %Stripe.Error{message: "test error", source: "ala", code: "bala"}}
           end
         ]}
      ])

      subscription = insert(:subscription_essential, user: context.user, stripe_id: "stripe_id")
      query = update_subscription_mutation(subscription.id, context.plans.plan_pro.id)

      assert capture_log(fn ->
               error_msg = execute_mutation_with_error(context.conn, query)

               assert error_msg =~ "test error"
             end) =~ "test error"
    end

    test "a trialing Sanbase PRO subscription cannot be moved up", context do
      subscription = insert_trialing(:subscription_pro_sanbase, context.user)

      for plan <- [context.plans.plan_pro_plus_sanbase, context.plans.plan_max_sanbase] do
        assert_trial_plan_change_refused(context.conn, subscription, plan)
      end

      refute Sanbase.MimicHelpers.called?(StripeApi, :upgrade_downgrade, [:_, :_, :_])
    end

    test "a trialing subscription can be downgraded, keeping the trial and charging nothing",
         context do
      subscription = insert_trialing(:subscription_pro_sanbase, context.user)
      basic = context.plans.plan_basic_sanbase

      query = update_subscription_mutation(subscription.id, basic.id)
      execute_mutation(context.conn, query, "updateSubscription")

      assert Sanbase.MimicHelpers.called?(StripeApi, :upgrade_downgrade, [:_, %{id: basic.id}, :_])

      refute Sanbase.MimicHelpers.called?(StripeApi, :update_subscription, [
               :_,
               %{trial_end: "now"}
             ])
    end

    test "a trialing subscription on a plan that is never trialled can change interval",
         context do
      # A Business trial is given by hand and can be on any Business plan.
      subscription = insert_trialing(:subscription_business_max_monthly, context.user)
      yearly = context.plans.plan_business_max_yearly

      query = update_subscription_mutation(subscription.id, yearly.id)
      execute_mutation(context.conn, query, "updateSubscription")

      assert Sanbase.MimicHelpers.called?(StripeApi, :upgrade_downgrade, [
               :_,
               %{id: yearly.id},
               :_
             ])

      refute Sanbase.MimicHelpers.called?(StripeApi, :update_subscription, [
               :_,
               %{trial_end: "now"}
             ])
    end

    test "a trialing BUSINESS_MAX subscription can be downgraded to BUSINESS_PRO", context do
      subscription = insert_trialing(:subscription_business_max_monthly, context.user)

      for plan <- [
            context.plans.plan_business_pro_monthly,
            context.plans.plan_business_pro_yearly
          ] do
        query = update_subscription_mutation(subscription.id, plan.id)
        execute_mutation(context.conn, query, "updateSubscription")

        assert Sanbase.MimicHelpers.called?(StripeApi, :upgrade_downgrade, [
                 :_,
                 %{id: plan.id},
                 :_
               ])
      end
    end

    test "a trialing SanAPI PRO subscription cannot be moved to Business", context do
      subscription = insert_trialing(:subscription_pro, context.user)

      for plan <- [
            context.plans.plan_business_pro_monthly,
            context.plans.plan_business_max_monthly
          ] do
        assert_trial_plan_change_refused(context.conn, subscription, plan)
      end

      refute Sanbase.MimicHelpers.called?(StripeApi, :upgrade_downgrade, [:_, :_, :_])
    end

    test "a trialing BUSINESS_PRO subscription cannot be moved up to BUSINESS_MAX", context do
      subscription = insert_trialing(:subscription_business_pro_monthly, context.user)

      assert_trial_plan_change_refused(
        context.conn,
        subscription,
        context.plans.plan_business_max_monthly
      )

      refute Sanbase.MimicHelpers.called?(StripeApi, :upgrade_downgrade, [:_, :_, :_])
    end

    test "a subscription whose status is stale but whose trial has not ended is still guarded",
         context do
      subscription =
        insert(:subscription_pro_sanbase,
          user: context.user,
          stripe_id: "stripe_id",
          status: :active,
          trial_end: DateTime.utc_now() |> DateTime.add(3, :day) |> DateTime.truncate(:second)
        )

      assert_trial_plan_change_refused(context.conn, subscription, context.plans.plan_max_sanbase)

      refute Sanbase.MimicHelpers.called?(StripeApi, :upgrade_downgrade, [:_, :_, :_])
    end

    test "a trialing subscription can move between trialled plans", context do
      subscription = insert_trialing(:subscription_pro_sanbase, context.user)
      yearly = context.plans.plan_pro_sanbase_yearly

      query = update_subscription_mutation(subscription.id, yearly.id)
      execute_mutation(context.conn, query, "updateSubscription")

      assert Sanbase.MimicHelpers.called?(StripeApi, :upgrade_downgrade, [
               :_,
               %{id: yearly.id},
               :_
             ])
    end

    test "a subscription whose trial has ended can change interval", context do
      subscription =
        insert(:subscription_pro_sanbase,
          user: context.user,
          stripe_id: "stripe_id",
          status: :active,
          trial_end: DateTime.utc_now() |> DateTime.add(-3, :day) |> DateTime.truncate(:second)
        )

      yearly = context.plans.plan_pro_sanbase_yearly
      query = update_subscription_mutation(subscription.id, yearly.id)

      execute_mutation(context.conn, query, "updateSubscription")

      assert Sanbase.MimicHelpers.called?(StripeApi, :upgrade_downgrade, [
               :_,
               %{id: yearly.id},
               :_
             ])
    end

    test "a non-trialing Sanbase PRO subscription can be upgraded to MAX", context do
      subscription =
        insert(:subscription_pro_sanbase,
          user: context.user,
          stripe_id: "stripe_id",
          status: :active,
          trial_end: DateTime.utc_now() |> DateTime.add(-3, :day) |> DateTime.truncate(:second)
        )

      query = update_subscription_mutation(subscription.id, context.plans.plan_max_sanbase.id)

      execute_mutation(context.conn, query, "updateSubscription")
      assert Sanbase.MimicHelpers.called?(StripeApi, :upgrade_downgrade, [:_, :_, :_])
    end

    test "a subscription cannot be moved to another product's plan", context do
      # Otherwise the user is left with no Sanbase subscription and becomes eligible
      # for the Sanbase PRO trial again.
      subscription =
        insert(:subscription_pro_sanbase,
          user: context.user,
          stripe_id: "stripe_id",
          status: :active
        )

      query = update_subscription_mutation(subscription.id, context.plans.plan_pro.id)

      assert capture_log(fn ->
               assert execute_mutation_with_error(context.conn, query) =~
                        "as it is a different product"
             end) =~ "as it is a different product"

      refute Sanbase.MimicHelpers.called?(StripeApi, :upgrade_downgrade, [:_, :_, :_])

      reloaded = Sanbase.Repo.reload!(subscription) |> Sanbase.Repo.preload(:plan)
      assert reloaded.plan_id == subscription.plan_id
      assert reloaded.plan.product_id == Sanbase.Billing.Product.product_sanbase()
    end
  end

  describe "cancel_subscription_at_period_end mutation" do
    test "successfully cancel subscription", context do
      period_end = Timex.shift(Timex.now(), days: 3) |> DateTime.truncate(:second)

      subscription =
        insert(:subscription_pro_sanbase,
          user: context.user,
          stripe_id: "stripe_id",
          current_period_end: period_end
        )

      self = self()
      ref = make_ref()

      Mimic.stub(Sanbase.Messaging.Discord, :send_notification, fn _, _, payload ->
        send(self, {ref, payload})
        :ok
      end)

      query = cancel_subscription_at_period_end_mutation(subscription.id)
      response = execute_mutation(context.conn, query, "cancelSubscription")

      assert response["isScheduledForCancellation"]

      assert response["scheduledForCancellationAt"] == DateTime.to_iso8601(period_end)

      assert_receive({^ref, msg}, 1000)

      # The subscription lastest a few seconds and it has 2 days, 23 hours left,
      # so this is rounded to just 2 days. The messages are an approxiamation
      # and does not change the behaviour in any way
      assert msg =~ "New cancellation scheduled for `#{period_end}`"
      assert msg =~ "Subscription status before cancellation: `active`"
      assert msg =~ "Subscription time left: 2 days"
      assert msg =~ "Subscription lasted: 0 days"
    end

    test "returns error if subscription is scheduled for cancellation", context do
      subscription =
        insert(:subscription_essential,
          user: context.user,
          stripe_id: "stripe_id",
          cancel_at_period_end: true,
          current_period_end: Timex.now()
        )

      query = cancel_subscription_at_period_end_mutation(subscription.id)

      assert capture_log(fn ->
               error_msg = execute_mutation_with_error(context.conn, query)

               assert error_msg =~
                        "Subscription is scheduled for cancellation at the end of the paid period"
             end) =~ "Subscription is scheduled for cancellation at the end of the paid period"
    end

    test "when cancelling not own subscription - returns error", context do
      user2 = insert(:user)

      subscription = insert(:subscription_essential, user: user2, stripe_id: "stripe_id")

      query = cancel_subscription_at_period_end_mutation(subscription.id)

      assert capture_log(fn ->
               error_msg = execute_mutation_with_error(context.conn, query)

               assert error_msg =~
                        "Cannot find subscription with id #{subscription.id} for user with id #{context.user.id}. Either this subscription doesn not exist or it does not belong to the user."
             end) =~ "Cannot find subscription with id"
    end

    test "when not existing subscription provided - returns proper error", context do
      query = cancel_subscription_at_period_end_mutation(-1)

      assert capture_log(fn ->
               error_msg = execute_mutation_with_error(context.conn, query)

               assert error_msg =~ "Cannot find subscription with id -1"
             end) =~ "Cannot find subscription with id -1"
    end

    test "when updating subscription in Stripe fails - returns generic error", context do
      Sanbase.MimicHelpers.stub_mocks([
        {StripeApi, [:passthrough],
         [
           cancel_subscription_at_period_end: fn _ ->
             {:error, %Stripe.Error{message: "test error", source: "ala", code: "bala"}}
           end
         ]}
      ])

      subscription = insert(:subscription_essential, user: context.user, stripe_id: "stripe_id")
      query = cancel_subscription_at_period_end_mutation(subscription.id)

      assert capture_log(fn ->
               error_msg = execute_mutation_with_error(context.conn, query)

               assert error_msg =~ "test error"
             end) =~ "test error"
    end
  end

  describe "renew_cancelled_subscription mutation" do
    test "successfully renew subscription", context do
      subscription =
        insert(:subscription_essential,
          user: context.user,
          stripe_id: "stripe_id",
          cancel_at_period_end: true,
          current_period_end: Timex.shift(Timex.now(), days: 10)
        )

      query = renew_cancelled_subscription_mutation(subscription.id)
      response = execute_mutation(context.conn, query, "renewCancelledSubscription")

      assert response["cancelAtPeriodEnd"] == false
    end

    test "when subscription is not scheduled for cancellation - returns error", context do
      subscription =
        insert(:subscription_essential,
          user: context.user,
          stripe_id: "stripe_id",
          cancel_at_period_end: false,
          current_period_end: Timex.shift(Timex.now(), days: -1)
        )

      query = renew_cancelled_subscription_mutation(subscription.id)

      assert capture_log(fn ->
               error_msg = execute_mutation_with_error(context.conn, query)

               assert error_msg =~
                        "Subscription is not scheduled for cancellation so it cannot be renewed"
             end) =~
               "Subscription is not scheduled for cancellation so it cannot be renewed"
    end

    test "when not existing subscription provided - returns error", context do
      query = update_subscription_mutation(-1, context.plans.plan_pro.id)

      assert capture_log(fn ->
               error_msg = execute_mutation_with_error(context.conn, query)

               assert error_msg =~ "Cannot find subscription with id -1"
             end) =~ "Cannot find subscription with id -1"
    end

    test "when renewing not own subscription - returns error", context do
      user2 = insert(:user)

      subscription =
        insert(:subscription_essential,
          user: user2,
          stripe_id: "stripe_id",
          cancel_at_period_end: true,
          current_period_end: Timex.shift(Timex.now(), days: -1)
        )

      query = renew_cancelled_subscription_mutation(subscription.id)

      assert capture_log(fn ->
               error_msg = execute_mutation_with_error(context.conn, query)

               assert error_msg =~
                        "Cannot find subscription with id #{subscription.id} for user with id #{context.user.id}. Either this subscription doesn not exist or it does not belong to the user."
             end) =~ "Cannot find subscription with id"
    end

    test "when renewing subscription after end period - returns error", context do
      subscription =
        insert(:subscription_essential,
          user: context.user,
          stripe_id: "stripe_id",
          cancel_at_period_end: true,
          current_period_end: Timex.shift(Timex.now(), days: -1)
        )

      query = renew_cancelled_subscription_mutation(subscription.id)

      assert capture_log(fn ->
               error_msg = execute_mutation_with_error(context.conn, query)

               assert error_msg =~
                        "Cancelled subscription has already reached the end period"
             end) =~ "Cancelled subscription has already reached the end period"
    end

    test "when updating subscription in Stripe fails - returns generic error", context do
      Sanbase.MimicHelpers.stub_mocks([
        {StripeApi, [:passthrough],
         [
           update_subscription: fn _, _ ->
             {:error, %Stripe.Error{message: "test error", source: "ala", code: "bala"}}
           end
         ]}
      ])

      subscription =
        insert(:subscription_essential,
          user: context.user,
          stripe_id: "stripe_id",
          cancel_at_period_end: true,
          current_period_end: Timex.shift(Timex.now(), days: 10)
        )

      query = renew_cancelled_subscription_mutation(subscription.id)

      assert capture_log(fn ->
               error_msg = execute_mutation_with_error(context.conn, query)

               assert error_msg =~ "test error"
             end) =~ "test error"
    end
  end

  defp check_coupon(coupon) do
    """
    {
      getCoupon(coupon: "#{coupon}") {
        isValid
        id
        name
        amountOff
        percentOff
      }
    }
    """
  end

  defp current_user_query do
    """
    {
      currentUser {
        subscriptions {
          plan {
            id
            name
            product {
              name
            }
          }
        }
      }
    }
    """
  end

  defp listed_plan_names(conn) do
    conn
    |> execute_query(products_with_plans_query(), "productsWithPlans")
    |> Enum.flat_map(fn product -> Enum.map(product["plans"], & &1["name"]) end)
  end

  defp products_with_plans_query() do
    """
    {
      productsWithPlans {
        id
        name
        plans {
          id
          name
          product {
            id
            name
          }
          apiCallLimits {
            month
            hour
            minute
          }
        }
      }
    }
    """
  end

  defp subscribe_mutation(plan_id) do
    """
    mutation {
      subscribe(card_token: "card_token", plan_id: #{plan_id}) {
        id,
        status
        plan {
          id
          name
          interval
          amount
          product {
            name
          }
        }
      }
    }
    """
  end

  defp subscribe_without_card_mutation(plan_id) do
    """
    mutation {
      subscribe(plan_id: #{plan_id}) {
        id
        status
        plan {
          name
        }
      }
    }
    """
  end

  defp set_stripe_customer(user) do
    user
    |> Ecto.Changeset.change(stripe_customer_id: "cus_saved_" <> Ecto.UUID.generate())
    |> Sanbase.Repo.update!()
  end

  defp stub_customer_has_payment_method(result) do
    Sanbase.MimicHelpers.stub_mocks([
      {StripeApi, [:passthrough], [customer_has_payment_method?: fn _ -> result end]}
    ])
  end

  defp subscribe_with_coupon_mutation(plan_id, coupon) do
    """
    mutation {
      subscribe(card_token: "card_token", plan_id: #{plan_id}, coupon: "#{coupon}") {
        id,
        status
        plan {
          id
          name
          interval
          amount
          product {
            name
          }
        }
      }
    }
    """
  end

  defp update_subscription_mutation(subscription_id, plan_id) do
    """
    mutation {
      updateSubscription(subscriptionId: #{subscription_id}, planId: #{plan_id}) {
        plan {
          id
          name
          interval
          amount
          product {
            id
            name
          }
        }
      }
    }
    """
  end

  defp assert_trial_plan_change_refused(conn, subscription, plan) do
    query = update_subscription_mutation(subscription.id, plan.id)

    capture_log(fn ->
      assert execute_mutation_with_error(conn, query) =~
               "is not available during the free trial",
             "#{plan.name} (#{plan.interval}) must be refused"
    end)
  end

  defp insert_trialing(factory, user) do
    insert(factory,
      user: user,
      stripe_id: "stripe_id",
      status: :trialing,
      trial_end: DateTime.utc_now() |> DateTime.add(10, :day) |> DateTime.truncate(:second)
    )
  end

  defp renew_cancelled_subscription_mutation(subscription_id) do
    """
    mutation {
      renewCancelledSubscription(subscriptionId: #{subscription_id}) {
        currentPeriodEnd
        cancelAtPeriodEnd
      }
    }
    """
  end

  defp cancel_subscription_at_period_end_mutation(subscription_id) do
    """
    mutation {
      cancelSubscription(subscriptionId: #{subscription_id}) {
        isScheduledForCancellation
        scheduledForCancellationAt
      }
    }
    """
  end

  defp update_customer_card() do
    """
    mutation {
      updateDefaultPaymentInstrument(cardToken: "token")
    }
    """
  end

  defp delete_customer_card() do
    """
    mutation {
      deleteDefaultPaymentInstrument
    }
    """
  end

  # defp check_annual_discount_eligibility() do
  #   """
  #   {
  #     checkAnnualDiscountEligibility {
  #       isEligible
  #       discount {
  #         percentOff
  #         expireAt
  #       }
  #     }
  #   }
  #   """
  # end

  defp stub_coupon_interval(interval) do
    Sanbase.MimicHelpers.stub_mocks([
      {StripeApi, [:passthrough],
       [
         retrieve_coupon: fn _ ->
           {:ok, %Stripe.Coupon{id: @coupon_code, metadata: %{"interval" => interval}}}
         end
       ]}
    ])
  end
end

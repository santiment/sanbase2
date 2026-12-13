defmodule Sanbase.MCP.Knowledge.GrantTrialToolTest do
  use Sanbase.DataCase, async: false

  import Sanbase.Factory
  import Mock

  alias Anubis.Server.Frame
  alias Anubis.Server.Response
  alias Sanbase.Accounts.UserRole
  alias Sanbase.Billing.Subscription
  alias Sanbase.Billing.Subscription.PromoTrial
  alias Sanbase.MCP.Knowledge.GrantTrialTool
  alias Sanbase.MCP.Knowledge.GetUserAccountTool
  alias Sanbase.Repo
  alias Sanbase.StripeApi
  alias Sanbase.StripeApiTestResponse

  @moduletag capture_log: true

  setup_with_mocks([
    {StripeApi, [:passthrough],
     [
       create_subscription: fn args ->
         send(self(), {:stripe_create_subscription, args})
         StripeApiTestResponse.create_subscription_resp(status: "trialing")
       end
     ]}
  ]) do
    support = insert(:user, email: "support@santiment.net")
    {:ok, _} = UserRole.create(support.id, role(:trial_granter).id)
    customer = insert(:user, email: "customer@example.com", stripe_customer_id: "cus_trial")

    %{support: support, customer: customer, frame: Frame.new(%{current_user: support})}
  end

  defp call(tool, params, frame) do
    {:reply, %Response{} = response, _frame} = tool.execute(params, frame)
    protocol = Response.to_protocol(response)
    [%{"text" => text}] = protocol["content"]

    if protocol["isError"], do: {:error, text}, else: {:ok, Jason.decode!(text)}
  end

  defp grant(params, frame), do: call(GrantTrialTool, params, frame)

  test "grants the trial and records who granted it", context do
    %{customer: customer, support: support, frame: frame, plans: plans} = context
    plan = plans.plan_pro

    assert {:ok, result} =
             grant(%{user_id: customer.id, plan_id: plan.id, trial_days: 30}, frame)

    assert result["granted"] == true
    assert result["user_id"] == customer.id
    assert result["plan"]["plan_id"] == plan.id
    assert is_integer(result["promo_trial_id"])

    assert_receive {:stripe_create_subscription, args}
    assert args.customer == "cus_trial"
    assert args.items == [%{plan: plan.stripe_id}]
    assert args.cancel_at == args.trial_end - 60

    assert args.metadata == %{
             "promo_trial_source" => "mcp",
             "granted_by_user_id" => to_string(support.id),
             "granted_by_email" => "support@santiment.net"
           }

    promo_trial = Repo.get!(PromoTrial, result["promo_trial_id"])
    assert promo_trial.user_id == customer.id
    assert promo_trial.granted_by_id == support.id
    assert promo_trial.source == :mcp
    assert promo_trial.trial_days == 30
    assert promo_trial.subscription_ids == [result["subscription"]["id"]]

    # And it shows up in the account lookup.
    assert {:ok, %{"promo_trials" => [listed]}} =
             call(GetUserAccountTool, %{user: customer.id}, frame)

    assert %{"granted_by" => "support@santiment.net", "source" => "mcp", "trial_days" => 30} =
             listed
  end

  defp team_member(roles) do
    user = insert(:user, email: "team#{System.unique_integer([:positive])}@santiment.net")
    for role <- roles, do: {:ok, _} = UserRole.create(user.id, role(role).id)
    user
  end

  test "refuses team members without a role that may grant trials", %{
    customer: customer,
    plans: plans
  } do
    for roles <- [[], [:admin_panel_viewer]] do
      assert {:error, "[permanent] Granting a trial needs the Trial Granter" <> _} =
               grant(
                 %{user_id: customer.id, plan_id: plans.plan_pro.id, trial_days: 14},
                 Frame.new(%{current_user: team_member(roles)})
               )
    end

    refute_received {:stripe_create_subscription, _}
    refute Repo.exists?(PromoTrial)
  end

  test "admin panel editors and owners may grant trials too", %{plans: plans} do
    for role <- [:admin_panel_editor, :admin_panel_owner] do
      customer = insert(:user, stripe_customer_id: "cus_#{role}")

      assert {:ok, %{"granted" => true}} =
               grant(
                 %{user_id: customer.id, plan_id: plans.plan_pro.id, trial_days: 14},
                 Frame.new(%{current_user: team_member([role])})
               )
    end
  end

  test "allows at most 90 days", %{customer: customer, frame: frame, plans: plans} do
    for days <- [0, -1, 91, 365] do
      assert {:error, "[permanent] trial_days must be between 1 and 90" <> _} =
               grant(%{user_id: customer.id, plan_id: plans.plan_pro.id, trial_days: days}, frame)
    end

    refute_received {:stripe_create_subscription, _}

    assert {:ok, _} =
             grant(%{user_id: customer.id, plan_id: plans.plan_pro.id, trial_days: 90}, frame)

    assert_received {:stripe_create_subscription, _}
  end

  test "refuses plans that are not in list_trial_plans", %{
    customer: customer,
    frame: frame,
    plans: plans
  } do
    for plan <- [plans.plan_free, plans.plan_custom, plans.plan_free_sanbase] do
      assert {:error, "[permanent] Plan " <> _} =
               grant(%{user_id: customer.id, plan_id: plan.id, trial_days: 14}, frame)
    end

    assert {:error, "[permanent] Plan " <> _} =
             grant(%{user_id: customer.id, plan_id: 999_999, trial_days: 14}, frame)

    refute_received {:stripe_create_subscription, _}
  end

  test "refuses an unknown user", %{frame: frame, plans: plans} do
    for user_id <- [0, 999_999_999, 99_999_999_999_999_999_999] do
      assert {:error, "[permanent] No user with id" <> _} =
               grant(%{user_id: user_id, plan_id: plans.plan_pro.id, trial_days: 14}, frame)
    end
  end

  test "refuses when the user already has a current subscription to the product", %{
    customer: customer,
    frame: frame,
    plans: plans
  } do
    %Subscription{id: sub_id} = insert(:subscription_pro, user: customer)

    assert {:error, "[permanent] User " <> message} =
             grant(
               %{
                 user_id: customer.id,
                 plan_id: plans.plan_business_pro_monthly.id,
                 trial_days: 14
               },
               frame
             )

    assert message =~ "subscription (id #{sub_id})"
    refute_received {:stripe_create_subscription, _}

    # A different product is fine.
    assert {:ok, _} =
             grant(
               %{user_id: customer.id, plan_id: plans.plan_pro_sanbase.id, trial_days: 14},
               frame
             )
  end
end

defmodule Sanbase.MCP.Knowledge.ListTrialPlansToolTest do
  use Sanbase.DataCase, async: false

  import Sanbase.Factory

  alias Anubis.Server.Frame
  alias Anubis.Server.Response
  alias Sanbase.MCP.Knowledge.ListTrialPlansTool

  setup context do
    support = insert(:user, email: "support@santiment.net")
    Map.put(context, :frame, Frame.new(%{current_user: support}))
  end

  defp call(frame) do
    {:reply, %Response{} = response, _frame} = ListTrialPlansTool.execute(%{}, frame)
    %{"content" => [%{"text" => text}]} = Response.to_protocol(response)
    Jason.decode!(text)
  end

  defp plan_by_id(result, id), do: Enum.find(result["plans"], &(&1["plan_id"] == id))

  test "lists the plans with their API call limits", %{frame: frame, plans: plans} do
    result = call(frame)

    assert result["max_trial_days"] == 90

    assert %{
             "product" => "Sanapi by Santiment",
             "plan" => "PRO",
             "interval" => "month",
             "price" => "359.00 USD / month",
             "api_call_limits" => %{"month" => 600_000, "hour" => 30_000, "minute" => 600},
             "response_size_limit_mb_per_month_during_trial" => 40_000
           } = plan_by_id(result, plans.plan_pro.id)

    assert %{
             "plan" => "PRO",
             "api_call_limits" => %{"month" => 5000, "hour" => 1000, "minute" => 100}
           } = plan_by_id(result, plans.plan_pro_sanbase.id)

    # ESSENTIAL is metered as BASIC.
    assert %{"api_call_limits" => %{"month" => 300_000}} =
             plan_by_id(result, plans.plan_essential.id)
  end

  test "leaves out free, unlimited, bundle and PPP plans", %{
    frame: frame,
    plans: plans,
    product_api: product_api
  } do
    bundle =
      insert(:plan_pro,
        id: 9001,
        stripe_id: "plan_9001",
        name: "BUNDLE",
        product: product_api,
        amount: 0
      )

    ppp =
      insert(:plan_pro,
        id: 9002,
        stripe_id: "plan_9002",
        name: "PRO",
        product: product_api,
        is_ppp: true
      )

    deprecated =
      insert(:plan_pro,
        id: 9003,
        stripe_id: "plan_9003",
        name: "PRO",
        product: product_api,
        is_deprecated: true
      )

    ids = call(frame)["plans"] |> Enum.map(& &1["plan_id"])

    for excluded <- [
          plans.plan_free.id,
          plans.plan_free_sanbase.id,
          plans.plan_custom.id,
          bundle.id,
          ppp.id,
          deprecated.id
        ] do
      refute excluded in ids
    end
  end
end

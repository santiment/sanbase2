defmodule Sanbase.MCP.Knowledge.ListTrialPlansTool do
  @moduledoc """
  List the plans a free trial can be granted on with `grant_trial`, with the API call
  limits each one gives. Pass a plan's `plan_id` to `grant_trial`.

  Reading the result:
  - `product` is SanAPI (API access) or Sanbase (the sanbase.net app, which also comes
    with API access). Limits are never summed: when a user has both, the rate limiter
    uses the SanAPI subscription.
  - `api_call_limits` are per calendar month/hour/minute in UTC, `nil` when the plan has
    no fixed limits.
  - `response_size_limit_mb_per_month_during_trial`: while trialing, the user is also
    blocked for the rest of the month once their API responses add up to this size.
  - A trial is cancelled automatically just before it ends, so the user is never charged
    and the billing `interval` makes no difference. Prefer the monthly plan.
  """

  use Anubis.Server.Component, type: :tool

  alias Anubis.Server.Response
  alias Sanbase.ApiCallLimit.Restrictions
  alias Sanbase.Billing.Plan
  alias Sanbase.Billing.Product
  alias Sanbase.Billing.Subscription.PromoTrial

  def name(), do: "list_trial_plans"

  @impl true
  def annotations() do
    %{
      "title" => "List Trial Plans",
      "readOnlyHint" => true,
      "destructiveHint" => false,
      "openWorldHint" => false
    }
  end

  schema do
  end

  @impl true
  def execute(_params, frame) do
    plans = Enum.map(PromoTrial.grantable_plans(), &plan_row/1)

    {:reply,
     Response.json(Response.tool(), %{
       max_trial_days: Sanbase.MCP.Knowledge.GrantTrialTool.max_trial_days(),
       plans: plans
     }), frame}
  end

  @doc false
  def plan_row(%Plan{} = plan) do
    %{
      plan_id: plan.id,
      product: plan.product.name,
      plan: plan.name,
      interval: plan.interval,
      price: format_price(plan),
      api_call_limits: Plan.api_call_limits(plan),
      response_size_limit_mb_per_month_during_trial: response_size_limit(plan)
    }
  end

  defp response_size_limit(%Plan{} = plan) do
    key = Restrictions.key(Product.code_by_id(plan.product_id), Plan.canonical_name(plan.name))
    Map.get(Restrictions.response_size_limits_mb_per_month(), key)
  end

  # Plan amounts are in cents.
  defp format_price(%Plan{amount: amount, currency: currency, interval: interval})
       when is_integer(amount) do
    amount = :erlang.float_to_binary(amount / 100, decimals: 2)
    "#{amount} #{currency && String.upcase(currency)} / #{interval}"
  end

  defp format_price(_plan), do: nil
end

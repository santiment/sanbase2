defmodule SanbaseWeb.Graphql.Complexity do
  alias Sanbase.Billing.Plan
  alias Sanbase.Billing.Subscription

  require Logger

  @compile inline: [
             calculate_complexity: 5,
             interval_seconds: 1,
             years_difference_weighted: 2,
             metric_from_get_metric_api: 1
           ]
  @doc ~S"""
  Returns the complexity as a real number.

  For basic authorization:
    Internal services use basic authentication. Return complexity = 0 to allow them
    to access everything without limits.

  For apikey/jwt/anon authorized users:
    Returns the complexity of the query. It is the number of intervals in the period
    'from-to' multiplied by the child complexity. The child complexity is the number
    of fields that will be returned for a single price point. The calculation is done
    based only on the supplied arguments and avoids accessing the DB if the query
    is rejected.
  """

  def from_to_interval(_, _, %Absinthe.Complexity{context: %{auth: %{auth_method: :basic}}}),
    do: 0

  def from_to_interval(args, child_complexity, %Absinthe.Complexity{
        context: context,
        definition: definition
      }) do
    from_to_interval(args, child_complexity, context, metric_from_get_metric_api(definition))
  end

  @doc ~s"""
  Same as `from_to_interval/3`, for callers outside of Absinthe's complexity
  analysis that already have the context and the metric, like
  `MetricResolver.timeseries_data_complexity/3`.
  """
  def from_to_interval(_, _, %{auth: %{auth_method: :basic}}, _metric), do: 0

  def from_to_interval(args, child_complexity, context, metric) do
    args
    |> calculate_complexity(child_complexity, context, metric, use_selector_weight: false)
    |> divide_by_plan(context)
  end

  def from_to_interval_selector_weight(
        _,
        _,
        %Absinthe.Complexity{context: %{auth: %{auth_method: :basic}}}
      ),
      do: 0

  def from_to_interval_selector_weight(
        args,
        child_complexity,
        %Absinthe.Complexity{context: context, definition: definition}
      ) do
    metric = metric_from_get_metric_api(definition)

    args
    |> calculate_complexity(child_complexity, context, metric, use_selector_weight: true)
    |> divide_by_plan(context)
  end

  # Private functions

  # No catch-all on purpose - an unknown plan fails loudly instead of silently getting
  # FREE-tier complexity. A bundle resolves to its equivalent standard plan first: query
  # cost has nothing to do with the packages bought, and every bundle is named `BUNDLE`.
  defp complexity_divider_number(%Subscription{plan: plan}) do
    case Plan.type(plan.name) do
      :bundle -> divider_for_plan_name(Sanbase.Billing.Plan.Bundle.equivalent_standard_plan())
      _ -> divider_for_plan_name(plan.name)
    end
  end

  defp divider_for_plan_name(plan_name) do
    case plan_name do
      "FREE" -> 1
      "BASIC" -> 4
      "ESSENTIAL" -> 4
      "PRO" -> 5
      "PRO_PLUS" -> 5
      "MAX" -> 5
      "BUSINESS_PRO" -> 6
      "BUSINESS_MAX" -> 7
      "INSTITUTIONAL" -> 7
      "ENTERPRISE" -> 7
      "CUSTOM" -> 7
      # TODO: Move complexity reducer to restrictions map
      "CUSTOM_" <> _ -> 7
    end
  end

  defp divide_by_plan(complexity, %{auth: %{subscription: subscription}})
       when not is_nil(subscription),
       do: div(complexity, complexity_divider_number(subscription))

  defp divide_by_plan(complexity, _context), do: complexity

  defp calculate_complexity(
         %{from: from, to: to} = args,
         child_complexity,
         context,
         metric,
         opts
       )
       when is_number(child_complexity) do
    seconds_difference = Timex.diff(from, to, :seconds) |> abs()
    years_difference_weight = years_difference_weighted(from, to)
    interval_seconds = interval_seconds(args) |> max(1)
    # Weights: child_complexity (selected fields), data_points_count,
    # years_difference_weight (a long span scans more data) and selector_weight
    # (timeseriesDataPerSlug returns 10x the points for 10 assets).
    data_points_count = seconds_difference / interval_seconds

    user_id = get_in(context, [:auth, :current_user, Access.key(:id)])
    selector_weight = selector_weight(args, user_id, opts)

    complexity_weight = complexity_weight(metric)

    child_complexity = if child_complexity == 0, do: 2, else: child_complexity

    [
      selector_weight,
      child_complexity,
      data_points_count,
      years_difference_weight,
      complexity_weight
    ]
    |> Enum.product()
    |> then(fn complexity ->
      plan = get_in(context, [:auth, :plan])

      if complexity > 50_000 and selector_weight > 1 and plan != "FREE" do
        map = context[:auth] || %{}
        plan = map[:plan]
        product = map[:requested_product] || "unknown"
        user_id = (map[:current_user] || %{}) |> Map.get(:id)

        Logger.warning("""
        [ComplexityRestriction] A user's query has exceeded the complexity limit and is: #{complexity}
        Selector weight: #{selector_weight}. Complexity without selector weight: #{complexity / selector_weight}
        Args: metric: #{metric}, from: #{from}, to: #{to}, interval (in seconds) #{interval_seconds}, child_complexity: #{child_complexity}
        Plan: #{plan}, product: #{product}, user_id: #{user_id || "anon"}
        """)
      end

      complexity
    end)
    |> Sanbase.Math.to_integer()
  end

  defp complexity_weight(metric) do
    with metric when is_binary(metric) <- metric,
         weight when is_number(weight) <- Sanbase.Metric.complexity_weight(metric) do
      weight
    else
      _ -> 1
    end
  end

  @assets_count_weight 0.1
  defp selector_weight(args, user_id, opts) do
    if Keyword.get(opts, :use_selector_weight, false) do
      do_selector_weight(args, user_id)
    else
      1
    end
  end

  defp do_selector_weight(args, user_id) do
    # Number of slugs times @assets_count_weight. Could be superlinear instead, e.g.
    # 0.1*x + 0.001*x*x.
    case args do
      %{selector: %{slugs: slugs}} ->
        slugs_list_to_weight(slugs)

      %{selector: %{slug: slug_or_slugs}} ->
        # A binary from the API, a list when it comes from args_to_selector/1.
        List.wrap(slug_or_slugs) |> slugs_list_to_weight()

      _ ->
        # The complexity check runs BEFORE every middleware and returns just a number, so
        # the resolved selector goes to the process dictionary for the middleware to reuse.
        # Pass the same opts as the resolver, so the result in the process dictionary is
        # reused and watchlists are resolved only if accessible by the current user.
        case Sanbase.Project.Selector.args_to_selector(args,
               use_process_dictionary: true,
               user_id: user_id
             ) do
          {:ok, %{slug: slugs}} ->
            slugs_list_to_weight(slugs)

          _ ->
            # Most likely an empty selector - the resolver returns the proper error.
            1
        end
    end
  end

  defp slugs_list_to_weight(slugs) do
    Enum.max([1, length(slugs) * @assets_count_weight])
  end

  # Absinthe's complexity analysis does not expose the parent `getMetric` arguments, so
  # `Complexity.Preprocess` maps each metric subfield's `source_location` to its metric
  # name(s) in the process dictionary. When a fragment is spread under multiple `getMetric`
  # fields, the highest complexity weight wins so complexity is never underestimated.
  defp metric_from_get_metric_api(%{source_location: source_location})
       when not is_nil(source_location) do
    case Process.get(:__metric_name_from_get_metric_api__) do
      %{^source_location => [metric]} ->
        metric

      %{^source_location => [_ | _] = metrics} ->
        Enum.max_by(metrics, &complexity_weight/1)

      _ ->
        nil
    end
  end

  defp metric_from_get_metric_api(_definition), do: nil

  defp interval_seconds(args) do
    case Map.get(args, :interval, "") do
      "" -> "1d"
      interval -> interval
    end
    |> Sanbase.Utils.DateTime.str_to_sec()
  end

  defp years_difference_weighted(from, to) do
    Timex.diff(from, to, :years) |> abs() |> max(2) |> div(2)
  end
end

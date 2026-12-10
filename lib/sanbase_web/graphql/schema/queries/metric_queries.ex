defmodule SanbaseWeb.Graphql.Schema.MetricQueries do
  use Absinthe.Schema.Notation

  import SanbaseWeb.Graphql.Cache, only: [cache_resolve: 2]

  alias SanbaseWeb.Graphql.Resolvers.MetricResolver
  alias SanbaseWeb.Graphql.Middlewares.NormalizeMetricVersion
  alias SanbaseWeb.Graphql.Middlewares.TransformResolution

  object :metric_queries do
    @desc ~s"""
    Return data for a given metric.
    """
    field :get_metric, :metric do
      meta(access: :free)
      arg(:metric, non_null(:string))

      @desc ~s"""
      Version of the metric - either the canonical version ("2.1") or its name
      ("modern_pit:v1"), as listed in metadata { availableVersions }.
      Defaults to "1.0".
      """
      arg(:version, :string)
      arg(:store_executed_clickhouse_sql, :boolean, default_value: false)

      # Must stay first so everything after it sees the canonical version.
      middleware(NormalizeMetricVersion)
      middleware(TransformResolution)
      resolve(&MetricResolver.get_metric/3)
    end

    field :get_available_metrics, list_of(:string) do
      meta(access: :free)

      arg(:product, :products_enum, default_value: :sanapi)
      arg(:plan, :plans_enum)
      arg(:has_incomplete_data, :boolean, default_value: nil)

      @desc ~s"""
      Package slugs to preview when `plan` is `BUNDLE` (e.g. `social`, `market`).
      Required for `BUNDLE`; rejected for every other plan. A bundle's metric set
      cannot be derived from the plan name alone.
      """
      arg(:metric_packages, list_of(non_null(:string)))

      @desc ~s"""
      Accepts PCRE (Perl Compatible Regular Expressions) format

      Example: { getAvailableMetrics(nameRegexFilter: "^mean_age_[\\d]+") }
      """
      arg(:name_regex_filter, :string, default_value: nil)

      # The result depends on the user's metric access level (alpha/beta metrics
      # are filtered out for the rest), so it must be part of the cache key.
      cache_resolve(&MetricResolver.get_available_metrics/3,
        ttl: 300,
        include_user_details_in_key: true
      )
    end

    field :get_available_metrics_for_selector, list_of(:string) do
      meta(access: :free)

      arg(:selector, :metric_target_selector_input_object)

      @desc ~s"""
      Accepts PCRE (Perl Compatible Regular Expressions) format

      Example: { getAvailableMetrics(nameRegexFilter: "^mean_age_[\\d]+") }
      """
      arg(:name_regex_filter, :string, default_value: nil)

      cache_resolve(&MetricResolver.get_available_metrics_for_selector/3,
        ttl: 300,
        include_user_details_in_key: true
      )
    end
  end
end

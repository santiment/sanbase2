defmodule Sanbase.Metric do
  @moduledoc """
  Dispatch module used for fetching metrics.

  This module dispatches the fetching to modules implementing the
  `Sanbase.Metric.Behaviour` behaviour. Such modules are added to the
  @metric_modules list and everything else happens automatically.

  This project is a data-centric application and the metrics are one of the
  main data types provided.

  The module works by either dispatching the functions to the proper module or
  by aggregating data fetched by multiple modules.
  """

  require Logger

  import Sanbase.Metric.MetricReplace,
    only: [maybe_replace_metric: 2, maybe_replace_metrics: 2]

  import Sanbase.Utils.Transform, only: [maybe_sort: 3, maybe_apply_function: 2]

  # Use only the types from the behaviour module
  alias Sanbase.Metric.Behaviour, as: Type
  alias Sanbase.Metric.Helper

  alias Sanbase.Clickhouse.MetricAdapter.Registry
  alias Sanbase.Metric.AvailableMetricsCircuitBreaker, as: CircuitBreaker

  @compile inline: [
             execute_if_aggregation_valid: 3,
             get_module: 1,
             get_module: 2,
             combine_metrics_in_modules: 5
           ]

  @type datetime :: DateTime.t()
  @type metric :: Type.metric()
  @type selector :: Type.selector()
  @type interval :: Type.interval()
  @type operation :: Type.operation()
  @type threshold :: Type.threshold()
  @type direction :: Type.direction()
  @type opts :: Type.opts()

  @typedoc """
  This type is used when the available metrics from many modules are gathered.
  It might be the case that one of these modlues cannot fetch some data (the
  service it uses is down). In this case, instead of breaking everything and
  returning error, return a :nocache result. This will make the API not cache
  the result and the subsequent call will try to compute the result again.
  """
  @type available_metrics_with_nocache_result ::
          {:ok, list(metric)} | {:nocache, {:ok, list(metric)}}

  @default_version "1.0"
  def default_version(), do: @default_version

  # Per-module timeout for the available-metrics fan-out. Modules run in parallel, so this
  # bounds latency at the slowest module. Kept under the resolver's wait budget so one slow
  # module yields a partial `:nocache` result instead of failing the request.
  @available_metrics_module_timeout 20_000

  # An explicit multi-minute TTL (plus jitter) lets each module's list outlive the
  # rehydrating-cache refreshes instead of expiring on the 5-minute default, so a refresh
  # recomputes only stale modules and the refresh waves do not align.
  @available_metrics_module_cache_ttl 1200
  @available_metrics_module_cache_jitter 300

  @doc ~s"""
  Check if `metric` is a valid metric name.
  """
  @spec has_metric?(any()) :: true | {:error, String.t()}
  def has_metric?(metric) do
    case metric in Helper.metrics_mapset() do
      true -> true
      false -> metric_not_available_error(metric)
    end
  end

  @doc ~s"""
  Specify which selectors are required for a given metric. If a required selector
  is not provided, the API call should return an error without attempting to compute
  the result.
  """
  @spec required_selectors(metric) ::
          {:ok, Type.required_selectors_result()} | {:error, String.t()}
  def required_selectors(metric) do
    case metric in Helper.metrics_mapset() do
      true -> {:ok, Map.get(Helper.required_selectors_map(), metric, [])}
      false -> metric_not_available_error(metric)
    end
  end

  @doc ~s"""
  Returns false if the metric is not deprecated.
  Otherwise returns {:error, string} where the string explains since
  when the metric is deprecated.

  The function is intended to be used in a with pipe:
    ...
    false <- hard_deprecated?(metric)
    ...
    ... do
     # do something
    else
      {:error, error_message} ->
        {:error, error_message}
    end
  """
  @spec hard_deprecated?(metric) ::
          false | {:error, String.t()}
  def hard_deprecated?(metric) do
    now = DateTime.utc_now()
    hard_deprecate_after = Map.get(Helper.deprecated_metrics_map(), metric)

    # The metric is deprecated if `hard_deprecate_after` is nil
    # or if the date is in the future
    case hard_deprecate_after do
      nil ->
        false

      _ ->
        case DateTime.compare(now, hard_deprecate_after) do
          :lt -> false
          _ -> {:error, "The metric #{metric} is deprecated since #{hard_deprecate_after}"}
        end
    end
  end

  @doc ~s"""
  Some of the metrics need to be hidden from the API queries
  that return list of available metrics. These metrics will still be fetchable
  if the name is known.
  """
  @spec hidden_metrics() :: MapSet.t()
  def hidden_metrics() do
    Registry.hidden_metrics_mapset()
  end

  @experimental_statuses ["alpha", "beta"]
  @experimental_metrics_cache_key {__MODULE__, :experimental_metrics_by_status}

  @doc ~s"""
  Expire the cached alpha/beta metric sets, so they are rebuilt from the current
  registry statuses. Results already filtered with the old sets stay cached until
  their own TTL expires.
  """
  @spec expire_metrics_by_status_cache() :: :ok
  def expire_metrics_by_status_cache() do
    Sanbase.Cache.clear(@experimental_metrics_cache_key)
  end

  # All not released metrics in a single cache entry: %{status => MapSet of metrics}
  defp experimental_metrics_by_status() do
    {:ok, metrics_by_status} =
      Sanbase.Cache.get_or_store(@experimental_metrics_cache_key, fn ->
        # This is precomputed and fast
        initial =
          Map.new(@experimental_statuses, fn status ->
            {status, MapSet.new(Registry.metrics_by_status(status))}
          end)

        # Few metrics live outside the registry, so per-metric metadata is cheap enough.
        metrics_by_status =
          (Helper.metric_modules() -- [Sanbase.Clickhouse.MetricAdapter])
          |> Enum.reduce(initial, fn module, acc ->
            module.available_metrics()
            |> Enum.reduce(acc, fn metric, status_acc ->
              {:ok, %{status: status}} = module.metadata(metric)

              case status do
                "released" ->
                  status_acc

                status when status in @experimental_statuses ->
                  Map.update!(status_acc, status, &MapSet.put(&1, metric))

                other ->
                  raise ArgumentError,
                        "Unknown status #{inspect(other)} for metric #{inspect(metric)}"
              end
            end)
          end)

        {:ok, metrics_by_status}
      end)

    metrics_by_status
  end

  @doc ~s"""
  The union of all alpha and beta status metrics. These metrics are still
  not released for all users
  """
  @spec experimental_metrics() :: MapSet.t()
  def experimental_metrics() do
    experimental_metrics_by_status() |> Map.values() |> Enum.reduce(&MapSet.union/2)
  end

  @doc ~s"""
  Metrics with alpha status are not released for all users.
  They are available only to users with alpha access level.
  """
  @spec alpha_metrics() :: MapSet.t()
  def alpha_metrics(), do: Map.fetch!(experimental_metrics_by_status(), "alpha")

  @doc ~s"""
  Metrics with beta status are not released for all users.
  They are available only to users with alpha or beta access level.
  """
  @spec beta_metrics() :: MapSet.t()
  def beta_metrics(), do: Map.fetch!(experimental_metrics_by_status(), "beta")

  @doc "Whether a user with the metric access level can use a metric or version with the status."
  @spec status_accessible?(String.t() | nil, String.t() | nil) :: boolean()
  def status_accessible?("alpha", access_level), do: access_level == "alpha"
  def status_accessible?("beta", access_level), do: access_level in ["alpha", "beta"]
  def status_accessible?("released", _access_level), do: true
  def status_accessible?(_unknown, _access_level), do: false

  @doc ~s"""
  Check if a metric has incomplete data.

  Incomplete data applies to daily metrics, whose value for the current day
  is updated many times throughout the day. For example, the value for Daily
  Active Addresses at 18:00 contains only for 3/4 of the day. The value for a given
  day becomes constant only when the next day starts.
  """
  @spec has_incomplete_data?(metric()) :: boolean()
  def has_incomplete_data?(metric) do
    case get_module(metric) do
      nil ->
        metric_not_available_error(metric)

      module when is_atom(module) ->
        module.has_incomplete_data?(metric)
    end
  end

  @spec broken_data(metric(), selector(), DateTime.t(), DateTime.t()) ::
          Type.broken_data_result()
  def broken_data(metric, selector, from, to) do
    metric = maybe_replace_metric(metric, selector)

    case get_module(metric, selector: selector) do
      nil ->
        metric_not_available_error(metric)

      module when is_atom(module) ->
        module.broken_data(metric, selector, from, to)
    end
  end

  @doc ~s"""
  Returns timeseries data (pairs of datetime and float value) for a given set
  of arguments.

  Get a given metric for an interval and time range. The metric's aggregation
  function can be changed by the last optional parameter.
  If no aggregation is provided, a default one (based on the metric) will be used.
  """
  @spec timeseries_data(metric, selector, datetime, datetime, interval, opts) ::
          Type.timeseries_data_result()
  def timeseries_data(metric, selector, from, to, interval, opts \\ [])

  def timeseries_data(metric, selector, from, to, interval, opts) do
    metric = maybe_replace_metric(metric, selector)

    case get_module(metric, selector: selector, opts: opts) do
      nil ->
        metric_not_available_error(metric, type: :timeseries)

      module when is_atom(module) ->
        with :ok <- check_metric_data_type(metric, :timeseries) do
          aggregation = Keyword.get(opts, :aggregation, nil)

          fun = fn ->
            module.timeseries_data(
              metric,
              selector,
              from,
              to,
              interval,
              opts
            )
            |> maybe_round_floats(:timeseries_data)
          end

          execute_if_aggregation_valid(fun, metric, aggregation)
        end
    end
  end

  @doc ~s"""
  Returns timeseries data (pairs of datetime and float value) for every slug
  separately.

  Get a given metric for an selector and time range. The metric's aggregation
  function can be changed by the last optional parameter.
  If no aggregation is provided, a default one (based on the metric) will be used.
  """
  @spec timeseries_data_per_slug(metric, selector, datetime, datetime, interval, opts) ::
          Type.timeseries_data_per_slug_result()
  def timeseries_data_per_slug(metric, selector, from, to, interval, opts \\ [])

  def timeseries_data_per_slug(metric, selector, from, to, interval, opts) do
    metric = maybe_replace_metric(metric, selector)

    case get_module(metric, selector: selector, opts: opts) do
      nil ->
        metric_not_available_error(metric, type: :timeseries)

      module when is_atom(module) ->
        with :ok <- check_metric_data_type(metric, :timeseries) do
          aggregation = Keyword.get(opts, :aggregation, nil)

          fun = fn ->
            module.timeseries_data_per_slug(
              metric,
              selector,
              from,
              to,
              interval,
              opts
            )
            |> maybe_round_floats(:timeseries_data_per_slug)
          end

          execute_if_aggregation_valid(fun, metric, aggregation)
          |> maybe_sort(:datetime, :asc)
          |> maybe_apply_function(&sort_data_field_by_slug_asc/1)
        end
    end
  end

  @doc ~s"""
  Get the aggregated value for a metric, an selector and time range.
  The metric's aggregation function can be changed by the last optional parameter.
  If no aggregation is provided, a default one (based on the metric) will be used.
  """
  @spec aggregated_timeseries_data(metric, selector, datetime, datetime, opts) ::
          Type.aggregated_timeseries_data_result()
  def aggregated_timeseries_data(metric, selector, from, to, opts \\ [])

  def aggregated_timeseries_data(metric, selector, from, to, opts) do
    metric = maybe_replace_metric(metric, selector)

    case get_module(metric, selector: selector, opts: opts) do
      nil ->
        metric_not_available_error(metric, type: :timeseries)

      module when is_atom(module) ->
        with :ok <- check_metric_data_type(metric, :timeseries) do
          aggregation = Keyword.get(opts, :aggregation, nil)

          fun = fn ->
            module.aggregated_timeseries_data(
              metric,
              selector,
              from,
              to,
              opts
            )
            |> maybe_round_floats(:aggregated_timeseries_data)
          end

          execute_if_aggregation_valid(fun, metric, aggregation)
        end
    end
  end

  @single_threshold_operators [
    :less_than,
    :less_than_or_equal_to,
    :greater_than,
    :greater_than_or_equal_to,
    :percent_up,
    :percent_down
  ]

  @channel_operators [
    :inside_channel,
    :outside_channel,
    :inside_channel_inclusive,
    :inside_channel_exclusive,
    :outside_channel_inclusive,
    :outside_channel_exclusive
  ]

  # The operator and threshold shapes the SQL comparison builders support
  defguardp is_valid_filter_comparison(operation, threshold)
            when (operation in @single_threshold_operators and is_number(threshold)) or
                   (operation in @channel_operators and is_list(threshold) and
                      length(threshold) == 2 and is_number(hd(threshold)) and
                      is_number(hd(tl(threshold))))

  @doc ~s"""
  Get a list of all slugs that satisfy a given filter

  The filtering is determined by the aggregated values of the value of `metric`,
  aggregated in the `from`-`to` interval, aggregated by `aggregation`. Of all
  slugs, only those whose value is satisfying the `operator` and `threshold` checks
  are taken.

  If no aggregation is provided, a default one (based on the metric) will be used.
  """
  @spec slugs_by_filter(metric, datetime, datetime, operation, threshold, opts) ::
          Type.slugs_by_filter_result()
  def slugs_by_filter(metric, from, to, operation, threshold, opts \\ [])

  @percent_filter_modules [
    Sanbase.Clickhouse.MetricAdapter,
    Sanbase.Price.MetricAdapter
  ]

  def slugs_by_filter(metric, from, to, operation, threshold, opts) do
    # In case of metrics like social_dominance_total that can be fetched
    # from 2 modules, make sure that the module that supports slug is preferred
    opts = Keyword.put(opts, :prefers, :slug)

    case get_module(metric, opts: opts) do
      nil ->
        metric_not_available_error(metric, type: :timeseries)

      _module when not is_valid_filter_comparison(operation, threshold) ->
        {:error,
         "The #{inspect(operation)} operator with threshold #{inspect(threshold)} " <>
           "is not supported for the metric #{metric}."}

      module when is_atom(module) ->
        if operation in [:percent_up, :percent_down] and
             module not in @percent_filter_modules do
          {:error,
           "The #{operation} operator is not supported for the metric #{metric}. " <>
             "Use greater_than or less_than instead."}
        else
          aggregation = Keyword.get(opts, :aggregation, nil)

          fun = fn ->
            module.slugs_by_filter(
              metric,
              from,
              to,
              operation,
              threshold,
              opts
            )
          end

          execute_if_aggregation_valid(fun, metric, aggregation)
        end
    end
  end

  @doc ~s"""
  Get a list of all slugs in a specific order.

  The order is determined by the aggregated values of the value of `metric`,
  aggregated in the `from`-`to` interval, aggregated by `aggregation`.
  The order is either in ascending or descending order, defined by the `direction`
  argument with two values - :asc and :desc
  If no aggregation is provided, a default one (based on the metric) will be used.
  """
  @spec slugs_order(metric, datetime, datetime, direction, opts) ::
          Type.slugs_order_result()
  def slugs_order(metric, from, to, direction, opts \\ [])

  def slugs_order(metric, from, to, direction, opts) do
    # In case of metrics like social_dominance_total that can be fetched
    # from 2 modules, make sure that the module that supports slug is preferred
    opts = Keyword.put(opts, :prefers, :slug)

    case get_module(metric, opts: opts) do
      nil ->
        metric_not_available_error(metric, type: :timeseries)

      module when is_atom(module) ->
        aggregation = Keyword.get(opts, :aggregation, nil)

        fun = fn ->
          module.slugs_order(
            metric,
            from,
            to,
            direction,
            opts
          )
        end

        execute_if_aggregation_valid(fun, metric, aggregation)
    end
  end

  @doc ~s"""
  Get a histogram for a given metric
  """
  @spec histogram_data(metric, selector, datetime, datetime, interval, non_neg_integer()) ::
          Type.histogram_data_result()
  def histogram_data(metric, selector, from, to, interval, limit \\ 100)

  def histogram_data(metric, selector, from, to, interval, limit) do
    metric = maybe_replace_metric(metric, selector)

    case get_module(metric, selector: selector) do
      nil ->
        metric_not_available_error(metric, type: :histogram)

      module when is_atom(module) ->
        with :ok <- check_metric_data_type(metric, :histogram) do
          module.histogram_data(
            metric,
            selector,
            from,
            to,
            interval,
            limit
          )
        end
    end
  end

  @doc ~s"""
  Get a table for a given metric.

  Take a look at the `TableMetric` modules.
  """
  @spec table_data(metric, selector, datetime, datetime, opts()) ::
          Type.table_data_result()
  def table_data(metric, selector, from, to, opts \\ [])

  def table_data(metric, selector, from, to, opts) do
    metric = maybe_replace_metric(metric, selector)

    case get_module(metric, selector: selector, opts: opts) do
      nil ->
        metric_not_available_error(metric, type: :table)

      module when is_atom(module) ->
        with :ok <- check_metric_data_type(metric, :table) do
          aggregation = Keyword.get(opts, :aggregation, nil)

          fun = fn ->
            module.table_data(
              metric,
              selector,
              from,
              to,
              opts
            )
          end

          execute_if_aggregation_valid(fun, metric, aggregation)
        end
    end
  end

  @doc ~s"""
  Get the human readable name representation of a given metric
  """
  @spec human_readable_name(metric) :: Type.human_readable_name_result()
  def human_readable_name(metric) do
    case get_module(metric) do
      nil ->
        metric_not_available_error(metric)

      module when is_atom(module) ->
        module.human_readable_name(metric)
    end
  end

  @doc ~s"""
  Get the list of tag names attached to a given metric.

  Tags are a controlled-vocabulary labeling mechanism used, among other things,
  to expose a curated subset of metrics on bundle subscription plans.
  """
  @spec tags(metric) :: {:ok, [String.t()]}
  def tags(metric) do
    {:ok, Sanbase.Metric.Tag.tags_for_metric(metric)}
  end

  @doc ~s"""
  Get the complexity weight of a metric. This is a multiplier applied to the
  computed complexity. Clickhouse is faster compared to Elasticsearch for fetching
  timeseries data, so it has a smaller weight
  """
  @spec complexity_weight(metric) :: Type.complexity_weight()
  def complexity_weight(metric) do
    case get_module(metric) do
      nil ->
        metric_not_available_error(metric, type: :timeseries)

      module when is_atom(module) ->
        module.complexity_weight(metric)
    end
  end

  @doc ~s"""
  Get metadata for a given metric. This includes:
  - The minimal interval for which the metric is available
    (every 5 minutes, once a day, etc.)
  - The default aggregation applied if none is provided
  - The available aggregations for the metric
  - The available slugs for the metric
  """
  @spec metadata(metric) :: Type.metadata_result()
  def metadata(metric) do
    case get_module(metric) do
      nil ->
        metric_not_available_error(metric, type: :timeseries)

      module when is_atom(module) ->
        case module.metadata(metric) do
          {:ok, metadata} -> {:ok, extend_metadata(metadata, metric)}
          error -> error
        end
    end
  end

  @doc ~s"""
  Get the list of available selectors for a metric.
  This is a separate function as it combines the available selectors from multiple
  modules that implement the metric.
  Most notably, social metrics from CH are precomptued only for slugs, while the
  SocialData.MetricAdapter implements it for text, founders, etc.
  """
  @spec available_selectors(metric) :: Type.available_selectors_result()
  def available_selectors(metric) do
    case get_module(metric, return_all_modules: true) do
      nil ->
        metric_not_available_error(metric)

      module_or_modules ->
        available_selectors =
          module_or_modules
          |> List.wrap()
          |> Enum.flat_map(fn module ->
            {:ok, metadata} = apply(module, :metadata, [metric])
            metadata.available_selectors
          end)
          |> Enum.uniq()

        {:ok, available_selectors}
    end
  end

  @doc ~s"""
  Get the first datetime for which a given metric is available for a given slug
  """
  @spec first_datetime(metric, selector, opts) :: Type.first_datetime_result()
  def first_datetime(metric, selector, opts) do
    metric = maybe_replace_metric(metric, selector)

    case get_module(metric, selector: selector, opts: opts) do
      nil ->
        metric_not_available_error(metric, type: :timeseries)

      module when is_atom(module) ->
        module.first_datetime(metric, selector, opts)
    end
  end

  @doc ~s"""
  Get the datetime for which the data point with latest dt for the given metric/slug
  pair is computed.
  """
  @spec last_datetime_computed_at(metric, selector, opts) ::
          Type.last_datetime_computed_at_result()
  def last_datetime_computed_at(metric, selector, opts) do
    metric = maybe_replace_metric(metric, selector)

    case get_module(metric, selector: selector, opts: opts) do
      nil ->
        metric_not_available_error(metric, type: :timeseries)

      module when is_atom(module) ->
        module.last_datetime_computed_at(metric, selector, opts)
    end
  end

  @doc ~s"""
  Get all available slugs for a given metric
  """
  @spec available_slugs(metric, opts) :: Type.available_slugs_result()
  def available_slugs(metric, opts \\ [])

  def available_slugs(metric, opts) do
    available_slugs_among(metric, opts, Sanbase.Project.List.projects_slugs())
  end

  @doc ~s"""
  Get the group slugs (`total_market`, `crypto_market`, etc.) that have data for
  a given metric. These are not projects, so `available_slugs/2` does not return them.
  """
  @spec available_group_slugs(metric, opts) :: Type.available_slugs_result()
  def available_group_slugs(metric, opts \\ []) do
    available_slugs_among(metric, opts, Sanbase.AvailableSlugs.group_slugs())
  end

  defp available_slugs_among(metric, opts, supported_slugs) do
    case get_module(metric, opts: opts) do
      nil ->
        metric_not_available_error(metric, type: :timeseries)

      module when is_atom(module) ->
        case module.available_slugs(metric, opts) do
          {:ok, slugs} ->
            slugs =
              MapSet.intersection(MapSet.new(slugs), MapSet.new(supported_slugs))
              |> Enum.to_list()

            {:ok, slugs}

          error ->
            error
        end
    end
  end

  @doc ~s"""
  Return the slugs of visible non-crypto assets that have data for `metric`.

  Dispatches to the metric's adapter: price metrics check the `available_metrics`
  table by metric name, ClickHouse metrics via the registry. Adapters that do not
  implement the optional callback (most of them) yield no slugs.
  """
  @spec available_non_crypto_asset_slugs(metric, opts) :: Type.available_slugs_result()
  def available_non_crypto_asset_slugs(metric, opts \\ []) do
    # Resolve the adapter first, so an unknown metric errors instead of returning [].
    case get_module(metric, opts: opts) do
      nil ->
        metric_not_available_error(metric, type: :timeseries)

      module when is_atom(module) ->
        # Only price / clickhouse adapters implement this; the rest yield none.
        if Map.get(
             Helper.implemented_optional_functions(),
             {module, :available_non_crypto_asset_slugs, 3},
             false
           ) do
          # TEMPORARY: the Postgres non-crypto slugs are the candidate set checked
          # against `available_metrics`. Needed until non-crypto assets land in
          # ClickHouse `asset_metadata` and the slugs can come from there directly.
          slugs = Sanbase.NonCryptoAsset.slugs()
          module.available_non_crypto_asset_slugs(metric, slugs, opts)
        else
          {:ok, []}
        end
    end
  end

  @spec available_label_fqns(metric) :: Type.available_label_fqns_result()
  def available_label_fqns(metric) do
    case get_module(metric) do
      nil ->
        metric_not_available_error(metric, type: :timeseries)

      module when is_atom(module) ->
        # Only one module implements this function
        # For all the rest return empty list
        if Map.fetch!(Helper.implemented_optional_functions(), {module, :available_label_fqns, 1}) do
          module.available_label_fqns(metric)
        else
          {:ok, []}
        end
    end
  end

  @spec available_label_fqns(metric, selector) :: Type.available_label_fqns_result()
  def available_label_fqns(metric, selector) do
    case get_module(metric, selector: selector) do
      nil ->
        metric_not_available_error(metric, type: :timeseries)

      module when is_atom(module) ->
        # Only one module implements this function
        # For all the rest return empty list
        if Map.fetch!(Helper.implemented_optional_functions(), {module, :available_label_fqns, 2}) do
          module.available_label_fqns(metric, selector)
        else
          {:ok, []}
        end
    end
  end

  @spec available_versions(metric) :: {:ok, list(String.t())} | {:error, String.t()}
  def available_versions(metric) do
    case get_module(metric) do
      nil ->
        metric_not_available_error(metric)

      module when is_atom(module) ->
        if Map.fetch!(Helper.implemented_optional_functions(), {module, :available_versions, 1}) do
          module.available_versions(metric)
        else
          {:ok, ["1.0"]}
        end
    end
  end

  @doc ~s"""
  The scope of the metric's versions. The scope decides the names of the versions
  (Sanbase.Metric.VersionAlias) and who can access them
  (Sanbase.Billing.Plan.MetricVersionAccess). Unknown metrics are in the "global" scope.
  """
  @spec version_scope(metric) :: String.t()
  def version_scope(metric) do
    case get_module(metric) do
      nil ->
        "global"

      module when is_atom(module) ->
        if Map.fetch!(Helper.implemented_optional_functions(), {module, :version_scope, 1}),
          do: module.version_scope(metric),
          else: "global"
    end
  end

  def available_versions() do
    known_versions =
      Helper.metric_modules()
      |> Enum.map(fn module ->
        if Map.fetch!(Helper.implemented_optional_functions(), {module, :available_versions, 0}) do
          case module.available_versions() do
            {:ok, versions_map} -> versions_map
            {:error, _} -> %{}
          end
        end
      end)
      |> Enum.reject(&is_nil/1)
      |> Enum.reduce(%{}, &Map.merge/2)

    versions_map =
      available_metrics()
      |> Map.new(fn metric ->
        {metric, Map.get(known_versions, metric, ["1.0"])}
      end)

    {:ok, versions_map}
  end

  @doc ~s"""
  Get all available aggregations
  """
  @spec available_aggregations :: list(Type.aggregation())
  def available_aggregations(), do: Helper.aggregations()

  @doc ~s"""
  Get all available metrics.

  Available options:
  - min_interval_less_or_equal - return all metrics with min interval that is
  less or equal than a given amount (expessed as a string - 5m, 1h, etc.)
  """
  @spec available_metrics(opts) :: list(metric)
  def available_metrics(opts \\ [])

  def available_metrics([]), do: Helper.metrics()

  def available_metrics(opts) do
    metrics =
      case Keyword.get(opts, :filter) do
        nil ->
          Helper.metrics()

        :min_interval_less_or_equal ->
          filter_interval = Keyword.fetch!(opts, :filter_interval)
          filter_metrics_by_min_interval(Helper.metrics(), filter_interval, &<=/2)

        :min_interval_greater_or_equal ->
          filter_interval = Keyword.fetch!(opts, :filter_interval)
          filter_metrics_by_min_interval(Helper.metrics(), filter_interval, &>=/2)
      end

    metrics
    |> Enum.reject(&(&1 in hidden_metrics()))
  end

  @doc ~s"""
  Get the available metrics for a given slug.
  The available metrics list is the combination of the available metrics lists
  of every metric module.
  """
  @spec available_metrics_for_selector(any, Keyword.t()) :: available_metrics_with_nocache_result

  def available_metrics_for_selector(selector, opts \\ [])

  def available_metrics_for_selector(%{address: address}, opts) when not is_nil(address) do
    user_metric_access_level = Keyword.get(opts, :user_metric_access_level, "released")
    hidden = hidden_metrics()

    metrics =
      Registry.selectors_map()
      |> Enum.filter(fn {_k, v} -> :address in v end)
      |> Enum.map(fn {k, _v} -> k end)
      |> Enum.reject(&(&1 in hidden))

    maybe_remove_experimental_metrics({:ok, metrics}, user_metric_access_level)
  end

  def available_metrics_for_selector(selector, _opts)
      when not is_map(selector) or
             (not (is_map_key(selector, :slug) and selector.slug != nil) and
                not (is_map_key(selector, :contract_address) and
                       selector.contract_address != nil)) do
    {:error,
     Sanbase.Metric.Utils.unsupported_selector_error(
       if(is_map(selector), do: selector, else: %{}),
       "The selector must have one of the following fields: slug, contractAddress, address"
     )}
  end

  def available_metrics_for_selector(selector, opts) do
    # The adapters match `%{contract_address: _}` before `%{slug: _}`, so a null
    # contract address next to a slug must not reach them.
    selector =
      Map.reject(selector, fn {k, v} ->
        k in [:slug, :contract_address, :address] and is_nil(v)
      end)

    user_metric_access_level = Keyword.get(opts, :user_metric_access_level, "released")
    lookback_days = Keyword.get(opts, :lookback_days)
    source = Keyword.get(opts, :source)
    # `ordered: true` so each result zips back to its module even on `{:exit, :timeout}`
    # (exit reasons carry no module reference). Without `on_timeout: :kill_task` a task
    # timeout crashes the caller; with it the slow task dies and the batch completes.
    parallel_opts = [
      ordered: true,
      max_concurrency: 10,
      timeout: @available_metrics_module_timeout,
      on_timeout: :kill_task
    ]

    parallel_fun = fn module ->
      cache_key =
        {__MODULE__, :available_metrics_for_selector_in_module, module, selector,
         user_metric_access_level, lookback_days, source}
        |> Sanbase.Cache.hash()

      ttl =
        @available_metrics_module_cache_ttl +
          :erlang.phash2({module, selector}, @available_metrics_module_cache_jitter)

      breaker_id = {module, selector, user_metric_access_level, lookback_days, source}

      # CircuitBreaker.call runs INSIDE the compute function on purpose: the get_or_store
      # lock serializes computations of the same key, so once one caller trips the breaker
      # the next re-checks it after acquiring the lock and cannot probe the failing
      # upstream again. A cached value bypasses both.
      Sanbase.Cache.get_or_store({cache_key, ttl}, fn ->
        CircuitBreaker.call(breaker_id, fn ->
          module.available_metrics(selector, opts)
          |> maybe_remove_experimental_metrics(user_metric_access_level)
        end)
      end)
    end

    modules = Helper.metric_modules()
    results = Sanbase.Parallel.map(modules, parallel_fun, parallel_opts)
    tagged_results = Enum.zip(modules, results)

    # Failures that could not report themselves inside parallel_fun (a task killed on
    # timeout surfaces only as `{:exit, :timeout}`) are scored here instead.
    _ =
      CircuitBreaker.record_uncaught_failures(
        tagged_results,
        selector,
        user_metric_access_level,
        lookback_days,
        source
      )

    combine_metrics_in_modules(
      tagged_results,
      selector,
      user_metric_access_level,
      lookback_days,
      source
    )
  end

  @doc ~s"""
  Keep only the timeseries metrics from a full available-metrics list.

  The three `only_*` helpers derive a data-type subset from the combined
  available-metrics list so callers can compute all subsets from a single
  (cached) list instead of recomputing the fan-out per data type.
  """
  @spec only_timeseries_metrics(list(metric)) :: list(metric)
  def only_timeseries_metrics(metrics),
    do: metrics -- (Helper.histogram_metrics() ++ Helper.table_metrics())

  @doc ~s"""
  Keep only the histogram metrics from a full available-metrics list.
  """
  @spec only_histogram_metrics(list(metric)) :: list(metric)
  def only_histogram_metrics(metrics),
    do: metrics -- (Helper.timeseries_metrics() ++ Helper.table_metrics())

  @doc ~s"""
  Keep only the table metrics from a full available-metrics list.
  """
  @spec only_table_metrics(list(metric)) :: list(metric)
  def only_table_metrics(metrics),
    do: metrics -- (Helper.timeseries_metrics() ++ Helper.histogram_metrics())

  @doc ~s"""
  Get all available timeseries metrics
  """
  @spec available_timeseries_metrics() :: list(metric)
  def available_timeseries_metrics(), do: Helper.timeseries_metrics()

  @doc ~s"""
  Get all available histogram metrics
  """
  @spec available_histogram_metrics() :: list(metric)
  def available_histogram_metrics(), do: Helper.histogram_metrics()

  @doc ~s"""
  Get all available table metrics
  """
  @spec available_table_metrics() :: list(metric)
  def available_table_metrics(), do: Helper.table_metrics()

  @doc ~s"""
  Get all slugs for which at least one of the metrics is available
  """
  @spec available_slugs() :: Type.available_slugs_result()
  def available_slugs() do
    # Providing a 2 element tuple `{any, integer}` will use that second element
    # as TTL for the cache key
    cache_key = {__MODULE__, :available_slugs_all_metrics} |> Sanbase.Cache.hash()

    Sanbase.Cache.get_or_store({cache_key, 1800}, &get_available_slugs/0)
  end

  @doc ~s"""
  Get all incomplete metrics
  """
  @spec incomplete_metrics() :: list(metric)
  def incomplete_metrics(), do: Helper.incomplete_metrics()

  @doc ~s"""
  Get all free metrics
  """
  @spec free_metrics() :: list(metric)
  def free_metrics(), do: Helper.free_metrics()

  @doc ~s"""
  Get all restricted metrics
  """
  @spec restricted_metrics() :: list(metric)
  def restricted_metrics(), do: Helper.restricted_metrics()

  @doc ~s"""
  Get a map where the key is a metric and the value is the access level
  """
  @spec access_map() :: map()
  def access_map(), do: Helper.access_map()

  @doc ~s"""
  Checks if historical data is allowed for a given `metric`
  """
  @spec historical_data_freely_available?(metric) :: boolean
  def historical_data_freely_available?(metric) do
    get_in(Helper.access_map(), [metric, "historical"]) == :free
  end

  @doc ~s"""
  Checks if realtime data is allowed for a given `metric`
  """
  @spec realtime_data_freely_available?(metric) :: boolean
  def realtime_data_freely_available?(metric) do
    get_in(Helper.access_map(), [metric, "realtime"]) == :free
  end

  @doc ~s"""
  Get a map where the key is a metric and the value is the min plan it is
  accessible in.
  """
  @spec min_plan_map() :: map()
  def min_plan_map(), do: Helper.min_plan_map()

  # Private functions

  # The metric -> module dispatch ignores data type, so without this check a histogram
  # metric requested as timeseries fails deep in the SQL generation.
  defp check_metric_data_type(metric, expected_type) do
    case Map.get(Helper.metric_to_data_types_map(), metric) do
      nil ->
        # The metric is not part of any data type list. Do not error here,
        # but let the called module handle it.
        :ok

      data_types ->
        if expected_type in data_types do
          :ok
        else
          actual_type = List.first(data_types)

          {:error,
           "The metric '#{metric}' is a #{actual_type} metric, not a #{expected_type} metric. " <>
             "Use the #{data_type_fetch_field(actual_type)} field to fetch it."}
        end
    end
  end

  defp data_type_fetch_field(:timeseries), do: "timeseriesData"
  defp data_type_fetch_field(:histogram), do: "histogramData"
  defp data_type_fetch_field(:table), do: "tableData"

  defp metric_not_available_error(metric, opts \\ [])

  defp metric_not_available_error(metric, opts) do
    type = Keyword.get(opts, :type, :all)
    %{close: close, error_msg: error_msg} = metric_not_available_error_details(metric, type)

    case close do
      nil -> {:error, error_msg}
      {"", close} -> {:error, error_msg <> " Did you mean the metric '#{close}'?"}
      {type, close} -> {:error, error_msg <> " Did you mean the #{type} metric '#{close}'?"}
    end
  end

  defp metric_not_available_error_details(metric, type) do
    %{
      close: maybe_get_close_metric(metric, type),
      error_msg: "The metric '#{metric}' is not supported, is deprecated or is mistyped."
    }
  end

  # The closest metric name in the mapset, if its jaro distance is above 0.8. An empty
  # mapset yields no suggestion (Enum.max_by/2 raises on an empty enum).
  defp find_closest(mapset, metric) do
    if Enum.empty?(mapset) do
      nil
    else
      closest = Enum.max_by(mapset, &String.jaro_distance(metric, &1))

      if String.jaro_distance(metric, closest) > 0.8 do
        closest
      end
    end
  end

  # Returns {closest_metric_type, closest_metric}, preferring metrics of the same type
  # with a jaro distance > 0.8; the highest one wins.
  defp maybe_get_close_metric(metric, type) do
    timeseries = find_closest(Helper.timeseries_metrics_mapset(), metric)
    histogram = find_closest(Helper.histogram_metrics_mapset(), metric)
    table = find_closest(Helper.table_metrics_mapset(), metric)

    choose_closest_metric_by_type(type, timeseries, histogram, table)
  end

  defp choose_closest_metric_by_type(_type, nil, nil, nil), do: nil

  defp choose_closest_metric_by_type(:all, timeseries, histogram, table),
    do: {"", timeseries || histogram || table}

  defp choose_closest_metric_by_type(:timeseries, timeseries, histogram, table) do
    # The queried metric is of type :timeseries. Return with highest priority the closest
    # timeseries metric, if any
    (timeseries && {:timeseries, timeseries}) ||
      (histogram && {:histogram, histogram}) ||
      (table && {:table, table})
  end

  defp choose_closest_metric_by_type(:histogram, timeseries, histogram, table) do
    # The queried metric is of type :histogram. Return with highest priority the closest
    # histogram metric, if any
    (histogram && {:histogram, histogram}) ||
      (timeseries && {:timeseries, timeseries}) ||
      (table && {:table, table})
  end

  defp choose_closest_metric_by_type(:table, timeseries, histogram, table) do
    # The queried metric is of type :table. Return with highest priority the closest
    # table metric, if any
    (table && {:table, table}) ||
      (timeseries && {:timeseries, timeseries}) ||
      (histogram && {:histogram, histogram})
  end

  defp execute_if_aggregation_valid(fun, metric, aggregation) do
    aggregation_valid? = aggregation in Map.get(Helper.aggregations_per_metric(), metric)

    case aggregation_valid? do
      true ->
        fun.()

      false ->
        {:error, "The aggregation #{aggregation} is not supported for the metric #{metric}"}
    end
  end

  def get_module(metric, opts \\ []) do
    selector = Keyword.get(opts, :selector, %{})

    cond do
      metric in Sanbase.SocialData.MetricAdapter.available_metrics() and
          (match?(%{text: _}, selector) or match?(%{contract_address: _}, selector) or
             match?(%{founders: _}, selector) or
             match?(%{only_project_channels: <<_::binary>>}, selector)) ->
        Sanbase.SocialData.MetricAdapter

      metric in Sanbase.Clickhouse.Github.MetricAdapter.available_metrics() and
          (match?(%{organization: _}, selector) or match?(%{organizations: _}, selector)) ->
        Sanbase.Clickhouse.Github.MetricAdapter

      metric in Sanbase.PricePair.MetricAdapter.available_metrics() ->
        metric_opts = Keyword.get(opts, :opts, [])
        source = Keyword.get(metric_opts, :source) || Map.get(selector, :source)

        cond do
          # Hyperliquid quotes a book, not a computed price: `hyperliquid_bbo_prices`,
          # price_usd only.
          source == "hyperliquid" and metric == "price_usd" ->
            Sanbase.Hyperliquid.Bbo.MetricAdapter

          source == "cryptocompare" ->
            Sanbase.PricePair.MetricAdapter

          metric == "price_eth" and source != "cryptocompare" ->
            Sanbase.Clickhouse.MetricAdapter

          true ->
            metric_to_single_module(metric, opts)
        end

      true ->
        case Keyword.get(opts, :return_all_modules, false) do
          false -> metric_to_single_module(metric, opts)
          true -> Map.get(Helper.metric_to_modules_map(), metric)
        end
    end
  end

  defp metric_to_single_module(metric, opts) do
    case Map.get(Helper.metric_to_modules_map(), metric) do
      nil ->
        nil

      [module] ->
        module

      [module1 | _] = modules ->
        prefers = Keyword.get(opts, :prefers)

        cond do
          prefers == :slug and Sanbase.Clickhouse.MetricAdapter in modules ->
            Sanbase.Clickhouse.MetricAdapter

          prefers == :slug and Sanbase.Price.MetricAdapter in modules ->
            Sanbase.Price.MetricAdapter

          prefers == :slug and Sanbase.PricePair.MetricAdapter in modules ->
            Sanbase.PricePair.MetricAdapter

          true ->
            # The first module here is the one listed last in the Helper module's
            # @modules attribute - on a duplicated metric, the later-listed one wins.
            module1
        end
    end
  end

  defp filter_metrics_by_min_interval(metrics, interval, compare_fun) do
    interval_to_sec = Sanbase.Utils.DateTime.str_to_sec(interval)

    metrics
    |> Enum.filter(fn metric ->
      {:ok, %{min_interval: min_interval}} = metadata(metric)

      min_interval_sec = Sanbase.Utils.DateTime.str_to_sec(min_interval)

      compare_fun.(min_interval_sec, interval_to_sec)
    end)
  end

  defp get_available_slugs() do
    {slugs, errors} =
      Enum.reduce(Helper.metric_modules(), {[], []}, fn module, {slugs_acc, errors} ->
        case module.available_slugs() do
          {:ok, slugs} -> {slugs ++ slugs_acc, errors}
          {:error, error} -> {slugs_acc, [error | errors]}
        end
      end)

    case errors do
      [] -> {:ok, slugs |> Enum.uniq()}
      _ -> {:error, "Cannot fetch all available slugs. Errors: #{inspect(errors)}"}
    end
  end

  defp combine_metrics_in_modules(tagged_results, selector, access_level, lookback_days, source) do
    # A module that did not return `{:ok, _}` (error, open circuit, killed task)
    # contributes its last-known-good list instead of nothing, so a transient failure
    # never drops a module's metrics. The batch is tagged `:nocache` whenever any module
    # was not fresh, so the RehydratingCache keeps retrying until they recover.
    hidden = hidden_metrics()

    available_metrics =
      tagged_results
      |> Enum.flat_map(fn
        {_module, {:ok, metrics}} ->
          metrics

        {module, _failure} ->
          CircuitBreaker.last_good({module, selector, access_level, lookback_days, source})
      end)
      |> maybe_replace_metrics(selector)
      |> Enum.uniq()
      |> Enum.reject(&(&1 in hidden))
      |> Enum.sort()

    failed_modules =
      Enum.reject(tagged_results, fn {_module, result} -> match?({:ok, _}, result) end)

    case failed_modules do
      [] ->
        {:ok, available_metrics}

      _ ->
        log_failed_modules(failed_modules, selector)
        {:nocache, {:ok, available_metrics}}
    end
  end

  defp log_failed_modules(failed_modules, selector) do
    failures =
      failed_modules
      |> Enum.map_join("; ", fn
        {module, {:error, {:circuit_open, reason}}} ->
          "#{inspect(module)} -> known-failing, circuit open (#{inspect(reason)})"

        {module, result} ->
          "#{inspect(module)} -> #{inspect(result)}"
      end)

    # A retry where every failure is an open circuit carries nothing new - the real
    # failure was logged when the breaker tripped - and :nocache results are retried every
    # run tick, so it would repeat several times a minute per key during an outage.
    only_open? =
      Enum.all?(failed_modules, fn {_module, result} ->
        match?({:error, {:circuit_open, _}}, result)
      end)

    level = if only_open?, do: :debug, else: :warning

    Logger.log(
      level,
      "available_metrics_for_selector: #{length(failed_modules)} module(s) failed " <>
        "for selector=#{inspect(selector)} failures=[#{failures}]"
    )
  end

  defp sort_data_field_by_slug_asc(list) do
    Enum.map(list, fn %{data: data} = elem ->
      data_sorted_by_slug = Enum.sort_by(data, & &1.slug, :asc)
      %{elem | data: data_sorted_by_slug}
    end)
  end

  defp extend_metadata(metadata, metric) do
    hard_deprecate_after = Map.get(Helper.deprecated_metrics_map(), metric)
    is_soft_deprecated = Map.get(Helper.soft_deprecated_metrics_map(), metric)
    is_deprecated = is_struct(hard_deprecate_after, DateTime) or is_soft_deprecated

    metadata
    |> Map.put(:is_deprecated, is_deprecated)
    |> Map.put(:hard_deprecate_after, hard_deprecate_after)
  end

  defp maybe_round_floats({:error, error}, _), do: {:error, error}

  defp maybe_round_floats({:ok, result}, :timeseries_data) do
    result = Enum.map(result, fn m -> round_map_value(m) end)
    {:ok, result}
  end

  defp maybe_round_floats({:ok, result}, :aggregated_timeseries_data) do
    result = Map.new(result, fn {k, v} -> {k, round_value(v)} end)
    {:ok, result}
  end

  defp maybe_round_floats({:ok, result}, :timeseries_data_per_slug) do
    result =
      Enum.map(result, fn %{data: data} = map ->
        # Each element is %{datetime: dt, [%{slug: slug, value: value}]}
        data = Enum.map(data, fn m -> round_map_value(m) end)

        %{map | data: data}
      end)

    {:ok, result}
  end

  defp round_map_value(map) do
    if Map.has_key?(map, :value_ohlc) do
      Map.update!(map, :value_ohlc, &round_ohlc_values(&1))
    else
      Map.update!(map, :value, &round_value/1)
    end
  end

  defp round_ohlc_values(ohlc) do
    Enum.reduce(ohlc, %{}, fn {key, value}, acc ->
      Map.put(acc, key, round_value(value))
    end)
  end

  defp round_value(num) when is_float(num), do: Float.round(num, 12)
  defp round_value(num), do: num

  defp maybe_remove_experimental_metrics({:ok, metrics}, "alpha"), do: {:ok, metrics}

  defp maybe_remove_experimental_metrics({:ok, metrics}, "beta"),
    do: {:ok, reject_metrics(metrics, alpha_metrics())}

  # "released" and any unknown level: only released metrics
  defp maybe_remove_experimental_metrics({:ok, metrics}, _released_or_unknown),
    do: {:ok, reject_metrics(metrics, experimental_metrics())}

  defp maybe_remove_experimental_metrics(result, _), do: result

  defp reject_metrics(metrics, mapset), do: Enum.reject(metrics, &(&1 in mapset))
end

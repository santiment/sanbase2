defmodule SanbaseWeb.Graphql.Resolvers.MetricResolver do
  import SanbaseWeb.Graphql.Helpers.Utils
  import SanbaseWeb.Graphql.Helpers.CalibrateInterval

  import Sanbase.Utils.ErrorHandling,
    only: [handle_graphql_error: 3, maybe_handle_graphql_error: 2]

  import Sanbase.Project.Selector,
    only: [args_to_selector: 2, args_to_raw_selector: 1]

  import SanbaseWeb.Graphql.Helpers.Utils

  alias Sanbase.Metric
  alias Sanbase.Billing.Plan.Bundle.Package
  alias Sanbase.Billing.Plan.Bundle.PackageSnapshot
  alias Sanbase.Billing.Plan.Restrictions
  alias Sanbase.Billing.Plan.AccessChecker
  alias Sanbase.Billing.Plan.MetricVersionAccess
  alias SanbaseWeb.Graphql.Resolvers.MetricTransform

  @datapoints 300

  @wordsize 8
  @max_heap_size_in_mbs 500
  @max_heap_size_in_words div(@max_heap_size_in_mbs * 1024 * 1024, @wordsize)

  # The `*Json` fields return a raw `:json` scalar (the whole map), the typed ones let
  # field selection filter keys. One resolver backs both, hence the check on the field.
  @json_field_identifiers [:timeseries_data_json, :timeseries_data_per_slug_json]

  def get_metric(_root, %{metric: metric} = args, resolution) do
    # TODO: Check that the version is also deprecated
    # `||`, not a Map.get default, so an explicit `version: null` also falls back.
    version = Map.get(args, :version) || Sanbase.Metric.default_version()

    with false <- Metric.hard_deprecated?(metric),
         true <- Metric.has_metric?(metric),
         true <- user_can_access_version?(metric, version, resolution) do
      maybe_enable_clickhouse_sql_storage(args)

      {:ok, %{metric: metric, version: version}}
    end
  end

  # Mark the process dictionary so ClickhouseRepo stores the executed queries there.
  defp maybe_enable_clickhouse_sql_storage(args) do
    if Map.get(args, :store_executed_clickhouse_sql, false),
      do: Process.put(:__store_executed_clickhouse_sql__, true)
  end

  # Empty unless the flag was set and queries really ran - they may have been cached.
  def get_executed_clickhouse_sql(_root, _args, _resolution) do
    {:ok, Process.get(:__executed_clickhouse_sql_list__, []) |> Enum.reverse()}
  end

  def get_available_metrics(root, args, resolution) do
    with :ok <- validate_name_regex_filter(args) do
      do_get_available_metrics(root, args, resolution)
    end
  end

  defp do_get_available_metrics(_root, %{plan: plan, product: product} = args, resolution)
       when not is_nil(plan) do
    product_code = product |> Atom.to_string() |> String.upcase()
    plan_name = plan |> to_string() |> String.upcase()
    packages = Map.get(args, :metric_packages)

    cond do
      plan_name == "BUNDLE" ->
        available_metrics_for_bundle_packages(packages, args, resolution)

      not is_nil(packages) ->
        {:error, "metricPackages is only valid with plan: BUNDLE"}

      true ->
        user_metric_access_level = resolution_to_metric_access_level(resolution)

        metrics =
          AccessChecker.get_available_metrics_for_plan(plan_name, product_code)
          |> finalize_available_metrics(args, user_metric_access_level)

        {:ok, metrics}
    end
  end

  defp do_get_available_metrics(_root, args, resolution) do
    if Map.get(args, :metric_packages) do
      {:error, "metricPackages is only valid with plan: BUNDLE"}
    else
      user_metric_access_level = resolution_to_metric_access_level(resolution)

      metrics =
        Metric.available_metrics()
        |> finalize_available_metrics(args, user_metric_access_level)

      {:ok, metrics}
    end
  end

  def get_available_metrics_for_selector(_root, args, _resolution)
      when not is_map_key(args, :selector) or args.selector == nil do
    {:error, "Missing required `selector` argument"}
  end

  def get_available_metrics_for_selector(_root, args, resolution) do
    user_metric_access_level = resolution_to_metric_access_level(resolution)
    lookback_days = resolution_to_available_metrics_lookback_days(resolution)

    with :ok <- validate_name_regex_filter(args) do
      case Metric.available_metrics_for_selector(args.selector,
             user_metric_access_level: user_metric_access_level,
             lookback_days: lookback_days
           ) do
        {:ok, metrics} ->
          metrics = maybe_apply_regex_filter(metrics, args[:name_regex_filter])
          metrics = Enum.sort(metrics, :asc)

          {:ok, metrics}

        {:nocache, {:ok, metrics}} ->
          metrics = maybe_apply_regex_filter(metrics, args[:name_regex_filter])
          metrics = metrics |> Enum.uniq() |> Enum.sort(:asc)

          {:nocache, {:ok, metrics}}

        {:error, _} = error ->
          error
      end
    end
  end

  def get_available_versions(_root, args, %{source: %{metric: metric}} = resolution) do
    user_metric_access_level = resolution_to_metric_access_level(resolution)

    with {:ok, versions} <- cached_available_versions(metric) do
      versions_maps =
        versions
        |> maybe_remove_experimental_versions(user_metric_access_level)
        |> then(&MetricVersionAccess.usable_versions(metric, &1, resolution.context))
        |> Sanbase.Metric.VersionAlias.to_maps(Metric.version_scope(metric),
          include_team_only?: MetricVersionAccess.sees_team_only?(resolution.context)
        )

      {:ok, versions_maps}
    end
    |> maybe_handle_graphql_error(fn error ->
      handle_graphql_error(
        "Available Versions",
        %{metric: metric, selector: args_to_raw_selector(args)},
        error
      )
    end)
  end

  def get_available_slugs(_root, _args, %{source: %{metric: metric, version: version}}),
    do: Metric.available_slugs(metric, version: version)

  def get_available_group_slugs(_root, _args, %{source: %{metric: metric, version: version}}),
    do: Metric.available_group_slugs(metric, version: version)

  def get_available_projects(
        _root,
        _args,
        %{source: %{metric: metric, version: version}} = resolution
      ) do
    lookback_days = resolution_to_available_metrics_lookback_days(resolution)

    with {:ok, slugs} <-
           Metric.available_slugs(metric, version: version, lookback_days: lookback_days) do
      slugs = Enum.sort(slugs, :asc)
      {:ok, Sanbase.Project.List.by_slugs(slugs)}
    end
  end

  def get_available_non_crypto_assets(
        _root,
        _args,
        %{source: %{metric: metric, version: version}} = resolution
      ) do
    # The non-crypto assets that have data for this metric, per the adapter's
    # `available_metrics` table.
    lookback_days = resolution_to_available_metrics_lookback_days(resolution)

    with {:ok, slugs} <-
           Metric.available_non_crypto_asset_slugs(metric,
             version: version,
             lookback_days: lookback_days
           ) do
      {:ok, Sanbase.NonCryptoAsset.by_slugs(slugs)}
    end
  end

  def get_available_label_fqns(_root, args, %{source: %{metric: metric}}) do
    case args[:slug] do
      nil -> Metric.available_label_fqns(metric)
      slug when is_binary(slug) -> Metric.available_label_fqns(metric, %{slug: slug})
    end
  end

  def get_available_founders(_root, args, %{source: %{metric: metric}}) do
    with {:ok, selectors} <- Metric.available_selectors(metric) do
      case :founders in selectors do
        true ->
          slug = Map.get(args, :slug, nil)

          with {:ok, data} <- Sanbase.Clickhouse.Founders.get_founders(slug) do
            slugs = Enum.map(data, & &1.slug)
            projects = Sanbase.Project.List.by_slugs(slugs)
            slug_to_project_map = Map.new(projects, &{&1.slug, &1})

            result =
              Enum.map(data, fn map ->
                Map.put(map, :project, slug_to_project_map[map.slug])
              end)

            {:ok, result}
          end

        false ->
          {:ok, []}
      end
    end
  end

  def get_human_readable_name(_root, _args, %{source: %{metric: metric}}),
    do: Metric.human_readable_name(metric)

  def get_tags(_root, _args, %{source: %{metric: metric}}),
    do: Metric.tags(metric)

  def get_metadata(%{}, _args, %{source: %{metric: metric, version: version}} = resolution) do
    %{
      context: %{
        requested_product: requested_product,
        subscription_product: subcription_product,
        auth: %{plan: plan_name} = auth
      }
    } = resolution

    case Metric.metadata(metric) do
      {:ok, metadata} ->
        access_restrictions =
          Restrictions.get(
            {:metric, metric},
            requested_product,
            subcription_product,
            plan_name,
            Sanbase.Billing.Subscription.bundle_entitlement(auth[:subscription]),
            Sanbase.Billing.Subscription.grant(auth[:subscription])
          )

        {:ok,
         metadata
         |> Map.merge(access_restrictions)
         # TODO: Make the Metric.metadata accept version and return it?
         |> Map.merge(%{version: version})}

      {:error, error} ->
        {:error, handle_graphql_error("metadata", %{metric: metric}, error)}
    end
  end

  def get_available_selectors(_root, _args, %{source: %{metric: metric}}) do
    case Metric.available_selectors(metric) do
      {:ok, selectors} ->
        {:ok, selectors}

      {:error, error} ->
        {:error, handle_graphql_error("available_selectors", %{metric: metric}, error)}
    end
  end

  def timeseries_data_complexity(_root, args, %{source: %{metric: metric}} = resolution) do
    # Explicitly set `child_complexity` to 2 as this would be the
    # value if both `datetime` and `value` fields are queried.
    child_complexity = 2

    complexity =
      args
      |> SanbaseWeb.Graphql.Complexity.from_to_interval(
        child_complexity,
        resolution.context,
        metric
      )
      |> Sanbase.Math.to_integer()

    {:ok, complexity}
  end

  def available_since(_root, args, %{source: %{metric: metric, version: version}} = resolution) do
    with {:ok, selector} <- args_to_selector(args, selector_opts(resolution)),
         true <- all_required_selectors_present?(metric, selector),
         {:ok, opts} <- selector_args_to_opts(args),
         opts = Keyword.put(opts, :version, version),
         {:ok, first_datetime} <- Metric.first_datetime(metric, selector, opts) do
      {:ok, first_datetime}
    end
    |> maybe_handle_graphql_error(fn error ->
      handle_graphql_error(
        "Available Since",
        %{metric: metric, selector: args_to_raw_selector(args)},
        error
      )
    end)
  end

  def last_datetime_computed_at(
        _root,
        args,
        %{source: %{metric: metric, version: version}} = resolution
      ) do
    with {:ok, selector} <- args_to_selector(args, selector_opts(resolution)),
         true <- all_required_selectors_present?(metric, selector),
         {:ok, opts} <- selector_args_to_opts(args),
         opts = Keyword.put(opts, :version, version),
         true <- valid_metric_selector_pair?(metric, selector) do
      Metric.last_datetime_computed_at(metric, selector, opts)
    end
    |> maybe_handle_graphql_error(fn error ->
      handle_graphql_error(
        "Last Datetime Computed At",
        %{metric: metric, selector: args_to_raw_selector(args)},
        error
      )
    end)
  end

  def broken_data(_root, %{from: from, to: to} = args, %{source: %{metric: metric}} = resolution) do
    with {:ok, selector} <- args_to_selector(args, selector_opts(resolution)),
         true <- all_required_selectors_present?(metric, selector),
         true <- valid_metric_selector_pair?(metric, selector),
         true <- valid_owners_labels_selection?(args),
         {:ok, result} <- Metric.broken_data(metric, selector, from, to) do
      {:ok, result}
    end
    |> maybe_handle_graphql_error(fn error ->
      handle_graphql_error(metric, args_to_raw_selector(args), error)
    end)
  end

  def timeseries_data(_root, args, %{source: %{metric: metric, version: version}} = resolution) do
    requested_fields = requested_fields(resolution)
    json_variant? = json_variant?(resolution)

    fetch_timeseries_data(
      metric,
      version,
      args,
      requested_fields,
      :timeseries_data,
      json_variant?,
      resolution_to_user_id_or_nil(resolution)
    )
  rescue
    e in [Sanbase.Metric.CatchableError] -> {:error, Exception.message(e)}
    e -> reraise(e, __STACKTRACE__)
  end

  def timeseries_data_per_slug(
        _root,
        args,
        %{source: %{metric: metric, version: version}} = resolution
      ) do
    requested_fields = requested_fields(resolution)
    json_variant? = json_variant?(resolution)

    # Heap-capped: on overrun the BEAM kills the worker with an untrappable :killed exit,
    # turned into a friendly error instead of a Sentry alert.
    run_per_slug_in_bounded_process(
      metric,
      version,
      args,
      requested_fields,
      json_variant?,
      resolution_to_user_id_or_nil(resolution)
    )
  rescue
    # The bounded worker already turns a CatchableError into an {:error, message} tuple,
    # so this clause is only a defensive fallback.
    e in [Sanbase.Metric.CatchableError] -> {:error, Exception.message(e)}
    e -> reraise(e, __STACKTRACE__)
  end

  def aggregated_timeseries_data(
        _root,
        %{from: from, to: to} = args,
        %{source: %{metric: metric, version: version}} = resolution
      ) do
    include_incomplete_data = Map.get(args, :include_incomplete_data, false)
    only_finalized_data = Map.get(args, :only_finalized_data, false)

    with {:ok, selector} <- args_to_selector(args, selector_opts(resolution)),
         true <- all_required_selectors_present?(metric, selector),
         true <- valid_metric_selector_pair?(metric, selector),
         true <- valid_owners_labels_selection?(args),
         {:ok, opts} <- selector_args_to_opts(args),
         opts = Keyword.put(opts, :only_finalized_data, only_finalized_data),
         opts = Keyword.put(opts, :version, version),
         {:ok, from, to} <-
           calibrate_incomplete_data_params(include_incomplete_data, Metric, metric, from, to),
         {:ok, result} <- Metric.aggregated_timeseries_data(metric, selector, from, to, opts) do
      {:ok, Map.values(result) |> List.first()}
    end
    |> maybe_handle_graphql_error(fn error ->
      handle_graphql_error(metric, args_to_raw_selector(args), error)
    end)
  rescue
    e in [Sanbase.Metric.CatchableError] -> {:error, Exception.message(e)}
    e -> reraise(e, __STACKTRACE__)
  end

  def histogram_data(
        _root,
        args,
        %{source: %{metric: metric}} = resolution
      ) do
    %{to: to, interval: interval, limit: limit} = args

    # from datetime arg is not required for `all_spent_coins_cost` metric which calculates
    # the histogram for all time.
    from = Map.get(args, :from, nil)
    interval = transform_interval(metric, interval)

    with true <- valid_histogram_args?(metric, args),
         {:ok, selector} <- args_to_selector(args, selector_opts(resolution)),
         true <- all_required_selectors_present?(metric, selector),
         true <- valid_metric_selector_pair?(metric, selector),
         true <- valid_owners_labels_selection?(args),
         {:ok, data} <-
           Metric.histogram_data(metric, selector, from, to, interval, limit),
         {:ok, data} <- maybe_enrich_with_labels(metric, data) do
      {:ok, %{metric: metric, values: %{data: data}}}
    end
    |> maybe_handle_graphql_error(fn error ->
      handle_graphql_error(metric, args_to_raw_selector(args), error)
    end)
  end

  def table_data(
        _root,
        %{from: from, to: to} = args,
        %{source: %{metric: metric}} = resolution
      ) do
    with {:ok, selector} <- args_to_selector(args, selector_opts(resolution)),
         true <- all_required_selectors_present?(metric, selector),
         true <- valid_metric_selector_pair?(metric, selector),
         true <- valid_owners_labels_selection?(args),
         {:ok, data} <- Metric.table_data(metric, selector, from, to) do
      {:ok, data}
    end
    |> maybe_handle_graphql_error(fn error ->
      handle_graphql_error(metric, args_to_raw_selector(args), error)
    end)
  end

  # Private functions

  # A list of lists like [["slug"], ["label_fqn", "label_fqns"]] - at least one element of
  # every list must be present. Longer lists are mostly singular/plural pairs.
  defp all_required_selectors_present?(metric, selector) do
    selector_names = Map.keys(selector)

    with {:ok, required_selectors} <- Metric.required_selectors(metric),
         true <-
           do_check_required_selectors(
             metric,
             selector_names,
             required_selectors
           ) do
      true
    end
  end

  defp do_check_required_selectors(metric, selector_names, required_selectors) do
    required_selectors
    |> Enum.reduce_while(true, fn list, acc ->
      case Enum.any?(list, &(&1 in selector_names)) do
        true ->
          {:cont, acc}

        false ->
          selectors_str =
            list
            |> Enum.map(&Atom.to_string/1)
            |> Enum.map(&Sanbase.Utils.Inflect.camelize(&1, :lower))
            |> Enum.join(", ")

          {:halt,
           {:error,
            "The metric '#{metric}' must have at least one of the following fields in the selector: #{selectors_str}"}}
      end
    end)
  end

  # An unlinked, monitored worker with a capped heap. On overrun the BEAM kills it
  # (`kill: true`, `error_logger: false`); being unlinked, that :killed exit leaves the
  # request process alone - we see the :DOWN and return a friendly error. Other outcomes
  # are caught in the worker, so inline behaviour (CatchableError, Sentry) is preserved.
  defp run_per_slug_in_bounded_process(
         metric,
         version,
         args,
         requested_fields,
         json_variant?,
         user_id
       ) do
    parent = self()
    ref = make_ref()

    # The worker has a fresh process dictionary, so flags must be forwarded explicitly.
    store_executed_sql? = Process.get(:__store_executed_clickhouse_sql__, false)

    # A raw spawn does not set $callers like Task does. Without it, process-owned
    # resources (Ecto sandbox connections, per-test caches and stubs) cannot find
    # the process that started this work.
    callers = [parent | List.wrap(Process.get(:"$callers"))]

    {_pid, monitor_ref} =
      spawn_monitor(fn ->
        Process.put(:"$callers", callers)

        Process.flag(:max_heap_size, %{
          size: @max_heap_size_in_words,
          kill: true,
          error_logger: false
        })

        if store_executed_sql?, do: Process.put(:__store_executed_clickhouse_sql__, true)

        outcome =
          try do
            {:ok,
             fetch_timeseries_data(
               metric,
               version,
               args,
               requested_fields,
               :timeseries_data_per_slug,
               json_variant?,
               user_id
             )}
          rescue
            e in [Sanbase.Metric.CatchableError] -> {:ok, {:error, Exception.message(e)}}
            e -> {:raise, e, __STACKTRACE__}
          end

        # Recorded in the worker's process dictionary - hand it back to the request
        # process, where `executedClickhouseSql` is read.
        executed_sql = Process.get(:__executed_clickhouse_sql_list__, [])
        send(parent, {ref, outcome, executed_sql})
      end)

    receive do
      {^ref, {:ok, result}, executed_sql} ->
        Process.demonitor(monitor_ref, [:flush])
        merge_worker_executed_clickhouse_sql(executed_sql)
        result

      {^ref, {:raise, e, stacktrace}, _executed_sql} ->
        Process.demonitor(monitor_ref, [:flush])
        reraise(e, stacktrace)

      # The heap cap kills the worker with an untrappable :killed exit - the one outcome
      # turned into a friendly error instead of a crash.
      {:DOWN, ^monitor_ref, :process, _pid, :killed} ->
        {:error,
         "The metric '#{metric}' returned too much data for `timeseriesDataPerSlug`. " <>
           "Please use `timeseriesDataPerSlugJson`, which is optimized for large datasets."}

      # Any other worker death is unexpected - surface it so it reaches Sentry.
      {:DOWN, ^monitor_ref, :process, _pid, reason} ->
        raise("timeseriesDataPerSlug bounded worker exited unexpectedly: #{inspect(reason)}")
    end
  end

  # The worker accumulates executed SQL in its own process dictionary. Prepend it to what
  # the request process recorded, keeping the newest-first order the reader expects.
  defp merge_worker_executed_clickhouse_sql([]), do: :ok

  defp merge_worker_executed_clickhouse_sql(executed_sql) do
    existing = Process.get(:__executed_clickhouse_sql_list__, [])
    Process.put(:__executed_clickhouse_sql_list__, executed_sql ++ existing)
  end

  # timeseries_data and timeseries_data_per_slug differ only in the Metric function called.
  defp fetch_timeseries_data(
         metric,
         version,
         args,
         requested_fields,
         function,
         json_variant?,
         user_id
       )
       when function in [:timeseries_data, :timeseries_data_per_slug] do
    only_finalized_data = Map.get(args, :only_finalized_data, false)

    with {:ok, selector} <-
           args_to_selector(args, use_process_dictionary: true, user_id: user_id),
         {:ok, transform} <- MetricTransform.args_to_transform(args),
         true <- all_required_selectors_present?(metric, selector),
         true <- valid_metric_selector_pair?(metric, selector),
         true <- valid_owners_labels_selection?(args),
         true <- valid_timeseries_selection?(requested_fields, args),
         true <- valid_computed_at_selection?(args, json_variant?),
         {:ok, opts} <- selector_args_to_opts(args),
         opts <- Keyword.put(opts, :only_finalized_data, only_finalized_data),
         opts <- Keyword.put(opts, :version, version),
         {:ok, from, to, interval} <-
           transform_datetime_params(selector, metric, transform, args),
         {:ok, result} <-
           apply(Metric, function, [metric, selector, from, to, interval, opts]),
         {:ok, result} <- MetricTransform.apply_transform(transform, result),
         {:ok, result} <- fit_from_datetime(result, %{args | interval: interval}) do
      result =
        result
        |> Enum.reject(&is_nil/1)
        |> format_output(function, args, json_variant?)

      {:ok, result}
    end
    |> maybe_handle_graphql_error(fn error ->
      handle_graphql_error(metric, args_to_raw_selector(args), error)
    end)
  end

  # Naming `computedAt` in `fields` only renames the key, `includeComputedAt: true`
  # includes it. Naming it with the flag off is a contradiction, so reject it.
  defp valid_computed_at_selection?(args, true = _json_variant?) do
    fields = Map.get(args, :fields)
    include_computed_at? = Map.get(args, :include_computed_at, false)

    if is_map(fields) and Map.has_key?(fields, :computed_at) and not include_computed_at? do
      {:error,
       "`computedAt` is named in `fields` but `includeComputedAt` is false. Set " <>
         "`includeComputedAt: true` to include it (naming it in `fields` only renames the key)."}
    else
      true
    end
  end

  defp valid_computed_at_selection?(_args, false = _json_variant?), do: true

  # Typed variants return the maps unchanged - field selection picks the keys.
  defp format_output(result, _function, _args, false = _json_variant?), do: result

  # The `*Json` variants serialize the whole map. `fields` only *renames* output keys, and
  # `include_computed_at` appends `computedAt` (renamable via the `computed_at` entry).
  defp format_output(result, function, args, true = _json_variant?) do
    fields = Map.get(args, :fields) || %{}
    append_computed_at? = Map.get(args, :include_computed_at, false)

    Enum.map(result, &json_row(&1, function, fields, append_computed_at?))
  end

  defp json_row(%{value_ohlc: ohlc} = point, :timeseries_data, fields, append?) do
    %{
      output_key(fields, :datetime) => point.datetime,
      output_key(fields, :value_ohlc) => %{
        output_key(fields, :open) => ohlc.open,
        output_key(fields, :high) => ohlc.high,
        output_key(fields, :low) => ohlc.low,
        output_key(fields, :close) => ohlc.close
      }
    }
    |> maybe_put_computed_at(point, fields, append?)
  end

  defp json_row(%{value: value} = point, :timeseries_data, fields, append?) do
    %{
      output_key(fields, :datetime) => point.datetime,
      output_key(fields, :value) => value
    }
    |> maybe_put_computed_at(point, fields, append?)
  end

  # Per-slug, `computed_at` belongs to each (datetime, slug) pair, not the top level.
  defp json_row(%{datetime: datetime, data: data}, :timeseries_data_per_slug, fields, append?) do
    elements =
      Enum.map(data, fn elem ->
        %{
          output_key(fields, :slug) => elem.slug,
          output_key(fields, :value) => elem.value
        }
        |> maybe_put_computed_at(elem, fields, append?)
      end)

    %{
      output_key(fields, :datetime) => datetime,
      output_key(fields, :data) => elements
    }
  end

  # The caller's rename from `fields`, else the field name itself.
  defp output_key(fields, field), do: Map.get(fields, field, field)

  # The compute timestamp, renamable via the `computed_at` entry of `fields` (default
  # `computedAt`); `nil` for adapters that do not track it.
  defp maybe_put_computed_at(row, _source, _fields, false), do: row

  defp maybe_put_computed_at(row, source, fields, true),
    do: Map.put(row, Map.get(fields, :computed_at, :computedAt), Map.get(source, :computed_at))

  # `timeseriesDataJson`/`timeseriesDataPerSlugJson` (raw `:json`) or the typed ones.
  defp json_variant?(%Absinthe.Resolution{definition: %{schema_node: %{identifier: identifier}}}),
    do: identifier in @json_field_identifiers

  defp transform_datetime_params(selector, metric, transform, args) do
    %{from: from, to: to, interval: interval} = args

    include_incomplete_data = Map.get(args, :include_incomplete_data, false)

    # Calibrate first: it turns the auto interval "" into a concrete one
    with {:ok, from, to, interval} <-
           calibrate(Metric, metric, selector, from, to, interval, 86_400, @datapoints),
         {:ok, interval} <- interval_no_smaller_than_min_interval(metric, interval),
         {:ok, from, to} <-
           calibrate_incomplete_data_params(include_incomplete_data, Metric, metric, from, to),
         {:ok, from} <-
           MetricTransform.calibrate_transform_params(transform, from, to, interval) do
      {:ok, from, to, interval}
    end
  end

  defp interval_no_smaller_than_min_interval(metric, interval) do
    {:ok, metadata} = Metric.metadata(metric)

    if Sanbase.Utils.DateTime.str_to_sec(interval) <
         Sanbase.Utils.DateTime.str_to_sec(metadata.min_interval) do
      {:ok, metadata.min_interval}
    else
      {:ok, interval}
    end
  end

  defp maybe_enrich_with_labels("eth2_top_stakers", data), do: {:ok, data}

  defp maybe_enrich_with_labels(_metric, [%{address: address} | _] = data)
       when is_binary(address) do
    addresses = Enum.map(data, & &1.address) |> Enum.uniq()

    {:ok, labels} = Sanbase.Clickhouse.Label.get_address_labels("ethereum", addresses)

    labeled_data =
      Enum.map(data, fn %{address: address} = elem ->
        address_labels = Map.get(labels, address, []) |> Enum.map(& &1.name)
        Map.put(elem, :labels, address_labels)
      end)

    {:ok, labeled_data}
  end

  defp maybe_enrich_with_labels(_metric, data), do: {:ok, data}

  defp transform_interval("all_spent_coins_cost", interval) do
    Enum.max([Sanbase.Utils.DateTime.str_to_days(interval), 1])
    |> to_string()
    |> Kernel.<>("d")
  end

  defp transform_interval(_, interval), do: interval

  @metrics_allowed_missing_from [
    "all_spent_coins_cost",
    "eth2_staked_amount_per_label"
  ]
  # All histogram metrics except "all_spent_coins_cost" require `from` argument
  defp valid_histogram_args?(metric, args) do
    if metric in @metrics_allowed_missing_from or Map.get(args, :from) do
      true
    else
      {:error, "Missing required `from` argument"}
    end
  end

  defp valid_owners_labels_selection?(%{selector: selector} = _args) do
    cond do
      map_size(Map.take(selector, [:label, :labels])) >= 2 ->
        {:error, "Cannot use both 'label' and 'labels' fields at the same time."}

      map_size(Map.take(selector, [:owner, :owners])) >= 2 ->
        {:error, "Cannot use both 'owner' and 'owners' fields at the same time."}

      Map.has_key?(selector, :labels) and selector.labels == [] ->
        {:error, "The 'labels' selector field must not be an empty list."}

      Map.has_key?(selector, :owners) and selector.owners == [] ->
        {:error, "The 'owners' selector field must not be an empty list."}

      true ->
        true
    end
  end

  defp valid_owners_labels_selection?(_), do: true

  defp valid_timeseries_selection?(requested_fields, args) do
    aggregation = Map.get(args, :aggregation, nil)
    value_requested? = MapSet.member?(requested_fields, "value")
    value_ohlc_requested? = MapSet.member?(requested_fields, "valueOhlc")

    cond do
      aggregation == :ohlc && value_requested? ->
        {:error, "Field value shouldn't be selected when using aggregation ohlc"}

      value_ohlc_requested? && aggregation != :ohlc ->
        {:error, "Selected field valueOhlc works only with aggregation ohlc"}

      value_requested? and value_ohlc_requested? ->
        {:error, "Cannot select value and valueOhlc fields at the same time"}

      true ->
        true
    end
  end

  defguard has_binary_key?(selector, key)
           when is_map_key(selector, key) and
                  is_binary(:erlang.map_get(key, selector))

  defp valid_metric_selector_pair?("social_active_users", selector)
       when not has_binary_key?(selector, :source) do
    {:error,
     """
     The 'social_active_users' metric provides data for a social 'source' argument \
     (twitter, telegram, etc.). All the slug-related arguments are ignored. \
     Provide a 'source' argument.
     """}
  end

  defp valid_metric_selector_pair?(_metric, _selector), do: true

  defp maybe_filter_incomplete_metrics(metrics, nil = _has_incomplete_data), do: metrics

  defp maybe_filter_incomplete_metrics(metrics, true = _has_incomplete_data) do
    incomplete_metrics = Metric.incomplete_metrics()

    MapSet.intersection(MapSet.new(incomplete_metrics), MapSet.new(metrics))
    |> Enum.to_list()
  end

  defp maybe_filter_incomplete_metrics(metrics, false = _has_incomplete_data) do
    incomplete_metrics = Metric.incomplete_metrics()

    metrics -- incomplete_metrics
  end

  defp validate_name_regex_filter(%{name_regex_filter: regex}) when is_binary(regex) do
    case Regex.compile(regex) do
      {:ok, _regex} ->
        :ok

      {:error, {reason, position}} ->
        {:error, "Invalid nameRegexFilter #{inspect(regex)}: #{reason} at position #{position}"}
    end
  end

  defp validate_name_regex_filter(_args), do: :ok

  defp maybe_apply_regex_filter(metrics, nil), do: metrics

  defp maybe_apply_regex_filter(metrics, regex) do
    {:ok, regex} = Regex.compile(regex)
    Enum.filter(metrics, fn metric -> Regex.match?(regex, metric) end)
  end

  defp available_metrics_for_bundle_packages(packages, args, resolution)
       when is_list(packages) and packages != [] do
    case Enum.reject(packages, &Package.valid_slug?/1) do
      [] ->
        case PackageSnapshot.latest() do
          nil ->
            {:error,
             "No published package snapshot exists yet. Publish one before browsing bundle metrics."}

          snapshot ->
            user_metric_access_level = resolution_to_metric_access_level(resolution)

            metrics =
              PackageSnapshot.metrics_for(snapshot, packages)
              |> finalize_available_metrics(args, user_metric_access_level)

            {:ok, metrics}
        end

      invalid ->
        {:error,
         "Unknown metric package(s): #{Enum.join(invalid, ", ")}. " <>
           "Known packages: #{Enum.join(Package.slugs(), ", ")}."}
    end
  end

  defp available_metrics_for_bundle_packages(_packages, _args, _resolution) do
    {:error, "metricPackages is required when plan is BUNDLE"}
  end

  defp finalize_available_metrics(metrics, args, user_metric_access_level) do
    metrics
    |> maybe_filter_incomplete_metrics(args[:has_incomplete_data])
    |> maybe_apply_regex_filter(args[:name_regex_filter])
    |> remove_hidden_metrics()
    |> maybe_remove_alpha_and_beta_metrics(user_metric_access_level)
    |> Enum.uniq()
    |> Enum.sort(:asc)
  end

  defp remove_hidden_metrics(metrics) do
    hidden_metrics = Sanbase.Metric.hidden_metrics()

    metrics
    |> Enum.reject(&(&1 in hidden_metrics))
  end

  defp cached_available_versions(metric) do
    Sanbase.Cache.get_or_store({{__MODULE__, :available_versions, metric}, 120}, fn ->
      Metric.available_versions(metric)
    end)
  end

  defp maybe_remove_experimental_versions(versions, "alpha") do
    versions
  end

  defp maybe_remove_experimental_versions(versions, _access_level) do
    # Only alpha users have access to Experimental versions
    versions |> Enum.reject(&(&1 =~ "Experimental"))
  end

  defp maybe_remove_alpha_and_beta_metrics(metrics, "alpha") do
    # alpha users have access to alpha, beta and released metrics
    metrics
  end

  defp maybe_remove_alpha_and_beta_metrics(metrics, "beta") do
    # beta users have access to beta and released metrics, but not alpha
    alpha_metrics = Sanbase.Metric.alpha_metrics()
    Enum.reject(metrics, &(&1 in alpha_metrics))
  end

  defp maybe_remove_alpha_and_beta_metrics(metrics, _) do
    # normal users have access to released metrics only, and not alpha and beta
    experimental_metrics = Sanbase.Metric.experimental_metrics()
    Enum.reject(metrics, &(&1 in experimental_metrics))
  end

  defp resolution_to_metric_access_level(resolution) do
    get_in(resolution.context, [:auth, :current_user, Access.key(:metric_access_level)]) ||
      "released"
  end

  defp resolution_to_available_metrics_lookback_days(resolution) do
    get_in(resolution.context, [
      :auth,
      :current_user,
      Access.key(:available_metrics_lookback_days)
    ])
  end

  defp user_can_access_version?(metric, version, resolution) do
    metric_access_level = resolution_to_metric_access_level(resolution)

    cond do
      version =~ "Experimental" and metric_access_level != "alpha" ->
        {:error,
         "The requested version is Experimental and only users with alpha access can access it."}

      version =~ "Experimental" ->
        with :ok <- MetricVersionAccess.check_team_only(metric, version, resolution.context),
             do: true

      true ->
        with :ok <- MetricVersionAccess.check(metric, version, resolution.context), do: true
    end
  end

  # Watchlists in the selector are resolved only if they are public or owned by the
  # current user, so the user must be passed when resolving the selector.
  defp selector_opts(resolution) do
    [use_process_dictionary: true, user_id: resolution_to_user_id_or_nil(resolution)]
  end
end

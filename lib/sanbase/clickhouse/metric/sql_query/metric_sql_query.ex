defmodule Sanbase.Clickhouse.MetricAdapter.SqlQuery do
  @moduledoc ~s"""
  Define the SQL queries to access to the v2 metrics in Clickhouse

  The metrics are stored in clickhouse tables where each metric
  is defined by a `metric_id` and every project is defined by an `asset_id`.
  """

  import Sanbase.Utils.DateTime, only: [maybe_str_to_sec: 1]

  @default_version "1.0"
  @default_lookback_days 14

  import Sanbase.Metric.SqlQuery.Helper,
    only: [
      to_unix_timestamp: 3,
      aggregation: 3,
      generate_comparison_string: 3,
      asset_id_filter: 2,
      metric_id_filter: 2,
      versioned_metric_id_filter: 2,
      additional_filters: 3,
      dt_to_unix: 2
    ]

  alias Sanbase.Clickhouse.MetricAdapter.Registry

  def timeseries_data_query(metric, selector, from, to, interval, aggregation, filters, opts) do
    version = Keyword.get(opts, :version) || @default_version

    params = %{
      interval: maybe_str_to_sec(interval),
      metric: Map.get(Registry.name_to_metric_map(), metric),
      from: dt_to_unix(:from, from),
      to: dt_to_unix(:to, to),
      selector: asset_filter_value(selector),
      version: version,
      table: deduce_table(metric, opts)
    }

    only_finalized_data = Keyword.get(opts, :only_finalized_data, false)

    applied_filters = relevant_filters_for_metric(metric, filters)
    {additional_filters, params} = additional_filters(applied_filters, params, trailing_and: true)

    {fixed_parameters_str, params} =
      maybe_get_fixed_parameters(metric, applied_filters, params, opts ++ [trailing_and: true])

    # computed_at is always selected, but the API layer decides whether or not to return it
    sql =
      """
      SELECT
        #{to_unix_timestamp(interval, "dt", argument_name: "interval")} AS t,
        #{aggregation(aggregation, "value", "dt")},
        toUnixTimestamp(max(computed_at2)) AS computed_at
      FROM(
        SELECT
          dt,
          argMax(value, computed_at) AS value,
          max(computed_at) AS computed_at2
        FROM {{table:inline}}
        WHERE
          #{finalized_data_filter_str(params.table, only_finalized_data)}
          #{fixed_parameters_str}
          #{additional_filters}
          #{maybe_convert_to_date(:after, metric, "dt", "toDateTime({{from}})")} AND
          #{maybe_convert_to_date(:before, metric, "dt", "toDateTime({{to}})")} AND
          #{asset_id_filter(selector, argument_name: "selector", allow_missing_slug: true)} AND
          #{versioned_metric_id_filter(metric, argument_name: "metric", version: version, version_arg_name: "version")}
          GROUP BY asset_id, dt
      )
      WHERE
        #{maybe_add_is_not_nan_check(params.table, column_name: "value", trailing_and: true)}
         isNotNull(value)
      GROUP BY t
      ORDER BY t
      """

    Sanbase.Clickhouse.Query.new(sql, params)
  end

  # The fixed-parameter metrics (`combined_historical_balance_funds`,
  # `historical_balance_whales_usd`, etc.) are `combined_labeled_balance` with the
  # label derived from the `label_key` in their fixed parameters:
  #   - one label for all assets: `santiment/<label_key>:v1`
  #   - one label per asset: `santiment/<label_key>(<slug>):v1`
  #   - owners under a parent (CEX/DEX owners): no single label, so a label_fqn is required
  # When the query provides a label_fqn, it is used instead.
  @per_asset_label_keys ["whale_usd_balance"]

  defp maybe_get_fixed_parameters(metric, applied_filters, params, opts) do
    case opts[:fixed_parameters] do
      %{"labels" => labels} ->
        if Keyword.has_key?(applied_filters, :label_fqn) do
          {"", params}
        else
          {sql, params} = fixed_labels_filter(metric, labels, params)
          sql = if opts[:trailing_and], do: sql <> " AND", else: sql
          {sql, params}
        end

      _ ->
        {"", params}
    end
  end

  defp fixed_labels_filter(metric, %{"parent_label_key" => _}, _params) do
    raise(Sanbase.Metric.CatchableError,
      message: "The metric #{metric} requires a 'labelFqn' or 'labelFqns' selector argument"
    )
  end

  defp fixed_labels_filter(_metric, %{"label_key" => label_key}, params)
       when label_key in @per_asset_label_keys do
    # The first condition is redundant, but lets ClickHouse use the label_id index
    sql = """
    label_id IN (SELECT label_id FROM label_metadata WHERE key = {{fixed_label_key}}) AND
    label_id = dictGetUInt64(
      'default.labels_by_fqn',
      'label_id',
      tuple(concat('santiment/', {{fixed_label_key}}, '(', dictGetString('asset_metadata_dict', 'name', asset_id), '):v1'))
    )
    """

    {sql, Map.put(params, "fixed_label_key", label_key)}
  end

  defp fixed_labels_filter(_metric, %{"label_key" => label_key}, params) do
    sql =
      "label_id = dictGetUInt64('default.labels_by_fqn', 'label_id', tuple({{fixed_label_fqn}}))"

    {sql, Map.put(params, "fixed_label_fqn", "santiment/#{label_key}:v1")}
  end

  def timeseries_data_per_slug_query(
        metric,
        slug_or_slugs,
        from,
        to,
        interval,
        aggregation,
        filters,
        opts
      ) do
    version = Keyword.get(opts, :version) || @default_version

    params = %{
      interval: maybe_str_to_sec(interval),
      metric: Map.get(Registry.name_to_metric_map(), metric),
      from: dt_to_unix(:from, from),
      to: dt_to_unix(:to, to),
      selector: slug_or_slugs,
      table: deduce_table(metric, opts),
      version: version
    }

    only_finalized_data = Keyword.get(opts, :only_finalized_data, false)
    {additional_filters, params} = additional_filters(filters, params, trailing_and: true)

    {fixed_parameters_str, params} =
      maybe_get_fixed_parameters(metric, filters, params, opts ++ [trailing_and: true])

    # `computed_at2` alias: see note in timeseries_data_query/8.
    sql = """
    SELECT
      #{to_unix_timestamp(interval, "dt", argument_name: "interval")} AS t,
      dictGetString('asset_metadata_dict', 'name', asset_id) AS slug,
      #{aggregation(aggregation, "value2", "dt")} AS value,
      toUnixTimestamp(max(computed_at2)) AS computed_at
    FROM(
      SELECT
        asset_id,
        dt,
        argMax(value, computed_at) AS value2,
        max(computed_at) AS computed_at2
      FROM {{table:inline}}
      WHERE
        #{finalized_data_filter_str(params.table, only_finalized_data)}
        #{fixed_parameters_str}
        #{additional_filters}
        #{maybe_convert_to_date(:after, metric, "dt", "toDateTime({{from}})")} AND
        #{maybe_convert_to_date(:before, metric, "dt", "toDateTime({{to}})")} AND
        #{asset_id_filter(%{slug: slug_or_slugs}, argument_name: "selector")} AND
        #{versioned_metric_id_filter(metric, argument_name: "metric", version: version, version_arg_name: "version")} AND
        #{maybe_add_is_not_nan_check(params.table, column_name: "value", trailing_and: true)}
      isNotNull(value)
      GROUP BY asset_id, dt
    )
    GROUP BY t, asset_id
    ORDER BY t
    """

    Sanbase.Clickhouse.Query.new(sql, params)
  end

  def aggregated_timeseries_data_query(metric, slugs, from, to, aggregation, filters, opts) do
    # With `:last` aggregation, scanning big intervals wastes resources as only the last
    # value is used, so `from` is rewritten closer to `to`. Bad for lagging values, but a
    # value lagging more than 7 days is safely assumed to be unsupported.
    from =
      case aggregation do
        :last -> Enum.max([from, Timex.shift(to, days: -7)], DateTime)
        _ -> from
      end

    version = Keyword.get(opts, :version) || @default_version

    params = %{
      slugs: slugs,
      # Fetch internal metric name used. Fallback to the same name if missing.
      metric: Map.get(Registry.name_to_metric_map(), metric),
      from: dt_to_unix(:from, from),
      to: dt_to_unix(:to, to),
      table: deduce_table(metric, opts),
      version: version
    }

    only_finalized_data = Keyword.get(opts, :only_finalized_data, false)

    applied_filters = relevant_filters_for_metric(metric, filters)
    {additional_filters, params} = additional_filters(applied_filters, params, trailing_and: true)

    {fixed_parameters_str, params} =
      maybe_get_fixed_parameters(metric, applied_filters, params, opts ++ [trailing_and: true])

    sql = """
    SELECT slug, SUM(value), toUInt32(SUM(has_changed))
    FROM (
      SELECT
        arrayJoin({{slugs}}) AS slug,
        toFloat64(0) AS value,
        toUInt32(0) AS has_changed

      UNION ALL

      SELECT
        name AS slug,
        #{aggregation(aggregation, "value", "dt")} AS value,
        toUInt32(1) AS has_changed
      FROM(
        SELECT dt, asset_id, argMax(value, computed_at) AS value
        FROM (
          SELECT dt, asset_id, metric_id, value, computed_at
          FROM {{table:inline}}
          WHERE
            #{finalized_data_filter_str(params.table, only_finalized_data)}
            #{fixed_parameters_str}
            #{additional_filters}
            #{asset_id_filter(%{slug: slugs}, argument_name: "slugs")} AND
            #{versioned_metric_id_filter(metric, argument_name: "metric", version: version, version_arg_name: "version")} AND
            #{maybe_convert_to_date(:after, metric, "dt", "toDateTime({{from}})")} AND
            #{maybe_convert_to_date(:before, metric, "dt", "toDateTime({{to}})")} AND
            #{maybe_add_is_not_nan_check(params.table, column_name: "value", trailing_and: true)}
            isNotNull(value)
          )
          GROUP BY asset_id, dt
      )
      INNER JOIN (
        SELECT asset_id, name
        FROM asset_metadata FINAL
      ) USING (asset_id)
      GROUP BY slug
    )
    GROUP BY slug
    """

    Sanbase.Clickhouse.Query.new(sql, params)
  end

  def slugs_by_filter_query(metric, from, to, operation, threshold, aggregation, filters, opts)
      when operation in [:percent_up, :percent_down] do
    prev_from = DateTime.add(from, -DateTime.diff(to, from))
    threshold = threshold / 1.0
    version = Keyword.get(opts, :version) || @default_version

    comparison =
      case operation do
        :percent_up -> "value >= #{threshold}"
        :percent_down -> "value <= #{-threshold}"
      end

    curr_query =
      aggregated_slugs_base_query(metric, version, from, to, aggregation, filters, opts)

    prev_query =
      aggregated_slugs_base_query(metric, version, prev_from, from, aggregation, filters, opts)

    # Rename param references in the previous-period query to avoid collisions
    # with the current-period query. Use the prev_query's actual param values
    # (which include any :last aggregation optimization).
    prev_sql =
      prev_query.sql
      |> String.replace("{{from}}", "{{prev_from}}")
      |> String.replace("{{to}}", "{{prev_to}}")

    sql = """
    SELECT slug, value
    FROM (
      SELECT
        curr.slug AS slug,
        ((curr.value - prev.value) / prev.value) * 100 AS value
      FROM (
        #{curr_query.sql}
      ) curr
      INNER JOIN (
        #{prev_sql}
      ) prev ON curr.slug = prev.slug
      WHERE prev.value != 0
    )
    WHERE #{comparison}
    """

    params =
      curr_query.parameters
      |> Map.put(:prev_from, prev_query.parameters[:from])
      |> Map.put(:prev_to, prev_query.parameters[:to])

    Sanbase.Clickhouse.Query.new(sql, params)
  end

  def slugs_by_filter_query(metric, from, to, operation, threshold, aggregation, filters, opts) do
    version = Keyword.get(opts, :version) || @default_version

    query_struct =
      aggregated_slugs_base_query(metric, version, from, to, aggregation, filters, opts)

    sql =
      query_struct.sql <>
        """
        WHERE #{generate_comparison_string("value", operation, threshold)}
        """

    Sanbase.Clickhouse.Query.put_sql(query_struct, sql)
  end

  def slugs_order_query(metric, from, to, direction, aggregation, filters, opts)
      when direction in [:asc, :desc] do
    version = Keyword.get(opts, :version) || @default_version

    query_struct =
      aggregated_slugs_base_query(metric, version, from, to, aggregation, filters, opts)

    sql =
      query_struct.sql <>
        """
        ORDER BY value #{direction |> Atom.to_string() |> String.upcase()}
        """

    Sanbase.Clickhouse.Query.put_sql(query_struct, sql)
  end

  defp aggregated_slugs_base_query(metric, version, from, to, aggregation, filters, opts) do
    # With `:last` aggregation, scanning big intervals wastes resources as only the last
    # value is used, so `from` is rewritten closer to `to`. Bad for lagging values, but a
    # value lagging more than 7 days is safely assumed to be unsupported.
    from =
      case aggregation do
        :last -> Enum.max([from, Timex.shift(to, days: -7)], DateTime)
        _ -> from
      end

    params = %{
      # Fetch internal metric name used. Fallback to the same name if missing.
      metric: Map.get(Registry.name_to_metric_map(), metric),
      from: dt_to_unix(:from, from),
      to: dt_to_unix(:to, to),
      version: version
    }

    {additional_filters, params} =
      maybe_get_additional_filters(metric, filters, params, trailing_and: true)

    # Table is interpolated in FROM as the caller of this function can also set
    # `table` param
    table = deduce_table(metric, opts)

    sql = """
    SELECT
      dictGetString('asset_metadata_dict', 'name', asset_id) AS slug,
      value3 AS value
    FROM (
      SELECT asset_id, #{aggregation(aggregation, "value2", "dt")} AS value3
      FROM (
        SELECT asset_id, dt, argMax(value, computed_at) AS value2
        FROM #{table}
        WHERE
          #{additional_filters}
          #{versioned_metric_id_filter(metric, argument_name: "metric", version: version, version_arg_name: "version")} AND
          #{maybe_convert_to_date(:after, metric, "dt", "toDateTime({{from}})")} AND
          #{maybe_convert_to_date(:before, metric, "dt", "toDateTime({{to}})")} AND
          #{maybe_add_is_not_nan_check(table, column_name: "value", trailing_and: true)}
          isNotNull(value)
        GROUP BY asset_id, dt
      )
      GROUP BY asset_id
    )
    """

    Sanbase.Clickhouse.Query.new(sql, params)
  end

  def available_label_fqns_for_fixed_parameters_query(metric, %{"labels" => labels}) do
    do_available_label_fqns_for_fixed_parameters_query(metric, nil, labels)
  end

  def available_label_fqns_for_fixed_parameters_query(metric, slug, %{"labels" => labels}) do
    do_available_label_fqns_for_fixed_parameters_query(metric, slug, labels)
  end

  # Owners (CEX/DEX owners): the owner labels with data for the metric. There is no
  # owner -> exchange relation in label_metadata, so CEX and DEX owners are not split.
  defp do_available_label_fqns_for_fixed_parameters_query(
         metric,
         slug,
         %{"parent_label_key" => _, "label_key" => label_key}
       ) do
    asset_filter_str =
      if slug, do: "AND " <> asset_id_filter(%{slug: slug}, argument_name: "slug"), else: ""

    sql = """
    SELECT DISTINCT dictGet('labels_dict', 'fqn', label_id) AS fqn
    FROM labeled_intraday_metrics_v2
    WHERE
      label_id IN (SELECT label_id FROM label_metadata WHERE key = {{label_key}}) AND
      dt >= now() - INTERVAL 365 DAY AND
      #{metric_id_filter(metric, argument_name: "metric")}
      #{asset_filter_str}
    """

    params = %{
      metric: Map.get(Registry.name_to_metric_map(), metric),
      label_key: label_key,
      slug: slug
    }

    Sanbase.Clickhouse.Query.new(sql, params)
  end

  defp do_available_label_fqns_for_fixed_parameters_query(
         _metric,
         slug,
         %{"label_key" => label_key}
       )
       when label_key in @per_asset_label_keys do
    fqn_filter_str =
      if slug,
        do: "fqn = concat('santiment/', {{label_key}}, '(', {{slug}}, '):v1')",
        else: "key = {{label_key}}"

    sql = """
    SELECT DISTINCT fqn
    FROM label_metadata
    WHERE #{fqn_filter_str}
    """

    Sanbase.Clickhouse.Query.new(sql, %{label_key: label_key, slug: slug})
  end

  defp do_available_label_fqns_for_fixed_parameters_query(_metric, _slug, %{
         "label_key" => label_key
       }) do
    sql = """
    SELECT DISTINCT fqn
    FROM label_metadata
    WHERE fqn = {{fqn}}
    """

    Sanbase.Clickhouse.Query.new(sql, %{fqn: "santiment/#{label_key}:v1"})
  end

  def available_label_fqns_for_labeled_intraday_metrics_query(metric) do
    sql = """
    SELECT DISTINCT dictGet('labels_dict', 'fqn', label_id) AS fqn
    FROM labeled_intraday_metrics_v2
    WHERE
      dt >= now() - INTERVAL 365 DAY AND
      #{metric_id_filter(metric, argument_name: "metric")}
    """

    params =
      %{
        metric: Map.get(Registry.name_to_metric_map(), metric)
      }

    Sanbase.Clickhouse.Query.new(sql, params)
  end

  def available_label_fqns_for_labeled_intraday_metrics_query(metric, slug) do
    sql = """
    SELECT DISTINCT dictGet('labels_dict', 'fqn', label_id) AS fqn
    FROM labeled_intraday_metrics_v2
    WHERE
      dt >= now() - INTERVAL 365 DAY AND
      #{metric_id_filter(metric, argument_name: "metric")} AND
      #{asset_id_filter(%{slug: slug}, argument_name: "slug")}
    """

    params =
      %{
        metric: Map.get(Registry.name_to_metric_map(), metric),
        slug: slug
      }

    Sanbase.Clickhouse.Query.new(sql, params)
  end

  def available_slugs_query() do
    sql = """
    SELECT DISTINCT(name)
    FROM asset_metadata FINAL
    WHERE
      asset_id GLOBAL IN (
        SELECT DISTINCT(asset_id)
        FROM available_metrics
      )
    """

    params = %{}

    Sanbase.Clickhouse.Query.new(sql, params)
  end

  def available_slugs_for_metric_query(metric, opts) do
    version = Keyword.get(opts, :version) || @default_version
    lookback_days = Keyword.get(opts, :lookback_days) || @default_lookback_days

    sql = """
    SELECT DISTINCT(name)
    FROM asset_metadata FINAL
    WHERE
      asset_id IN (
        SELECT DISTINCT(asset_id)
        FROM available_metrics
        WHERE
          #{versioned_metric_id_filter(metric, argument_name: "metric", version: version, version_arg_name: "version")} AND
          end_dt > now() - INTERVAL {{lookback_days}} DAY
      ) AND
      asset_id NOT IN (
        SELECT DISTINCT(asset_id)
        FROM publicly_disabled_metrics
        WHERE
          #{metric_id_filter(metric, argument_name: "metric")}
      )
    """

    params = %{
      metric: Map.get(Registry.name_to_metric_map(), metric),
      version: version,
      lookback_days: lookback_days
    }

    Sanbase.Clickhouse.Query.new(sql, params)
  end

  @doc ~s"""
  Return the subset of `slugs` that have data for `metric_name` according to the
  `available_metrics` table.

  `metric_name` must be the metric name as stored in `metric_metadata_external`
  — for registry-backed metrics that is the internal metric name, for price
  metrics it is the metric name itself.

  We pass slugs explicitly as this function is used with non-crypto assets.
  We want to fetch all the non-crypto assets that have value for a given metric.
  For now the number of non-crypto assets is low and passing them as argument
  is more efficient than returning thousands of assets and filter them in the backend.
  The future solution would be to store in CH asset_metadata whether an asset is crypto
  or non-crypto.
  """
  def available_slugs_for_metric_and_slugs_query(metric_name, slugs, opts)
      when is_binary(metric_name) and is_list(slugs) do
    version = Keyword.get(opts, :version) || @default_version
    lookback_days = Keyword.get(opts, :lookback_days) || @default_lookback_days

    sql = """
    SELECT DISTINCT(name)
    FROM asset_metadata FINAL
    WHERE
      name IN ({{slugs}}) AND
      asset_id IN (
        SELECT DISTINCT(asset_id)
        FROM available_metrics
        WHERE
          #{versioned_metric_id_filter(metric_name, argument_name: "metric", version: version, version_arg_name: "version")} AND
          end_dt > now() - INTERVAL {{lookback_days}} DAY
      ) AND
      asset_id NOT IN (
        SELECT DISTINCT(asset_id)
        FROM publicly_disabled_metrics
        WHERE
          #{metric_id_filter(metric_name, argument_name: "metric")}
      )
    """

    params = %{
      metric: metric_name,
      version: version,
      lookback_days: lookback_days,
      slugs: slugs
    }

    Sanbase.Clickhouse.Query.new(sql, params)
  end

  def last_datetime_computed_at_query(metric, selector, opts \\ []) do
    version = Keyword.get(opts, :version) || @default_version

    sql = """
    SELECT toUnixTimestamp(argMax(computed_at, dt))
    FROM #{Map.get(Registry.table_map(), metric)} FINAL
    WHERE
      #{versioned_metric_id_filter(metric, argument_name: "metric", version: version, version_arg_name: "version")} AND
      #{asset_id_filter(selector, argument_name: "selector")}
    """

    params = %{
      metric: Map.get(Registry.name_to_metric_map(), metric),
      selector: asset_filter_value(selector),
      version: version
    }

    Sanbase.Clickhouse.Query.new(sql, params)
  end

  def first_datetime_query(metric, nil, opts) do
    version = Keyword.get(opts, :version) || @default_version

    sql = """
    SELECT
      toUnixTimestamp(start_dt)
    FROM available_metrics FINAL
    WHERE
      #{versioned_metric_id_filter(metric, argument_name: "metric", version: version, version_arg_name: "version")}
    """

    params = %{
      metric: Map.get(Registry.name_to_metric_map(), metric),
      version: version
    }

    Sanbase.Clickhouse.Query.new(sql, params)
  end

  def first_datetime_query(metric, selector, opts) do
    version = Keyword.get(opts, :version) || @default_version

    sql = """
    SELECT
      toUnixTimestamp(argMax(start_dt, computed_at))
    FROM available_metrics
    WHERE
      #{asset_id_filter(selector, argument_name: "selector")} AND
      #{versioned_metric_id_filter(metric, argument_name: "metric", version: version, version_arg_name: "version")}
    """

    params = %{
      metric: Map.get(Registry.name_to_metric_map(), metric),
      selector: asset_filter_value(selector),
      version: version
    }

    Sanbase.Clickhouse.Query.new(sql, params)
  end

  def available_metrics_for_selector_query(selector, opts \\ []) do
    selector_value =
      case selector do
        %{slug: slug} -> slug
        %{contract_address: contract_address} -> contract_address
      end

    lookback_days = Keyword.get(opts, :lookback_days) || @default_lookback_days

    sql = """
    SELECT dictGet('metrics', 'name', metric_id)
    FROM available_metrics FINAL
    WHERE
      #{asset_id_filter(selector, argument_name: "selector")} AND
      end_dt > now() - INTERVAL {{lookback_days}} DAY AND
      metric_id NOT IN (
        SELECT metric_id
        FROM publicly_disabled_metrics
        WHERE
          #{asset_id_filter(selector, argument_name: "selector")}
      )
    """

    params = %{selector: selector_value, lookback_days: lookback_days}
    Sanbase.Clickhouse.Query.new(sql, params)
  end

  def available_metrics_for_slug_query(slug, opts \\ []) do
    selector = %{slug: slug}
    available_metrics_for_selector_query(selector, opts)
  end

  def available_versions_query(metric) do
    sql = """
    SELECT version
    FROM metric_metadata_external FINAL
    WHERE name = {{metric}}
    """

    params = %{metric: Map.get(Registry.name_to_metric_map(), metric, metric)}

    Sanbase.Clickhouse.Query.new(sql, params)
  end

  def available_versions_all_metrics_query() do
    sql = """
    SELECT name, version
    FROM metric_metadata_external FINAL
    """

    params = %{}

    Sanbase.Clickhouse.Query.new(sql, params)
  end

  def metrics_with_weighted_age_implementation_query() do
    sql = """
    SELECT dictGet('metrics', 'name', metric_id)
    FROM experimental.available_metrics_experimental
    """

    params = %{}
    Sanbase.Clickhouse.Query.new(sql, params)
  end

  # Private functions

  defp maybe_add_is_not_nan_check(table, opts) do
    if table in ["distribution_deltas_5min"] do
      ""
    else
      clause = "NOT isNaN(#{Keyword.fetch!(opts, :column_name)})"
      if opts[:trailing_and], do: clause <> " AND", else: clause
    end
  end

  defp maybe_convert_to_date(:after, metric, dt_column, sql_dt_description) do
    table = Map.get(Registry.table_map(), metric)
    min_interval = Map.get(Registry.min_interval_map(), metric)
    min_interval_seconds = Sanbase.Utils.DateTime.str_to_sec(min_interval)

    cond do
      String.starts_with?(table, "daily") ->
        "#{dt_column} >= toDate(#{sql_dt_description})"

      # There are daily metrics (with min_interval that is 1d, 7d, etc.) in intraday_metrics table
      rem(min_interval_seconds, 86_400) == 0 ->
        "toDate(#{dt_column}) >= toDate(#{sql_dt_description})"

      true ->
        "#{dt_column} >= #{sql_dt_description}"
    end
  end

  defp maybe_convert_to_date(:before, metric, dt_column, sql_dt_description) do
    table = Map.get(Registry.table_map(), metric)
    min_interval = Map.get(Registry.min_interval_map(), metric)
    min_interval_seconds = Sanbase.Utils.DateTime.str_to_sec(min_interval)

    cond do
      String.starts_with?(table, "daily") ->
        "#{dt_column} <= toDate(#{sql_dt_description})"

      rem(min_interval_seconds, 86_400) == 0 ->
        "toDate(#{dt_column}) <= toDate(#{sql_dt_description})"

      true ->
        "#{dt_column} < #{sql_dt_description}"
    end
  end

  defp maybe_get_additional_filters(metric, filters, params, opts) do
    # If the filters in `filters` are not specified in the available selectors
    # it will cause an error or not expected behavior if we proceed with them.
    relevant_filters = relevant_filters_for_metric(metric, filters)
    additional_filters(relevant_filters, params, opts)
  end

  defp relevant_filters_for_metric(metric, filters) do
    selectors = Map.get(Registry.selectors_map(), metric, [])
    Enum.filter(filters, fn {filter, _} -> filter in selectors end)
  end

  defp asset_filter_value(%{slug: slug_or_slugs}), do: slug_or_slugs
  defp asset_filter_value(_), do: nil

  defp finalized_data_filter_str("intraday_metrics" <> _, true), do: "is_finalized = true AND"
  defp finalized_data_filter_str("daily_metrics_v2" <> _, true), do: "is_finalized = true AND"
  defp finalized_data_filter_str(_, _), do: ""

  defp deduce_table(metric, opts) do
    table = Map.get(Registry.table_map(), metric)
    version = Keyword.get(opts, :version) || @default_version

    if version =~ "Experimental" do
      table <> "_experimental"
    else
      table
    end
  end
end

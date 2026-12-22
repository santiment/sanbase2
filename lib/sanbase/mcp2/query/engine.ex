defmodule Sanbase.MCP2.Query.Engine do
  @moduledoc """
  Fetches the values of `Sanbase.MCP2.Query.Series` for a window `[from, to)`.

  All tools that return values use it, so the same series, window and interval give the same
  numbers everywhere. Neither the window nor the interval is ever changed. A series that
  cannot be served gets a status and a reason, the others are not affected:

    * `:observed` - has values in the window
    * `:no_data` - the metric has this asset, but no values in the window
    * `:unsupported` - the metric does not have this asset
    * `:failed_retryable` - the backend failed
    * `:interval_too_small` - the metric is not computed that often
    * `:invalid_argument` - the interval, aggregation or selector does not work for it
  """

  alias Sanbase.MCP2.Catalog.AssetIndex
  alias Sanbase.MCP2.Catalog.SelectorValues
  alias Sanbase.MCP2.Error
  alias Sanbase.MCP2.Query.Interval
  alias Sanbase.MCP2.Query.LabelOverlap
  alias Sanbase.MCP2.Query.Names
  alias Sanbase.MCP2.Query.Series
  alias Sanbase.Metric

  require Logger

  @day 86_400
  @timeout 25_000
  @concurrency 8
  @max_pairs_shown 6

  @clickhouse Sanbase.Clickhouse.MetricAdapter
  # The others turn toStartOfMonth into 30 days, or do not know it
  @calendar_modules [
    @clickhouse,
    Sanbase.Price.MetricAdapter,
    Sanbase.PricePair.MetricAdapter,
    Sanbase.Clickhouse.Github.MetricAdapter,
    Sanbase.Contract.MetricAdapter
  ]
  # The others ignore the aggregation
  @aggregation_modules [
    @clickhouse,
    Sanbase.Price.MetricAdapter,
    Sanbase.PricePair.MetricAdapter,
    Sanbase.Clickhouse.TopHolders.MetricAdapter
  ]
  @batch_modules [@clickhouse, Sanbase.Price.MetricAdapter, Sanbase.PricePair.MetricAdapter]

  # Social data keeps coming after a bucket is first published, the same rule as in
  # `Sanbase.MCP.FetchMetricDataTool`
  @social_prefixes ["social_volume_", "social_dominance_", "sentiment_"]
  @social_preliminary_seconds 2 * 3600

  @type status ::
          :observed
          | :no_data
          | :unsupported
          | :failed_retryable
          | :interval_too_small
          | :invalid_argument

  @type point :: %{datetime: DateTime.t(), value: number()}

  @type result :: %{
          series: Series.t(),
          status: status(),
          reason: String.t() | nil,
          points: [point()],
          # The points of the buckets that are entirely in the window and final
          complete_points: [point()],
          # From this bucket on the values can still change
          incomplete_from: DateTime.t() | nil,
          # The first bucket starts before the window and has only a part of its values
          clipped_start: DateTime.t() | nil
        }

  @spec run([Series.t()], DateTime.t(), DateTime.t(), Interval.t()) :: [result()]
  def run(series, from, to, interval) do
    now = DateTime.utc_now(:second)
    window = %{from: from, to: to, interval: interval, now: now}

    {servable, rejected} = Enum.split_with(series, &is_nil(problem(&1, interval)))

    rejected =
      Map.new(rejected, fn series ->
        {status, reason} = problem(series, interval)
        {series.id, result(series, status, reason)}
      end)

    results = servable |> fetch(window) |> explain_missing() |> Map.merge(rejected)
    Enum.map(series, &Map.fetch!(results, &1.id))
  end

  @doc "Why the series cannot be fetched with this interval, nil when it can."
  @spec problem(Series.t(), Interval.t()) :: {status(), String.t()} | nil
  def problem(%Series{entry: entry, aggregation: aggregation} = series, interval) do
    module = module(series)
    min_interval = entry.min_interval || "1s"
    seconds = Interval.seconds(interval)

    cond do
      seconds < Interval.seconds(min_interval) ->
        {:interval_too_small,
         "the smallest interval is #{min_interval}" <> intraday_hint(series.intraday, seconds)}

      Interval.function?(interval) and module not in @calendar_modules ->
        {:invalid_argument,
         "#{interval} does not work for this series, use a fixed interval such as 1d, 7d or 30d"}

      module not in @aggregation_modules and
          aggregation != Names.default_aggregation(entry.metric) ->
        {:invalid_argument,
         "only the default aggregation #{Names.default_aggregation(entry.metric)} works for this series"}

      aggregation == :sum and entry.description.deduplicated != nil and
          seconds > Interval.seconds(min_interval) ->
        {:invalid_argument,
         "sum over several #{min_interval} values counts the same #{entry.description.deduplicated} " <>
           "repeatedly, use another aggregation"}

      true ->
        nil
    end
  end

  defp intraday_hint(%{metric: metric, min_interval: min_interval}, seconds) do
    if Interval.seconds(min_interval) <= seconds, do: ", or use #{metric}", else: ""
  end

  defp intraday_hint(nil, _seconds), do: ""

  defp module(%Series{query: %{ecosystem: _}}), do: @clickhouse
  defp module(series), do: Metric.get_module(series.metric, selector: series.query)

  defp result(series, status, reason) do
    %{
      series: series,
      status: status,
      reason: reason,
      points: [],
      complete_points: [],
      incomplete_from: nil,
      clipped_start: nil
    }
  end

  # Fetching

  defp fetch(series, window) do
    jobs = jobs(series)

    jobs
    |> Sanbase.Parallel.map(&load(&1, window),
      ordered: true,
      max_concurrency: @concurrency,
      timeout: @timeout,
      on_timeout: :kill_task,
      request_context: Sanbase.RequestContext.current()
    )
    |> Enum.zip(jobs)
    |> Enum.flat_map(fn
      {%{} = results, _job} -> Map.to_list(results)
      # The task was killed
      {error, job} -> Enum.map(job, &{&1.id, failed(&1, error)})
    end)
    |> Map.new()
  end

  # One query for all assets of a metric when the backend can do it
  defp jobs(series) do
    {batchable, single} = Enum.split_with(series, &batchable?/1)

    batches =
      batchable
      |> Enum.group_by(&{&1.metric, &1.aggregation})
      |> Map.values()
      # The rows are told apart by the slug
      |> Enum.flat_map(fn series ->
        unique = Enum.uniq_by(series, & &1.query.slug)
        [unique | Enum.map(series -- unique, &[&1])]
      end)

    batches ++ Enum.map(single, &[&1])
  end

  # The price metrics of stocks and commodities are replaced by others only when they are
  # fetched one by one
  defp batchable?(%Series{query: %{slug: slug} = query, filters: []} = series)
       when map_size(query) == 1 do
    module(series) in @batch_modules and match?(%{type: :crypto}, AssetIndex.get(slug)) and
      not LabelOverlap.check?(series)
  end

  defp batchable?(_series), do: false

  # Some adapters raise for selectors they cannot handle
  defp load(job, window) do
    do_load(job, window)
  rescue
    error -> Map.new(job, &{&1.id, failed(&1, error)})
  end

  defp do_load([series], window) do
    with :ok <- check_overlap(series, window),
         {:ok, rows} <- timeseries_data(series, window) do
      %{series.id => observed(series, rows, window)}
    else
      {:overlap, reason} -> %{series.id => result(series, :invalid_argument, reason)}
      error -> %{series.id => failed(series, error)}
    end
  end

  defp do_load([%{metric: metric, aggregation: aggregation} = first | _] = job, window) do
    slugs = Enum.map(job, & &1.query.slug)

    case Metric.timeseries_data_per_slug(
           metric,
           %{slug: slugs},
           window.from,
           query_to(first, window.to),
           window.interval,
           aggregation: aggregation
         ) do
      {:ok, rows} ->
        by_slug =
          for(
            %{datetime: datetime, data: data} <- rows,
            row <- data,
            do: {row.slug, datetime, row.value}
          )
          |> Enum.group_by(&elem(&1, 0), fn {_, datetime, value} ->
            %{datetime: datetime, value: value}
          end)

        Map.new(job, &{&1.id, observed(&1, Map.get(by_slug, &1.query.slug, []), window)})

      error ->
        Map.new(job, &{&1.id, failed(&1, error)})
    end
  end

  defp timeseries_data(%Series{query: %{ecosystem: ecosystem}} = series, window) do
    Sanbase.Ecosystem.Metric.timeseries_data(
      [ecosystem],
      series.metric,
      window.from,
      window.to,
      window.interval,
      aggregation: series.aggregation
    )
  end

  defp timeseries_data(series, window) do
    filters = if series.filters != [], do: [additional_filters: series.filters], else: []
    source = if source = series.query[:source], do: [source: source], else: []

    Metric.timeseries_data(
      series.metric,
      series.query,
      window.from,
      query_to(series, window.to),
      window.interval,
      aggregation(series) ++ filters ++ source
    )
  end

  defp aggregation(series) do
    if module(series) in @aggregation_modules, do: [aggregation: series.aggregation], else: []
  end

  # The queries of the metrics with daily values include the day of `to`
  defp query_to(series, to) do
    if daily_rows?(series) and DateTime.to_time(to) == ~T[00:00:00],
      do: DateTime.add(to, -1, :second),
      else: to
  end

  defp daily_rows?(series) do
    module(series) == @clickhouse and not is_map_key(series.query, :ecosystem) and
      rem(Interval.seconds(series.entry.min_interval || "1s"), @day) == 0
  end

  defp check_overlap(series, window) do
    if LabelOverlap.check?(series) do
      from = if daily_rows?(series), do: start_of_day(window.from), else: window.from

      case LabelOverlap.pairs(series, from, window.to) do
        {:ok, []} -> :ok
        {:ok, pairs} -> {:overlap, overlap_reason(series, pairs)}
        error -> error
      end
    else
      :ok
    end
  end

  defp overlap_reason(series, pairs) do
    fields = for field <- [:owner, :label], not Keyword.has_key?(series.filters, field), do: field
    owners? = :owner in fields and Enum.any?(pairs, fn {owner, _} -> owner != "" end)

    shown =
      pairs
      |> Enum.map(fn {owner, label} -> if owners?, do: "#{owner}/#{label}", else: label end)
      |> Enum.uniq()

    more = if length(shown) > @max_pairs_shown, do: ", …", else: ""

    "several #{if owners?, do: "owner/label pairs", else: "labels"} match: " <>
      Enum.join(Enum.take(shown, @max_pairs_shown), ", ") <>
      more <> ". Set #{if owners?, do: Enum.join(fields, " and "), else: "label"} to choose one"
  end

  defp failed(series, error) do
    selector = Series.format_selector(series.selector)
    Logger.warning("[MCP2] Failed to fetch #{series.metric} #{selector}: #{inspect(error)}")
    result(series, :failed_retryable, "the backend failed, retry this series")
  end

  # Points

  defp observed(series, rows, window) do
    first_bucket = Interval.bucket_start(window.from, window.interval)

    points =
      for(
        %{datetime: datetime, value: value} when is_number(value) <- rows,
        not DateTime.before?(datetime, first_bucket),
        DateTime.before?(datetime, window.to),
        do: %{datetime: datetime, value: value}
      )
      |> Enum.sort_by(& &1.datetime, DateTime)

    # A day of a daily metric is always whole, also when `from` is in the middle of it
    from = if daily_rows?(series), do: start_of_day(window.from), else: window.from
    final_until = final_until(series, window)

    clipped? = &DateTime.before?(&1.datetime, from)

    incomplete? =
      &DateTime.after?(Interval.shift(&1.datetime, 1, window.interval), final_until)

    result = result(series, if(points == [], do: :no_data, else: :observed), nil)

    %{
      result
      | points: points,
        complete_points: Enum.reject(points, &(clipped?.(&1) or incomplete?.(&1))),
        incomplete_from: points |> Enum.find(incomplete?) |> then(&(&1 && &1.datetime)),
        clipped_start: points |> Enum.find(clipped?) |> then(&(&1 && &1.datetime))
    }
  end

  defp final_until(series, window) do
    final_until =
      if social?(series.metric),
        do: DateTime.add(window.now, -@social_preliminary_seconds, :second),
        else: window.now

    Enum.min([final_until, window.to], DateTime)
  end

  @doc "Whether the last values of the metric are published before all data is in."
  @spec social?(String.t()) :: boolean()
  def social?(metric), do: String.starts_with?(metric, @social_prefixes)

  defp start_of_day(datetime), do: Interval.bucket_start(datetime, "1d")

  # Series without values and failed ones

  # Checked only for them, so the usual call does not pay for it. An asset the metric does
  # not have can also make the adapter fail.
  defp explain_missing(results) do
    results
    |> Sanbase.Parallel.map(
      fn
        {id, %{status: status} = result} when status in [:no_data, :failed_retryable] ->
          {id, explain(result)}

        other ->
          other
      end,
      max_concurrency: @concurrency,
      timeout: 2 * @timeout,
      request_context: Sanbase.RequestContext.current()
    )
    |> Map.new()
  end

  defp explain(%{series: series} = result) do
    cond do
      covered?(series) == false ->
        %{result | status: :unsupported, reason: "the metric does not have this asset"}

      result.status == :no_data ->
        case unknown_label(series) do
          nil -> %{result | reason: "no values in the window"}
          reason -> %{result | status: :invalid_argument, reason: reason}
        end

      true ->
        result
    end
  end

  # nil when it is not known
  defp covered?(%Series{query: %{slug: slug}, metric: metric}) do
    type = with %{type: type} <- AssetIndex.get(slug), do: type

    available =
      case type do
        :group -> Metric.available_group_slugs(metric)
        :non_crypto -> Metric.available_non_crypto_asset_slugs(metric)
        _ -> Metric.available_slugs(metric)
      end

    # An empty list means that the adapter cannot tell. The list for non-crypto assets is not
    # complete: price_usd of s-and-p-500 has values and is not in it.
    case available do
      {:ok, [_ | _] = slugs} -> slug in slugs or if(type == :non_crypto, do: nil, else: false)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp covered?(_series), do: nil

  defp unknown_label(series) do
    slug = series.query[:slug]
    owner = series.filters[:owner]

    Enum.find_value([:owner, :label, :label_fqn], fn field ->
      value = series.filters[field]
      owner = if field == :label, do: owner && String.downcase(owner)

      with true <- is_binary(value),
           {:ok, [_ | _] = known} <-
             SelectorValues.list(series.metric, to_string(field), slug, owner),
           false <- String.downcase(value) in Enum.map(known, &String.downcase/1) do
        closest =
          case Error.closest(value, known, 3) do
            [] -> "list the values with describe_metrics and complete_selector"
            closest -> "did you mean #{Enum.join(closest, ", ")}?"
          end

        "there is no #{field} #{inspect(value)}, #{closest}"
      else
        _ -> nil
      end
    end)
  rescue
    _ -> nil
  end
end

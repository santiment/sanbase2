defmodule Sanbase.MCP2.Tools.FetchMetrics do
  @moduledoc """
  The values of 1-50 series over time, with a summary of each one. A series is a metric
  plus a selector, usually an asset. Metrics and assets can be mixed in one call.

  from, to and interval are required. The window is [from, to) in UTC: `to` itself is not
  included, so 2026-11-01 to 2026-11-08 with interval 1d is 7 days.

  The summary has first, last, min, max, mean, median, stddev, z_score and percentile of
  the last value, and the change over the window. It uses only complete buckets. To compare
  with a longer history use describe_metrics with asset. For names use search_metrics and
  search_assets.
  """

  use Anubis.Server.Component, type: :tool

  alias Sanbase.MCP2.Catalog.MetricIndex
  alias Sanbase.MCP2.Csv
  alias Sanbase.MCP2.Error
  alias Sanbase.MCP2.Number
  alias Sanbase.MCP2.Query.Budget
  alias Sanbase.MCP2.Query.Engine
  alias Sanbase.MCP2.Query.Interval
  alias Sanbase.MCP2.Query.Names
  alias Sanbase.MCP2.Query.Series
  alias Sanbase.MCP2.Query.Summary
  alias Sanbase.MCP2.Response
  alias Sanbase.MCP2.TimeWindow

  @tool "fetch_metrics"
  @series_columns ~w(id metric selector unit agg interval status observed_from observed_to points incomplete_from reason)
  @statistics ~w(min max mean median stddev z_score percentile change)a
  @summary_columns ~w(id first last last_at) ++
                     Enum.map(@statistics, &to_string/1) ++ ["change_unit"]

  def name(), do: @tool

  @impl true
  def annotations() do
    %{
      "title" => "Fetch Metrics",
      "readOnlyHint" => true,
      "idempotentHint" => true,
      "destructiveHint" => false,
      "openWorldHint" => false
    }
  end

  schema do
    embeds_many :series,
      required: true,
      description:
        "What to fetch. Example: " <>
          ~s([{"metric": "price_usd", "selector": {"assets": ["bitcoin", "ethereum"]}}, ) <>
          ~s({"metric": "exchange_inflow_per_exchange", "selector": {"asset": "ethereum", "owner": "binance"}}]) do
      field(:metric, :string, required: true, description: "Metric name. Example: mvrv_usd")

      embeds_one :selector,
        required: true,
        description:
          "What the metric is about. describe_metrics lists the selectors a metric accepts" do
        field(:asset, :string, description: "Asset slug. Example: bitcoin")
        field(:assets, {:list, :string}, description: "Several assets, one series for each")
        field(:watchlist, :string, description: "Watchlist id or slug, one series per asset")

        field(:market_segments, {:list, :string},
          description: "Assets that are in any of these segments, one series per asset"
        )

        field(:ecosystem, :string,
          description: "Ecosystem name. One series per asset, or one for ecosystem_* metrics"
        )

        field(:text, :string,
          description:
            "Word or phrase, for social metrics such as social_volume_total. Example: etf approval"
        )

        field(:source, :string, description: "Social source, for social_active_users")
        field(:owner, :string, description: "Label owner. Example: binance")
        field(:label, :string, description: "Label. Example: centralized_exchange")
        field(:label_fqn, :string, description: "Full label name")
        field(:address, :string, description: "Blockchain address, for historical_balance")
        field(:contract_address, :string, description: "Contract address")
        field(:holders_count, :integer, description: "Number of top holders")
        field(:blockchain, :string, description: "Blockchain of the label")
      end

      field(:aggregation, :enum,
        type: :string,
        values: Enum.map(Names.aggregations(), &to_string/1),
        description: "How the values in a bucket are combined. Default: the one of the metric"
      )

      field(:id, :string, description: "Column name in the result. Default: s1, s2, ...")
    end

    field(:from, :string,
      required: true,
      description:
        "Start, included. ISO 8601 UTC or utc_now-<duration>. Example: 2026-01-01 or utc_now-30d"
    )

    field(:to, :string,
      required: true,
      description: "End, not included. Same formats as from. Example: 2026-02-01 or utc_now"
    )

    field(:interval, :string,
      required: true,
      description:
        "Bucket length: 5m, 15m, 1h, 4h, 1d, 7d, or a calendar unit: toMonday, " <>
          "toStartOfMonth, toStartOfQuarter, toStartOfYear"
    )

    field(:include, {:list, {:enum, ["summary", "series"]}},
      description:
        "Parts of the result. [\"summary\"] leaves out the values and allows longer windows. Default: both"
    )

    field(:max_points, :integer,
      description: "Most values to return over all series, 100-3000. Default: 1000 or 2000"
    )
  end

  @impl true
  def execute(params, frame) do
    params = Map.reject(params, fn {_key, value} -> value in [nil, "", []] end)
    user = frame.assigns.current_user
    entries = MetricIndex.visible_entries(user.metric_access_level)

    with {:ok, {from, to}} <- TimeWindow.parse(params[:from], params[:to]),
         {:ok, interval} <- Interval.parse(params[:interval]),
         {:ok, series, notes} <- Series.expand(params[:series] || [], entries, user.id),
         call = %{
           tool: @tool,
           arguments: params,
           series: series,
           from: from,
           to: to,
           interval: interval,
           max_points: params[:max_points],
           points?: "series" in include(params)
         },
         :ok <- Budget.validate(call),
         results = Engine.run(series, from, to, interval),
         :ok <- validate_served(results, call) do
      Response.ok(render(results, call, include(params), notes), frame)
    else
      {:error, %Error{} = error} -> Response.error(error, frame)
    end
  end

  defp include(params), do: params[:include] || ["summary", "series"]

  # No values in the window is an answer, the other statuses are not
  defp validate_served(results, call) do
    if Enum.any?(results, &(&1.status in [:observed, :no_data])),
      do: :ok,
      else: {:error, not_served(Enum.uniq(Enum.map(results, & &1.status)), results, call)}
  end

  defp not_served([:interval_too_small], results, call),
    do: Budget.interval_too_small(call, reasons(results))

  defp not_served(statuses, results, _call) do
    message = "none of the series could be fetched."

    cond do
      :failed_retryable in statuses -> Error.transient(:upstream_error, message, reasons(results))
      statuses == [:unsupported] -> Error.permanent(:unsupported, message, reasons(results))
      true -> Error.permanent(:invalid_argument, message, reasons(results))
    end
  end

  defp reasons(results) do
    for %{series: series} = result <- results do
      "- #{series.id} #{series.metric} #{Series.format_selector(series.selector)}: #{result.reason}"
    end
  end

  # Rendering

  defp render(results, call, include, notes) do
    points = results |> Enum.map(&length(&1.points)) |> Enum.sum()

    summaries =
      Map.new(results, fn %{series: series} = result ->
        {series.id, Summary.compute(result.complete_points, series.entry.description.change_mode)}
      end)

    Response.render(
      [
        @tool,
        "[#{TimeWindow.format_minute(call.from)}, #{TimeWindow.format_minute(call.to)}) UTC",
        "interval #{call.interval}",
        "#{length(results)} series",
        "#{points} points"
      ],
      [
        ["## series" | Csv.lines(@series_columns, Enum.map(results, &series_row(&1, call)))],
        if("summary" in include, do: render_summary(results, summaries, call), else: []),
        if("series" in include, do: render_data(results, call), else: [])
      ],
      notes ++ data_notes(results, summaries, include)
    )
  end

  defp series_row(%{series: series, points: points} = result, call) do
    [
      series.id,
      series.metric,
      Series.format_selector(series.selector),
      if(series.aggregation == :count,
        do: "number of values",
        else: series.entry.description.unit
      ),
      series.aggregation,
      call.interval,
      result.status,
      format_time(List.first(points), call),
      format_time(List.last(points), call),
      length(points),
      result.incomplete_from && Interval.format(result.incomplete_from, call.interval),
      result.reason
    ]
  end

  defp format_time(nil, _call), do: nil
  defp format_time(%{datetime: datetime}, call), do: Interval.format(datetime, call.interval)

  defp render_summary(results, summaries, call) do
    rows =
      for %{series: %{id: id}} <- results, summary = summaries[id] do
        [
          id,
          Number.significant(summary.first),
          Number.significant(summary.last),
          Interval.format(summary.last_at, call.interval)
        ] ++
          Enum.map(@statistics, fn statistic ->
            value = Map.fetch!(summary, statistic)
            value && Number.significant(value)
          end) ++ [summary.change_unit]
      end

    if rows == [], do: [], else: ["## summary" | Csv.lines(@summary_columns, rows)]
  end

  defp render_data(results, call) do
    observed = Enum.filter(results, &(&1.points != []))
    values = Enum.map(observed, fn result -> Map.new(result.points, &{&1.datetime, &1.value}) end)

    rows =
      values
      |> Enum.flat_map(&Map.keys/1)
      |> Enum.uniq()
      |> Enum.sort(DateTime)
      |> Enum.map(fn datetime ->
        [
          Interval.format(datetime, call.interval)
          | Enum.map(values, fn by_time ->
              value = by_time[datetime]
              value && Number.significant(value)
            end)
        ]
      end)

    if rows == [],
      do: [],
      else: ["## data" | Csv.lines(["time" | Enum.map(observed, & &1.series.id)], rows)]
  end

  defp data_notes(results, summaries, include) do
    summary? = "summary" in include
    clipped = Enum.filter(results, & &1.clipped_start)
    incomplete = Enum.filter(results, & &1.incomplete_from)
    social? = Enum.any?(incomplete, &Engine.social?(&1.series.metric))
    observed = Enum.filter(results, &(&1.status == :observed))

    [
      if(clipped != [],
        do:
          "the first bucket of #{ids(clipped)} starts before from and has only a part of its values" <>
            if(summary?, do: ". It is not in the summary", else: "")
      ),
      if(incomplete != [],
        do:
          "values from incomplete_from on are not final" <>
            if(summary?, do: " and are not in the summary", else: "")
      ),
      if(social?,
        do:
          "social data of the last 2 hours is still arriving and can be revised for up to 12 hours"
      )
    ] ++ if(summary?, do: undefined_notes(observed, summaries), else: [])
  end

  defp undefined_notes(observed, summaries) do
    {without_summary, with_summary} =
      Enum.split_with(observed, &is_nil(summaries[&1.series.id]))

    undefined =
      with_summary
      |> Enum.group_by(&summaries[&1.series.id].undefined)
      |> Map.delete(nil)
      |> Enum.map(fn {reason, results} -> "change of #{ids(results)} is undefined: #{reason}" end)

    [
      if(without_summary != [],
        do: "#{ids(without_summary)} has no summary: there is no complete bucket"
      )
      | undefined
    ]
  end

  defp ids(results), do: Enum.map_join(results, ", ", & &1.series.id)
end

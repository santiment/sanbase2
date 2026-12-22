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

  import Sanbase.MCP2.Tools.SeriesField

  alias Sanbase.MCP2.Catalog.MetricIndex
  alias Sanbase.MCP2.Error
  alias Sanbase.MCP2.Query.Budget
  alias Sanbase.MCP2.Query.Engine
  alias Sanbase.MCP2.Query.Interval
  alias Sanbase.MCP2.Query.Report
  alias Sanbase.MCP2.Query.Series
  alias Sanbase.MCP2.Response
  alias Sanbase.MCP2.TimeWindow

  @tool "fetch_metrics"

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
    series_field(
      "What to fetch. Example: " <>
        ~s([{"metric": "price_usd", "selector": {"assets": ["bitcoin", "ethereum"]}}, ) <>
        ~s({"metric": "exchange_inflow_per_exchange", "selector": {"asset": "ethereum", "owner": "binance"}}])
    )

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
         :ok <- Report.validate_served(results, call) do
      Response.ok(render(results, call, include(params), notes), frame)
    else
      {:error, %Error{} = error} -> Response.error(error, frame)
    end
  end

  defp include(params), do: params[:include] || ["summary", "series"]

  defp render(results, call, include, notes) do
    summaries = if "summary" in include, do: Report.summaries(results)

    Response.render(
      Report.header(results, call),
      [
        Report.series(results, call),
        if(summaries, do: Report.summary(results, summaries, call), else: []),
        if("series" in include, do: Report.data(results, call), else: [])
      ],
      notes ++ Report.notes(results, summaries)
    )
  end
end

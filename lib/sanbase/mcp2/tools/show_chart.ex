defmodule Sanbase.MCP2.Tools.ShowChart do
  @moduledoc """
  Draw an interactive chart of 1-6 series for the user. Use it when they ask to see, plot or
  chart something. The arguments are the same as in fetch_metrics, and so are the numbers.

  The metric price_ohlc draws the price of an asset as candles. Other metrics are lines, or
  bars when they are totals per interval, such as volumes and flows.

  You get a summary of every series, not the values. To analyse values use fetch_metrics.
  """

  use Anubis.Server.Component, type: :tool

  import Sanbase.MCP2.Tools.SeriesField

  alias Sanbase.MCP2.Catalog.AssetIndex
  alias Sanbase.MCP2.Catalog.MetricIndex
  alias Sanbase.MCP2.Error
  alias Sanbase.MCP2.Query.Budget
  alias Sanbase.MCP2.Query.Engine
  alias Sanbase.MCP2.Query.Interval
  alias Sanbase.MCP2.Query.Report
  alias Sanbase.MCP2.Query.Series
  alias Sanbase.MCP2.Response
  alias Sanbase.MCP2.TimeWindow
  alias Sanbase.MCP2.Widgets
  alias Sanbase.Price

  require Logger, warn: false

  @tool "show_chart"
  @candles "price_ohlc"
  @price "price_usd"
  @max_series 6
  @max_points 3_000
  @candles_timeout 30_000
  @colors ~w(#26a69a #5275ff #ffad4d #d64dff #ff5b5b #8ca3b8)

  def name(), do: @tool

  @impl true
  def annotations() do
    %{
      "title" => "Show Chart",
      "readOnlyHint" => true,
      "idempotentHint" => true,
      "destructiveHint" => false,
      "openWorldHint" => false
    }
  end

  @impl true
  def meta(), do: %{"ui" => %{"resourceUri" => Sanbase.MCP.ChartUI.current_uri()}}

  schema do
    series_field(
      "What to draw, at most 6 series. Example: " <>
        ~s([{"metric": "price_ohlc", "selector": {"asset": "bitcoin"}}, ) <>
        ~s({"metric": "social_volume_total", "selector": {"asset": "bitcoin"}}])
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
        "Length of a bar or candle: 5m, 15m, 1h, 4h, 1d, 7d, or a calendar unit: toMonday, " <>
          "toStartOfMonth. 50-200 of them are easy to read"
    )
  end

  @impl true
  def execute(params, frame) do
    params = Map.reject(params, fn {_key, value} -> value in [nil, "", []] end)
    user = frame.assigns.current_user
    entries = MetricIndex.visible_entries(user.metric_access_level)
    {candle_specs, specs} = price_specs(params[:series] || [])

    with {:ok, {from, to}} <- TimeWindow.parse(params[:from], params[:to]),
         {:ok, interval} <- Interval.parse(params[:interval]),
         {:ok, series, notes} <- Series.expand(specs, entries, user.id),
         :ok <- validate_count(series),
         {:ok, candle_assets} <- candle_assets(candle_specs, entries, user.id),
         call = %{
           tool: @tool,
           arguments: params,
           series: series,
           from: from,
           to: to,
           interval: interval,
           max_points: @max_points,
           points?: true
         },
         :ok <- Budget.validate(call),
         results = Engine.run(series, from, to, interval),
         :ok <- Report.validate_served(results, call) do
      candles = candles(results, candle_assets, call)
      summaries = Report.summaries(results)
      text = render(results, summaries, call, notes ++ candle_notes(candles), frame)
      Response.with_widget(text, widget(results, summaries, candles, call), frame)
    else
      {:error, %Error{} = error} -> Response.error(error, frame)
    end
  end

  defp validate_count(series) when length(series) <= @max_series, do: :ok

  defp validate_count(series) do
    {:error,
     Error.permanent(
       :over_budget,
       "a chart can have at most #{@max_series} series, got #{length(series)}.",
       ["Draw a part of them, or use fetch_metrics for all."]
     )}
  end

  # Candles are the price drawn in another way. The series itself is the price, so that its
  # summary is the one of fetch_metrics.
  defp price_specs(specs) do
    candles = Enum.filter(specs, &candles?/1)

    {Enum.map(candles, &to_price/1),
     Enum.map(specs, &if(candles?(&1), do: to_price(&1), else: &1))}
  end

  defp candles?(spec),
    do: is_binary(spec[:metric]) and String.downcase(String.trim(spec.metric)) == @candles

  defp to_price(spec), do: %{spec | metric: @price}

  defp candle_assets([], _entries, _user_id), do: {:ok, []}

  defp candle_assets(specs, entries, user_id) do
    with {:ok, series, _notes} <- Series.expand(specs, entries, user_id),
         do: {:ok, Enum.map(series, & &1.selector[:asset])}
  end

  # By series id: the candles, or nil when there are none and the price is drawn as a line
  defp candles(results, assets, call) do
    ids_and_assets =
      for %{status: :observed, series: %{metric: @price, selector: %{asset: asset}} = series} <-
            results,
          asset in assets,
          do: {series.id, asset}

    ids_and_assets
    |> Sanbase.Parallel.map(fn {id, asset} -> {id, load_candles(asset, call)} end,
      ordered: true,
      max_concurrency: @max_series,
      timeout: @candles_timeout,
      on_timeout: :kill_task,
      request_context: Sanbase.RequestContext.current()
    )
    |> Enum.zip_with(ids_and_assets, fn
      {id, candles}, {id, _asset} -> {id, candles}
      _killed, {id, _asset} -> {id, nil}
    end)
    |> Map.new()
  end

  defp load_candles(asset, call) do
    case Price.timeseries_ohlc_data(asset, call.from, call.to, call.interval) do
      {:ok, [_ | _] = candles} ->
        for candle <- candles, is_number(candle.close_price_usd) do
          %{
            time: DateTime.to_unix(candle.datetime),
            open: candle.open_price_usd,
            high: candle.high_price_usd,
            low: candle.low_price_usd,
            close: candle.close_price_usd
          }
        end

      {:ok, []} ->
        nil

      {:error, error} ->
        Logger.warning("[MCP2] No candles for #{asset}: #{inspect(error)}")
        nil
    end
  end

  defp candle_notes(candles) do
    case for({id, nil} <- candles, do: id) do
      [] -> []
      ids -> ["no candles for #{ids |> Enum.sort() |> Enum.join(", ")}, the price is a line"]
    end
  end

  # Text

  defp render(results, summaries, call, notes, frame) do
    shown =
      if Widgets.supported?(frame),
        do: "The chart is sent to the client, which shows it to the user.",
        else:
          "This client cannot show charts, so the user sees none. Answer with the summary, " <>
            "fetch_metrics has the values."

    Response.render(
      Report.header(results, call),
      [
        shown,
        Report.series(results, call),
        Report.summary(results, summaries, call)
      ],
      notes ++ Report.notes(results, summaries)
    )
  end

  # Widget, see `priv/mcp_widgets/chart.html`

  defp widget(results, summaries, candles, call) do
    observed = Enum.filter(results, &(&1.status == :observed))
    [primary, overlay] = Enum.map(0..1, &headline(Enum.at(observed, &1), summaries))

    %{
      # It is the title and the asset of the link to Santiment Charts
      slug: Enum.find_value(observed, "chart", &chart_subject(&1.series)),
      range: "#{TimeWindow.format(call.from)} – #{TimeWindow.format(call.to)}",
      interval: call.interval,
      period_start: DateTime.to_iso8601(call.from),
      period_end: DateTime.to_iso8601(call.to),
      summary: %{primary: primary, overlay: overlay},
      series:
        observed
        |> Enum.zip(@colors)
        |> Enum.with_index(fn {result, color}, index ->
          widget_series(result, candles[result.series.id], color, min(index, 1))
        end)
    }
  end

  defp widget_series(%{series: series} = result, candles, color, pane) do
    %{
      id: series.id,
      name: series.metric,
      label: label(series),
      style: style(series, candles),
      color: color,
      pane: pane,
      unit: unit(series),
      data:
        candles ||
          Enum.map(result.points, &%{time: DateTime.to_unix(&1.datetime), value: &1.value})
    }
  end

  defp style(_series, [_ | _]), do: "candles"
  defp style(%{aggregation: :sum}, _candles), do: "histogram"
  defp style(_series, _candles), do: "line"

  defp headline(nil, _summaries), do: nil

  defp headline(%{series: series}, summaries) do
    summary = summaries[series.id]

    %{
      label: label(series),
      unit: unit(series),
      current: summary && summary.last,
      # The widget can only show a percentage
      change_pct: if(summary && summary.change_unit == "pct", do: summary.change, else: 0.0)
    }
  end

  defp chart_subject(series), do: series.selector[:asset] || series.selector[:text]

  # The widget does not say which asset a line is for
  defp label(%{selector: %{asset: slug} = selector} = series) do
    rest = Map.delete(selector, :asset)
    ticker = (AssetIndex.get(slug) || %{})[:ticker] || slug

    Enum.join(
      [ticker, series.metric | if(rest == %{}, do: [], else: [Series.format_selector(rest)])],
      " "
    )
  end

  defp label(series), do: "#{series.metric} #{Series.format_selector(series.selector)}"

  # The units that the widget formats
  defp unit(series) do
    unit = String.downcase(series.entry.description.unit || "")

    cond do
      series.aggregation == :count -> ""
      unit == "usd" -> "usd"
      String.starts_with?(unit, ["percent", "%", "pct"]) -> "percent"
      true -> ""
    end
  end
end

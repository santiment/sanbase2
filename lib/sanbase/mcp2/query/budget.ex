defmodule Sanbase.MCP2.Query.Budget do
  @moduledoc """
  Limits how many points a call can return and suggests calls that fit.

  Nothing is cut or made coarser for the caller. The call fails before anything is fetched,
  with at most two calls that can be copied as they are.
  """

  alias Sanbase.MCP2.Error
  alias Sanbase.MCP2.Query.Engine
  alias Sanbase.MCP2.Query.Interval
  alias Sanbase.MCP2.Query.Names
  alias Sanbase.MCP2.Query.Series

  @points_range 100..3_000
  @default_points 2_000
  @default_points_per_series 1_000
  @max_scanned_buckets 10_000
  @ladder ~w(5m 15m 1h 4h 1d 7d toStartOfMonth)
  @bulk "For more data use the Santiment API: getMetric with timeseriesData."

  @type call :: %{
          tool: String.t(),
          # The arguments as they came
          arguments: map(),
          series: [Series.t()],
          from: DateTime.t(),
          to: DateTime.t(),
          interval: Interval.t(),
          max_points: pos_integer() | nil,
          # Whether the points are returned, and not only a summary of them
          points?: boolean()
        }

  @spec validate(call()) :: :ok | {:error, Error.t()}
  def validate(%{max_points: max}) when is_integer(max) and max not in @points_range do
    message =
      "max_points must be between #{@points_range.first} and #{@points_range.last}, got #{max}."

    {:error, Error.permanent(:invalid_argument, message)}
  end

  def validate(call) do
    # A series that cannot be fetched with this interval uses no points
    count = Enum.count(call.series, &is_nil(Engine.problem(&1, call.interval)))
    buckets = Interval.count(call.from, call.to, call.interval)
    limit = bucket_limit(call, count)

    if count == 0 or buckets <= limit,
      do: :ok,
      else: {:error, over_budget(call, count, buckets, limit)}
  end

  @doc "The error when no series can be fetched because the interval is too small."
  @spec interval_too_small(call(), [String.t()]) :: Error.t()
  def interval_too_small(call, reasons) do
    interval =
      call.series
      |> Enum.map(& &1.entry.min_interval)
      |> Enum.max_by(&Interval.seconds/1)

    suggestions =
      [
        fits?(call, interval) && {"the smallest interval that works", %{interval: interval}},
        intraday_suggestion(call)
      ]

    Error.permanent(
      :interval_too_small,
      "no series has values every #{call.interval}.",
      reasons ++ next(call, suggestions)
    )
  end

  defp intraday_suggestion(call) do
    works? = fn %{intraday: intraday} ->
      intraday != nil and
        Interval.seconds(intraday.min_interval) <= Interval.seconds(call.interval)
    end

    if Enum.all?(call.series, works?) and fits?(call, call.interval, length(call.series)) do
      variants = Map.new(call.series, &{&1.metric, &1.intraday.metric})

      specs =
        Enum.map(call.arguments.series, fn spec ->
          %{
            spec
            | metric:
                Map.fetch!(variants, Names.canonical_metric(spec.metric, Map.keys(variants)))
          }
        end)

      {"the intraday variant", %{series: specs}}
    end
  end

  # Buckets per series
  defp bucket_limit(%{points?: false}, _count), do: @max_scanned_buckets
  defp bucket_limit(_call, 0), do: @max_scanned_buckets
  defp bucket_limit(call, count), do: div(max_points(call), count)

  defp max_points(call),
    do: call.max_points || min(@default_points, @default_points_per_series * length(call.series))

  defp fits?(call, interval, count \\ nil) do
    count =
      count || Enum.count(call.series, &is_nil(Engine.problem(&1, interval)))

    Interval.count(call.from, call.to, interval) <= bucket_limit(call, count)
  end

  defp over_budget(call, count, buckets, limit) do
    points = count * buckets

    message =
      if call.points?,
        do:
          "requested #{number(points)} points (#{count} series × #{number(buckets)} buckets) > " <>
            "max_points #{number(max_points(call))}.",
        else:
          "requested #{number(buckets)} buckets per series, a summary can have at most " <>
            "#{number(@max_scanned_buckets)}."

    raise_limit =
      if call.points? and points <= @points_range.last,
        do: {"raise max_points → #{number(points)} points", %{max_points: points}}

    coarser = coarser(call)

    summary =
      if call.tool == "fetch_metrics" and call.points? and is_nil(raise_limit) and is_nil(coarser) and
           buckets <= @max_scanned_buckets,
         do: {"only the summary of the whole window", %{include: ["summary"]}}

    suggestions = [raise_limit, coarser, shorter(call, count, limit), summary]
    bulk = if is_nil(raise_limit) and is_nil(coarser), do: [@bulk], else: []

    Error.permanent(:over_budget, message, next(call, suggestions) ++ bulk)
  end

  # The smallest interval that fits the whole window and works for every series
  defp coarser(call) do
    seconds = Interval.seconds(call.interval)

    interval =
      Enum.find(@ladder, fn interval ->
        Interval.seconds(interval) > seconds and
          Enum.all?(call.series, &is_nil(Engine.problem(&1, interval))) and fits?(call, interval)
      end)

    if interval do
      buckets = Interval.count(call.from, call.to, interval)

      {"interval=\"#{interval}\"#{size(call, length(call.series), buckets)}",
       %{interval: interval}}
    end
  end

  defp shorter(call, count, limit) when limit > 0 do
    from =
      call.to |> Interval.last_bucket(call.interval) |> Interval.shift(1 - limit, call.interval)

    {"keep #{call.interval}, shorter window#{size(call, count, limit)}", %{from: from}}
  end

  defp shorter(_call, _count, _limit), do: nil

  defp size(%{points?: true}, count, buckets), do: " → #{number(count * buckets)} points"
  defp size(_call, _count, buckets), do: " → #{number(buckets)} buckets per series"

  defp next(call, suggestions) do
    suggestions
    |> Enum.filter(&is_tuple/1)
    |> Enum.take(2)
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {{title, changes}, index} ->
      ["#{index}. #{title}", "   " <> render_call(call, changes)]
    end)
    |> case do
      [] -> []
      lines -> ["## next (each call fits; arguments copy as-is)" | lines]
    end
  end

  defp render_call(call, changes) do
    arguments =
      call.arguments
      |> Map.merge(%{from: call.from, to: call.to, interval: call.interval})
      |> Map.merge(changes)

    rendered =
      for name <- ~w(series from to interval include max_points)a,
          value = arguments[name],
          do: "#{name}=#{render_value(value)}"

    "#{call.tool}(#{Enum.join(rendered, ", ")})"
  end

  defp render_value(%DateTime{} = datetime), do: inspect(DateTime.to_iso8601(datetime))
  defp render_value(value), do: Jason.encode!(value)

  defp number(value) do
    value |> Integer.to_string() |> String.replace(~r/\B(?=(\d{3})+$)/, ",")
  end
end

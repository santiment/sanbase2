defmodule Sanbase.MCP2.Query.Report do
  @moduledoc """
  Prints the results of `Sanbase.MCP2.Query.Engine`. The tools share it, so the same series
  has the same numbers and the same warnings everywhere.
  """

  alias Sanbase.MCP2.Csv
  alias Sanbase.MCP2.Error
  alias Sanbase.MCP2.Number
  alias Sanbase.MCP2.Query.Budget
  alias Sanbase.MCP2.Query.Engine
  alias Sanbase.MCP2.Query.Interval
  alias Sanbase.MCP2.Query.Series
  alias Sanbase.MCP2.Query.Summary
  alias Sanbase.MCP2.TimeWindow

  @series_columns ~w(id metric selector unit agg interval status observed_from observed_to points incomplete_from reason)
  @statistics ~w(min max mean median stddev z_score percentile change)a
  @summary_columns ~w(id first last last_at) ++
                     Enum.map(@statistics, &to_string/1) ++ ["change_unit"]

  @type summaries :: %{String.t() => map() | nil}

  @doc "No values in the window is an answer, the other statuses are not."
  @spec validate_served([Engine.result()], Budget.call()) :: :ok | {:error, Error.t()}
  def validate_served(results, call) do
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

  @spec header([Engine.result()], Budget.call()) :: [String.t()]
  def header(results, call) do
    points = results |> Enum.map(&length(&1.points)) |> Enum.sum()

    [
      call.tool,
      "[#{TimeWindow.format_minute(call.from)}, #{TimeWindow.format_minute(call.to)}) UTC",
      "interval #{call.interval}",
      "#{length(results)} series",
      "#{points} points"
    ]
  end

  @doc "The statistics by series id, nil for a series without complete buckets."
  @spec summaries([Engine.result()]) :: summaries()
  def summaries(results) do
    Map.new(results, fn %{series: series} = result ->
      {series.id, Summary.compute(result.complete_points, series.entry.description.change_mode)}
    end)
  end

  @doc "The table with what was fetched and its status."
  @spec series([Engine.result()], Budget.call()) :: [String.t()]
  def series(results, call),
    do: ["## series" | Csv.lines(@series_columns, Enum.map(results, &series_row(&1, call)))]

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

  @doc "The table with the statistics of every series that has complete buckets."
  @spec summary([Engine.result()], summaries(), Budget.call()) :: [String.t()]
  def summary(results, summaries, call) do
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

  @doc "The table with the values, one column per series."
  @spec data([Engine.result()], Budget.call()) :: [String.t()]
  def data(results, call) do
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

  @doc "What limits the values. Without summaries the notes do not mention them."
  @spec notes([Engine.result()], summaries() | nil) :: [String.t() | nil]
  def notes(results, summaries) do
    summary? = summaries != nil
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

defmodule Sanbase.MCP2.Query.Summary do
  @moduledoc """
  The statistics of one series over the complete buckets of the window.

  The change is computed here and not with `Sanbase.Math.percent_change/2`, which returns
  0 when the first value is zero or negative. Here such a change is undefined: there is no
  value, and `undefined` says why.
  """

  @type t :: %{
          first: number(),
          last: number(),
          last_at: DateTime.t(),
          min: number(),
          max: number(),
          mean: float(),
          median: number(),
          stddev: float(),
          z_score: float() | nil,
          percentile: float(),
          change: number() | nil,
          change_unit: String.t(),
          undefined: String.t() | nil
        }

  @doc "nil when there are no points. The points are sorted by time."
  @spec compute([%{datetime: DateTime.t(), value: number()}], :percent | :difference) ::
          t() | nil
  def compute([], _change_mode), do: nil

  def compute(points, change_mode) do
    values = Enum.map(points, & &1.value)
    count = length(values)
    first = hd(values)
    %{value: last, datetime: last_at} = List.last(points)
    {min, max} = Enum.min_max(values)
    mean = Enum.sum(values) / count
    stddev = :math.sqrt(Enum.sum_by(values, &((&1 - mean) * (&1 - mean))) / count)
    {change, undefined} = change(first, last, count, change_mode)

    %{
      first: first,
      last: last,
      last_at: last_at,
      min: min,
      max: max,
      mean: mean,
      median: median(values, count),
      stddev: stddev,
      # Equal values can have a tiny stddev because of the rounding of the mean
      z_score: if(min != max, do: (last - mean) / stddev),
      percentile: 100 * Enum.count(values, &(&1 <= last)) / count,
      change: change,
      change_unit: if(change_mode == :difference, do: "difference", else: "pct"),
      undefined: undefined
    }
  end

  defp change(_first, _last, 1, _mode), do: {nil, "there is only one complete bucket"}
  defp change(first, last, _count, :difference), do: {last - first, nil}

  defp change(first, last, _count, :percent) when first > 0,
    do: {100 * (last - first) / first, nil}

  defp change(_first, _last, _count, :percent), do: {nil, "the first value is not above zero"}

  defp median(values, count) do
    sorted = Enum.sort(values)
    middle = div(count, 2)

    if rem(count, 2) == 1,
      do: Enum.at(sorted, middle),
      else: (Enum.at(sorted, middle - 1) + Enum.at(sorted, middle)) / 2
  end
end

defmodule Sanbase.MCP2.Query.SummaryTest do
  use ExUnit.Case, async: true

  alias Sanbase.MCP2.Query.Summary

  defp points(values) do
    for {value, index} <- Enum.with_index(values),
        do: %{datetime: DateTime.add(~U[2026-11-01 00:00:00Z], index, :day), value: value}
  end

  test "the statistics of a series" do
    summary = Summary.compute(points([2, 4, 4, 4, 5, 5, 7, 9]), :percent)

    assert %{first: 2, last: 9, min: 2, max: 9, median: 4.5, percentile: 100.0} = summary
    assert summary.last_at == ~U[2026-11-08 00:00:00Z]
    assert summary.mean == 5.0
    # The population stddev, the sample one is 2.14
    assert summary.stddev == 2.0
    assert summary.z_score == 2.0
    assert summary.change == 350.0
    assert summary.change_unit == "pct"
  end

  test "the change of a metric that goes through zero is a difference" do
    assert %{change: -3, change_unit: "difference", undefined: nil} =
             Summary.compute(points([1, -2]), :difference)
  end

  test "a percentage of zero or of a negative value is undefined, and not 0" do
    for first <- [0, 0.0, -5] do
      assert %{change: nil, undefined: "the first value is not above zero"} =
               Summary.compute(points([first, 10]), :percent)
    end
  end

  test "one value and equal values have no z-score" do
    assert %{z_score: nil, change: nil, percentile: 100.0} =
             Summary.compute(points([3]), :percent)

    assert %{z_score: nil, change: +0.0} = Summary.compute(points([0.1, 0.1, 0.1]), :percent)
    assert Summary.compute([], :percent) == nil
  end
end

defmodule Sanbase.MCP2.Query.IntervalTest do
  use ExUnit.Case, async: true

  alias Sanbase.MCP2.Query.Interval

  doctest Interval

  test "only the intervals the metrics know are valid" do
    for interval <- ~w(5m 90s 1h 1d 7d toMonday toStartOfMonth),
        do: assert({:ok, ^interval} = Interval.parse(interval))

    for {interval, hint} <- [
          {nil, "interval is required"},
          {"1w", "Use 7d, or toMonday"},
          {"1mo", "Use toStartOfMonth"},
          {"tostartofmonth", "did you mean toStartOfMonth?"},
          {"0d", "is not an interval"},
          {"day", "is not an interval"}
        ] do
      assert {:error, %{code: :invalid_argument, message: message}} = Interval.parse(interval)
      assert message =~ hint
    end
  end

  test "shift is the inverse of count for every kind of interval" do
    to = ~U[2026-11-08 13:20:00Z]

    for interval <-
          ~w(5m 4h 1d 7d toMonday toStartOfWeek toStartOfMonth toStartOfQuarter toStartOfYear),
        buckets <- [1, 2, 13] do
      from = to |> Interval.last_bucket(interval) |> Interval.shift(1 - buckets, interval)
      assert Interval.bucket_start(from, interval) == from
      assert Interval.count(from, to, interval) == buckets
    end
  end
end

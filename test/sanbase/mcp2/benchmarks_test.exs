defmodule Sanbase.MCP2.BenchmarksTest do
  use Sanbase.DataCase, async: false

  alias Sanbase.MCP2.Catalog.Benchmarks

  @anchor ~U[2026-11-23 00:00:00Z]

  defp daily(values) do
    count = length(values)

    values
    |> Enum.with_index()
    |> Enum.map(fn {value, index} ->
      %{datetime: DateTime.add(@anchor, index - count, :day), value: value}
    end)
  end

  test "the anchor is the last UTC Monday, all week long" do
    assert Benchmarks.anchor(~D[2026-11-23]) == ~D[2026-11-23]
    assert Benchmarks.anchor(~D[2026-11-29]) == ~D[2026-11-23]
    assert Benchmarks.anchor(~D[2026-11-30]) == ~D[2026-11-30]
  end

  test "statistics of a known series" do
    # 0..100, so every quantile is known
    [row_90d, all_time] = 0..100 |> Enum.to_list() |> daily() |> Benchmarks.rows(@anchor)

    assert %{horizon: "all_time", days: 101, min: +0.0, max: 100.0, median: 50.0, mean: 50.0} =
             all_time

    assert %{p10: 10.0, p25: 25.0, p75: 75.0, p90: 90.0} = all_time
    # sqrt((101² - 1) / 12) = 29.1547
    assert all_time.stddev == 29.15
    # The last 90 values are 11..100
    assert %{horizon: "90d", days: 90, min: 11.0, max: 100.0} = row_90d
  end

  test "numbers are rounded to 4 significant digits" do
    [row] = 123_456.0 |> List.duplicate(14) |> daily() |> Benchmarks.rows(@anchor)
    assert row.median == 123_500.0

    [row] = -0.000123456 |> List.duplicate(14) |> daily() |> Benchmarks.rows(@anchor)
    assert row.median == -0.0001235
  end

  test "values from the anchor on are left out" do
    data = daily(List.duplicate(1, 20)) ++ [%{datetime: @anchor, value: 1_000}]
    assert [%{days: 20, max: 1.0}] = Benchmarks.rows(data, @anchor)
  end

  test "horizons longer than the history and those with under 14 values are left out" do
    horizons = fn values ->
      values |> daily() |> Benchmarks.rows(@anchor) |> Enum.map(& &1.horizon)
    end

    assert horizons.(List.duplicate(1, 13)) == []
    assert horizons.(List.duplicate(1, 14)) == ["all_time"]
    assert horizons.(List.duplicate(1, 400)) == ["90d", "1y", "all_time"]
    assert horizons.(List.duplicate(1, 1095)) == ["90d", "1y", "3y", "all_time"]
    assert horizons.(List.duplicate(nil, 100)) == []
  end

  test "one query of at most 10 years that ends on the anchor, cached" do
    test_pid = self()
    to = DateTime.new!(Benchmarks.anchor(), ~T[00:00:00])
    from = DateTime.add(to, -3650, :day)

    Mimic.stub(Sanbase.Metric, :first_datetime, fn _, _, _ -> {:ok, ~U[2009-01-03 00:00:00Z]} end)

    Mimic.stub(Sanbase.Metric, :timeseries_data, fn metric, selector, from, to, interval, _opts ->
      send(test_pid, {:query, metric, selector, from, to, interval})
      {:ok, for(day <- 1..20, do: %{datetime: DateTime.add(to, -day, :day), value: day})}
    end)

    assert {:ok, %{capped?: true, rows: [%{horizon: "all_time", days: 20}]}} =
             Benchmarks.get("mvrv_usd", "bitcoin")

    assert_received {:query, "mvrv_usd", %{slug: "bitcoin"}, ^from, ^to, "1d"}

    assert {:ok, _} = Benchmarks.get("mvrv_usd", "bitcoin")
    refute_received {:query, _, _, _, _, _}
  end

  test "an error is returned and not cached" do
    Mimic.stub(Sanbase.Metric, :first_datetime, fn _, _, _ -> {:error, "down"} end)
    assert {:error, "down"} = Benchmarks.get("mvrv_usd", "bitcoin")

    Mimic.stub(Sanbase.Metric, :first_datetime, fn _, _, _ -> {:ok, nil} end)
    Mimic.stub(Sanbase.Metric, :timeseries_data, fn _, _, _, _, _, _ -> {:ok, []} end)
    assert {:ok, %{rows: []}} = Benchmarks.get("mvrv_usd", "bitcoin")
  end
end

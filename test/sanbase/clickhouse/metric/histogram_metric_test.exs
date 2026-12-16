defmodule Sanbase.Clickhouse.MetricAdapter.HistogramMetricTest do
  use Sanbase.DataCase, async: true

  import Sanbase.Factory

  alias Sanbase.Clickhouse.MetricAdapter.HistogramMetric
  alias Sanbase.Clickhouse.MetricAdapter.HistogramSqlQuery

  test "staking pool valuations are returned as integers" do
    from = ~U[2026-11-01 00:00:00Z]
    to = ~U[2026-11-03 00:00:00Z]
    rows = [[DateTime.to_unix(from), [{"Lido", 120.0}, {"Coinbase", 0.0}]]]

    {:ok, [point]} =
      Sanbase.Mock.prepare_mock2(&Sanbase.ClickhouseRepo.query/3, {:ok, %{rows: rows}})
      |> Sanbase.Mock.run_with_mocks(fn ->
        HistogramMetric.histogram_data(
          "eth2_staking_pools_validators_count_over_time",
          %{slug: "ethereum"},
          from,
          to,
          "1d",
          10
        )
      end)

    assert point.value === [
             %{staking_pool: "Lido", valuation: 120},
             %{staking_pool: "Coinbase", valuation: 0}
           ]
  end

  for metric <- ["all_spent_coins_cost", "spent_coins_cost", "price_histogram"] do
    test "the #{metric} query has no AND without a condition after it" do
      query =
        HistogramSqlQuery.histogram_data_query(
          unquote(metric),
          "santiment",
          ~U[2026-11-01 00:00:00Z],
          ~U[2026-11-03 00:00:00Z],
          "1d",
          10
        )

      {:ok, %{sql: sql}} = Sanbase.Clickhouse.Query.get_sql_args(query)

      assert sql =~ "GROUP BY dt"
      refute sql =~ ~r/\bAND\s+GROUP BY\b/
    end
  end

  test "all_spent_coins_cost is split into buckets when from is not given" do
    project = insert(:random_project)
    to = ~U[2026-11-03 00:00:00Z]

    Mimic.stub(Sanbase.Metric, :aggregated_timeseries_data, fn "price_usd", _, from, ^to, _ ->
      assert %DateTime{} = from
      {:ok, %{project.slug => 2.0}}
    end)

    {:ok, buckets} =
      Sanbase.Mock.prepare_mock2(
        &Sanbase.ClickhouseRepo.query/3,
        {:ok, %{rows: [[1.0, 5.0], [3.0, 7.0]]}}
      )
      |> Sanbase.Mock.run_with_mocks(fn ->
        HistogramMetric.histogram_data(
          "all_spent_coins_cost",
          %{slug: project.slug},
          nil,
          to,
          "1d",
          3
        )
      end)

    assert buckets |> Enum.map(& &1.value) |> Enum.sum() == 12.0
  end
end

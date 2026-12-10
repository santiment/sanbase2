defmodule Sanbase.ContractMetric.LastDatetimeComputedAtTest do
  use Sanbase.DataCase, async: false

  alias Sanbase.ClickhouseRepo
  alias Sanbase.Clickhouse.MetricAdapter.HistogramMetric

  @contract "0x7c5a0ce9267ed19b22f8cae653f198e3e8daf098"

  test "a contract with no receipts has no data" do
    with_rows([[nil]], fn ->
      assert Sanbase.Contract.MetricAdapter.last_datetime_computed_at(
               "contract_transactions_count",
               %{contract_address: @contract},
               []
             ) == {:ok, nil}
    end)
  end

  test "a contract with receipts returns the datetime of the last one" do
    with_rows([[1_796_256_000]], fn ->
      assert Sanbase.Contract.MetricAdapter.last_datetime_computed_at(
               "contract_transactions_count",
               %{contract_address: @contract},
               []
             ) == {:ok, ~U[2026-12-03 00:00:00Z]}
    end)
  end

  test "age_distribution of an asset with no rows has no data" do
    with_rows([[nil]], fn ->
      assert HistogramMetric.last_datetime_computed_at("age_distribution", %{slug: "x"}) ==
               {:ok, nil}
    end)
  end

  test "age_distribution returns the datetime of the last row" do
    with_rows([[1_796_256_000]], fn ->
      assert HistogramMetric.last_datetime_computed_at("age_distribution", %{slug: "x"}) ==
               {:ok, ~U[2026-12-03 00:00:00Z]}
    end)
  end

  defp with_rows(rows, fun) do
    Sanbase.Mock.prepare_mock2(&ClickhouseRepo.query/3, {:ok, %{rows: rows}})
    |> Sanbase.Mock.run_with_mocks(fun)
  end
end

defmodule Sanbase.Hyperliquid.ApiAccess.UsageTest do
  use Sanbase.DataCase, async: true

  alias Sanbase.ClickhouseFake
  alias Sanbase.Hyperliquid.ApiAccess.Usage

  test "sums the calls of every query per user" do
    rows = [
      [1, "getHyperliquidLiquidations", 2, 5, 10, 1_797_000_000],
      [1, "getHyperliquidLiquidationHeatmap", 0, 1, 3, 1_797_100_000],
      [2, "getHyperliquidLiquidationsTimeseries", 0, 0, 4, 1_796_000_000]
    ]

    ClickhouseFake.with_stub(fn _sql, _args, _opts -> {:ok, %{rows: rows}} end, fn ->
      now = ~U[2026-12-21 00:00:00Z]

      assert {:ok, usage} = Usage.per_user(now)

      assert usage == %{
               1 => %{
                 calls_24h: 2,
                 calls_7d: 6,
                 calls_30d: 13,
                 last_call_at: DateTime.from_unix!(1_797_100_000),
                 calls_30d_by_query: %{
                   "getHyperliquidLiquidations" => 10,
                   "getHyperliquidLiquidationHeatmap" => 3
                 }
               },
               2 => %{
                 calls_24h: 0,
                 calls_7d: 0,
                 calls_30d: 4,
                 last_call_at: DateTime.from_unix!(1_796_000_000),
                 calls_30d_by_query: %{"getHyperliquidLiquidationsTimeseries" => 4}
               }
             }

      assert [%{args: args, sql: sql}] = ClickhouseFake.calls()
      assert args["now"] == DateTime.to_unix(now)
      assert length(args["queries"]) == 4
      assert sql =~ "api_call_data"
    end)
  end

  test "returns the error" do
    ClickhouseFake.with_stub(fn _sql, _args, _opts -> {:error, "boom"} end, fn ->
      assert {:error, _} = Usage.per_user()
    end)
  end
end

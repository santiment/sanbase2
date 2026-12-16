defmodule Sanbase.ActivityMatrixTest do
  use Sanbase.DataCase, async: false

  alias Sanbase.ActivityMatrix
  alias Sanbase.ClickhouseFake

  @date ~D[2026-11-17]
  @days Enum.map(6..0//-1, &Date.add(~D[2026-11-17], -&1))

  # Universe rows: slug, ticker, market cap rank, market cap, 1d, 7d, 30d, 90d
  # price change, daily price changes, asset_id
  defp universe_row(slug, rank, opts \\ []) do
    ticker = Keyword.get(opts, :ticker, String.upcase(slug))
    mcap = Keyword.get(opts, :mcap, 1.0e9 / rank)
    asset_id = Keyword.get(opts, :asset_id, rank * 10)

    [slug, ticker, rank, mcap, 0.01, -0.05, -0.2, 0.1, List.duplicate(0.01, 7), asset_id]
  end

  # One ranks row per day for each of the first `metrics_count` metrics
  defp ranks_rows(slug, metrics_count, rank_fn) do
    for metric <- Enum.take(ActivityMatrix.metrics(), metrics_count),
        {day, i} <- Enum.with_index(@days) do
      [slug, metric, day, 100.0 + i, 1.0 * i, rank_fn.(metric, i)]
    end
  end

  defp stub_clickhouse(universe, ranks) do
    ClickhouseFake.stub(stub_fun(universe, ranks))
  end

  defp stub_fun(universe, ranks) do
    fn sql, args, _opts ->
      cond do
        sql =~ "FROM daily_metrics_v2" ->
          send(self(), {:ranks_args, args})
          {:ok, %{rows: ranks}}

        sql =~ "FROM asset_prices_v3" ->
          {:ok, %{rows: universe}}
      end
    end
  end

  setup do
    universe = [
      universe_row("bitcoin", 1),
      universe_row("ethereum", 2),
      universe_row("tiny-data", 3),
      universe_row("santiment", 4)
    ]

    ranks =
      ranks_rows("bitcoin", 8, fn _metric, i -> i + 1 end) ++
        ranks_rows("ethereum", 6, fn _metric, _i -> 90 end) ++
        ranks_rows("tiny-data", 4, fn _metric, _i -> 2 end) ++
        ranks_rows("santiment", 5, fn
          "active_addresses", 6 -> nil
          _metric, _i -> 10
        end)

    stub_clickhouse(universe, ranks)
    :ok
  end

  describe "compute/2" do
    test "keeps assets with at least 5 ranked metrics on the matrix date" do
      {:ok, rows} = ActivityMatrix.compute(@date)

      # tiny-data has 4 metrics; santiment has 5 metrics but no rank for one of
      # them on the matrix date
      assert Enum.map(rows, & &1.slug) == ["bitcoin", "ethereum"]
    end

    test "builds 7-day series per metric, oldest day first" do
      {:ok, [bitcoin, ethereum]} = ActivityMatrix.compute(@date)

      assert bitcoin.ranks["active_addresses"] == [1, 2, 3, 4, 5, 6, 7]
      assert bitcoin.values["network_growth"] == [0.0, 1.0, 2.0, 3.0, 4.0, 5.0, 6.0]

      assert bitcoin.levels["whale_transactions"] == [
               100.0,
               101.0,
               102.0,
               103.0,
               104.0,
               105.0,
               106.0
             ]

      assert bitcoin.metrics_available == 8
      assert bitcoin.overall_rank == 7.0

      # ethereum has no data for the last two metrics
      assert ethereum.ranks["network_profit_loss"] == List.duplicate(nil, 7)
      assert ethereum.metrics_available == 6
      assert ethereum.overall_rank == 90.0
      assert ethereum.market_cap_rank == 2
      assert ethereum.price_change_7d == -0.05
    end

    test "limits the universe to the largest eligible assets" do
      {:ok, rows} = ActivityMatrix.compute(@date, universe_size: 1)
      assert Enum.map(rows, & &1.slug) == ["bitcoin"]

      {:ok, rows} = ActivityMatrix.compute(@date, min_metrics: 4)
      assert Enum.map(rows, & &1.slug) == ["bitcoin", "ethereum", "tiny-data", "santiment"]
    end

    test "ranks the assets the universe query returns" do
      {:ok, _} = ActivityMatrix.compute(@date)

      assert_received {:ranks_args, args}
      assert args["asset_ids"] == [10, 20, 30, 40]
      assert args["date"] == @date
    end

    test "keeps one copy of an asset listed on several chains" do
      universe = [
        universe_row("bitcoin", 1),
        universe_row("ethereum", 2, ticker: "ETH", mcap: 5.0e8),
        universe_row("arb-ethereum", 2, ticker: "ETH", mcap: 5.0e8, asset_id: 21),
        # Same ticker, other market cap: another asset
        universe_row("other-eth", 3, ticker: "ETH", mcap: 1.0e8)
      ]

      ranks =
        ranks_rows("bitcoin", 8, fn _metric, _i -> 1 end) ++
          ranks_rows("ethereum", 5, fn _metric, _i -> 1 end) ++
          ranks_rows("arb-ethereum", 7, fn _metric, _i -> 1 end) ++
          ranks_rows("other-eth", 6, fn _metric, _i -> 1 end)

      ClickhouseFake.with_stub(stub_fun(universe, ranks), fn ->
        {:ok, rows} = ActivityMatrix.compute(@date)

        # arb-ethereum has more ranked metrics than its copy
        assert Enum.map(rows, & &1.slug) == ["bitcoin", "arb-ethereum", "other-eth"]
        assert Enum.map(rows, & &1.ticker) == ["BITCOIN", "ETH", "ETH"]
      end)
    end

    test "returns an error when ClickHouse fails" do
      ClickhouseFake.with_stub(fn _, _, _ -> {:error, "boom"} end, fn ->
        assert {:error, _} = ActivityMatrix.compute(@date)
      end)
    end
  end

  describe "run/2 and export/1" do
    test "stores the matrix and exports it" do
      assert {:ok, 2} = ActivityMatrix.run(@date)

      assert ActivityMatrix.latest_date() == @date
      assert {:ok, export} = ActivityMatrix.export()

      assert export.date == @date
      assert export.days == @days
      assert export.metrics == ActivityMatrix.metrics()

      assert Map.keys(export.metric_descriptions) |> Enum.sort() ==
               Enum.sort(ActivityMatrix.metrics())

      [bitcoin, ethereum] = export.assets
      assert bitcoin.slug == "bitcoin"
      assert bitcoin.ranks["exchange_flow"] == [1, 2, 3, 4, 5, 6, 7]
      assert ethereum.ranks["network_profit_loss"] == List.duplicate(nil, 7)
      assert ethereum.daily_price_changes == List.duplicate(0.01, 7)

      # The export is plain data, ready to encode as JSON
      assert {:ok, _json} = Jason.encode(export)
    end

    test "running a date again replaces its rows" do
      {:ok, 2} = ActivityMatrix.run(@date)
      {:ok, 1} = ActivityMatrix.run(@date, universe_size: 1)

      assert ActivityMatrix.list(@date) |> Enum.map(& &1.slug) == ["bitcoin"]
    end

    test "export of a date without a stored matrix is an error" do
      assert {:error, _} = ActivityMatrix.export()
      assert {:error, _} = ActivityMatrix.export(@date)
    end
  end

  describe "SQL" do
    test "the queries render their parameters" do
      {:ok, %{sql: sql, args: args}} =
        @date
        |> Sanbase.ActivityMatrix.Queries.universe_query(500)
        |> Sanbase.Clickhouse.Query.get_sql_args()

      refute sql =~ "{{"
      assert args["candidates"] == 500

      {:ok, %{sql: sql, args: args}} =
        @date
        |> Sanbase.ActivityMatrix.Queries.ranks_query([1, 2])
        |> Sanbase.Clickhouse.Query.get_sql_args()

      refute sql =~ "{{"
      assert sql =~ "{asset_ids:Array(UInt64)}"
      assert args["asset_ids"] == [1, 2]
    end
  end
end

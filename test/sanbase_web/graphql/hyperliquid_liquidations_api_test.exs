defmodule SanbaseWeb.Graphql.HyperliquidLiquidationsApiTest do
  use SanbaseWeb.ConnCase, async: true

  import Sanbase.Factory
  import SanbaseWeb.Graphql.TestHelpers, only: [setup_apikey_auth: 2, setup_jwt_auth: 2]

  alias Sanbase.Accounts.Apikey
  alias Sanbase.ClickhouseFake
  alias Sanbase.Hyperliquid.ApiAccess

  @from "2026-12-13T00:00:00Z"
  @to "2026-12-14T00:00:00Z"

  # A unique coin per test, so a result cached by one test is never read by another
  setup do
    user = insert(:user)
    {:ok, apikey} = Apikey.generate_apikey(user)
    {:ok, _} = ApiAccess.grant(user.id, insert(:user))

    %{
      conn: setup_apikey_auth(build_conn(), apikey),
      user: user,
      coin: "COIN#{System.unique_integer([:positive])}"
    }
  end

  describe "access" do
    test "only allowed users get the data, with an API key or JWT", context do
      %{conn: conn, user: user, coin: coin} = context

      not_allowed_user = insert(:user)
      {:ok, not_allowed_apikey} = Apikey.generate_apikey(not_allowed_user)

      with_rows([], fn ->
        for query <- all_queries(coin) do
          for allowed_conn <- [conn, setup_jwt_auth(build_conn(), user)] do
            refute Map.has_key?(execute(allowed_conn, query), "errors")
          end

          # The result is already cached, but still not given to the others
          for not_allowed_conn <- [
                setup_apikey_auth(build_conn(), not_allowed_apikey),
                setup_jwt_auth(build_conn(), not_allowed_user)
              ] do
            assert error(not_allowed_conn, query) =~ "granted per user"
          end

          assert error(build_conn(), query) =~ "unauthorized"
        end

        # Only the first allowed request reached ClickHouse, the rest were cached or refused.
        # The two heatmap queries share one cached result.
        assert length(ClickhouseFake.calls()) == 3
      end)
    end

    test "a grant and a revoke apply to the next request", %{conn: conn, user: user, coin: coin} do
      with_rows([], fn ->
        :ok = ApiAccess.revoke(user.id)
        assert error(conn, liquidations_query(coin)) =~ "granted per user"

        {:ok, _} = ApiAccess.grant(user.id, user)
        refute Map.has_key?(execute(conn, liquidations_query(coin)), "errors")
      end)
    end

    test "the user must have accepted the privacy policy", %{coin: coin} do
      user = insert(:user, privacy_policy_accepted: false)
      {:ok, apikey} = Apikey.generate_apikey(user)
      {:ok, _} = ApiAccess.grant(user.id, user)
      conn = setup_apikey_auth(build_conn(), apikey)

      with_rows([], fn ->
        assert error(conn, liquidations_query(coin)) =~ "Accept the privacy policy"
        assert ClickhouseFake.calls() == []
      end)
    end
  end

  describe "liquidation heatmaps" do
    @heatmap_rows [
      [90.0, 95.0, 1.5, 0.0, 3, 0],
      [105.0, 110.0, 0.0, 2.5, 0, 4]
    ]

    test "return the price buckets", %{conn: conn, coin: coin} do
      query = """
      {
        getHyperliquidLiquidationHeatmap(coin: "#{coin}", datetime: "#{@to}") {
          priceFrom priceTo longsSize shortsSize
        }
      }
      """

      with_rows(@heatmap_rows, fn ->
        assert data(conn, query, "getHyperliquidLiquidationHeatmap") == [
                 %{
                   "priceFrom" => 90.0,
                   "priceTo" => 95.0,
                   "longsSize" => 1.5,
                   "shortsSize" => 0.0
                 },
                 %{
                   "priceFrom" => 105.0,
                   "priceTo" => 110.0,
                   "longsSize" => 0.0,
                   "shortsSize" => 2.5
                 }
               ]

        assert [%{args: args}] = ClickhouseFake.calls()
        assert args["coin"] == coin
        assert args["datetime"] == unix(@to)
      end)
    end

    test "return the number of positions", %{conn: conn, coin: coin} do
      query = """
      {
        getHyperliquidLiquidationHeatmapWithPositions(coin: "#{coin}", datetime: "#{@to}") {
          priceFrom longsPositions shortsPositions
        }
      }
      """

      with_rows(@heatmap_rows, fn ->
        assert data(conn, query, "getHyperliquidLiquidationHeatmapWithPositions") == [
                 %{"priceFrom" => 90.0, "longsPositions" => 3, "shortsPositions" => 0},
                 %{"priceFrom" => 105.0, "longsPositions" => 0, "shortsPositions" => 4}
               ]
      end)
    end

    test "return an empty list when there is no snapshot", %{conn: conn, coin: coin} do
      query = """
      { getHyperliquidLiquidationHeatmap(coin: "#{coin}", datetime: "#{@to}") { priceFrom } }
      """

      with_rows([], fn ->
        assert data(conn, query, "getHyperliquidLiquidationHeatmap") == []
      end)
    end
  end

  describe "getHyperliquidLiquidationsTimeseries" do
    test "returns longs and shorts, with a default interval of 5m", %{conn: conn, coin: coin} do
      with_rows([[unix(@from), 100.5, 0.0], [unix(@from) + 300, 0.0, 20.5]], fn ->
        assert data(conn, timeseries_query(coin), "getHyperliquidLiquidationsTimeseries") == [
                 %{
                   "datetime" => "2026-12-13T00:00:00Z",
                   "longLiquidatedUsd" => 100.5,
                   "shortLiquidatedUsd" => 0.0
                 },
                 %{
                   "datetime" => "2026-12-13T00:05:00Z",
                   "longLiquidatedUsd" => 0.0,
                   "shortLiquidatedUsd" => 20.5
                 }
               ]

        assert [%{args: args}] = ClickhouseFake.calls()
        assert args["interval"] == 300
        assert args["from"] == unix(@from)
        assert args["to"] == unix(@to)
      end)
    end

    test "rejects a null interval", %{conn: conn, coin: coin} do
      with_rows([], fn ->
        assert error(conn, timeseries_query(coin, interval: nil)) =~ "interval"

        assert error(conn, timeseries_variable_query(coin), %{"interval" => nil}) =~ "interval"
        assert ClickhouseFake.calls() == []
      end)
    end

    test "accepts a nullable interval variable", %{conn: conn, coin: coin} do
      with_rows([], fn ->
        for variables <- [%{}, %{"interval" => "1h"}] do
          assert %{"data" => %{"getHyperliquidLiquidationsTimeseries" => []}} =
                   execute(conn, timeseries_variable_query(coin), variables)
        end

        assert Enum.map(ClickhouseFake.calls(), & &1.args["interval"]) == [300, 3600]
      end)
    end

    test "rejects signed, too short and function intervals", %{conn: conn, coin: coin} do
      with_rows([], fn ->
        for interval <- ["+5m", "-5m", "30s", "0m", "toStartOfDay"] do
          # A short range, so the complexity limit does not reject the query first
          query = timeseries_query(coin, to: "2026-12-13T01:00:00Z", interval: interval)
          assert error(conn, query) =~ "The interval `#{interval}` is not valid"
        end

        assert ClickhouseFake.calls() == []
      end)
    end

    test "rejects a range with too many intervals", %{conn: conn, coin: coin} do
      with_rows([], fn ->
        query = timeseries_query(coin, from: "2020-01-01T00:00:00Z", interval: "1m")

        assert error(conn, query) =~ "too complex"
        assert ClickhouseFake.calls() == []
      end)
    end
  end

  describe "getHyperliquidLiquidations" do
    test "splits liquidations into longs and shorts", %{conn: conn, coin: coin} do
      rows = [
        [unix(@from), 11, "A", "0xlong", 100.0, 2.0, 200.0, -15.5, 99.5, "market", "0xhash1"],
        [
          unix(@from) + 1,
          12,
          "B",
          "0xshort",
          101.0,
          1.0,
          101.0,
          -5.0,
          101.5,
          "backstop",
          "0xhash2"
        ]
      ]

      with_rows(rows, fn ->
        assert data(conn, liquidations_query(coin), "getHyperliquidLiquidations") == %{
                 "longs" => [
                   %{
                     "datetime" => "2026-12-13T00:00:00Z",
                     "user" => "0xlong",
                     "price" => 100.0,
                     "size" => 2.0,
                     "usdAmount" => 200.0,
                     "closedPnl" => -15.5,
                     "liquidationMarkPrice" => 99.5,
                     "liquidationMethod" => "market",
                     "hash" => "0xhash1"
                   }
                 ],
                 "shorts" => [
                   %{
                     "datetime" => "2026-12-13T00:00:01Z",
                     "user" => "0xshort",
                     "price" => 101.0,
                     "size" => 1.0,
                     "usdAmount" => 101.0,
                     "closedPnl" => -5.0,
                     "liquidationMarkPrice" => 101.5,
                     "liquidationMethod" => "backstop",
                     "hash" => "0xhash2"
                   }
                 ],
                 "nextCursor" => nil
               }

        # One more than the default limit, to know if there is a next page
        assert [%{args: %{"limit" => 1001}}] = ClickhouseFake.calls()
      end)
    end

    test "rejects a null limit", %{conn: conn, coin: coin} do
      with_rows([], fn ->
        assert error(conn, liquidations_query(coin, limit: nil)) =~ "limit"
        assert error(conn, liquidations_variable_query(coin), %{"limit" => nil}) =~ "limit"
        assert ClickhouseFake.calls() == []
      end)
    end

    test "accepts a nullable limit variable", %{conn: conn, coin: coin} do
      with_rows([], fn ->
        for variables <- [%{}, %{"limit" => 5}] do
          assert %{"data" => %{"getHyperliquidLiquidations" => %{"longs" => []}}} =
                   execute(conn, liquidations_variable_query(coin), variables)
        end

        assert Enum.map(ClickhouseFake.calls(), & &1.args["limit"]) == [1001, 6]
      end)
    end

    test "rejects a limit out of bounds", %{conn: conn, coin: coin} do
      with_rows([], fn ->
        assert error(conn, liquidations_query(coin, limit: 0)) =~ "between 1 and 1000"
        assert error(conn, liquidations_query(coin, limit: 1001)) =~ "between 1 and 1000"
        assert error(conn, liquidations_query(coin, limit: -1)) =~ "must not be negative"
        assert ClickhouseFake.calls() == []
      end)
    end

    test "a larger limit costs more", %{conn: conn, coin: coin} do
      with_rows([], fn ->
        # Over the complexity budget, even though the limit itself is allowed
        fields = Enum.map_join(1..300, "\n", &liquidations_field(coin, "q#{&1}", limit: 1000))
        assert error(conn, "{ #{fields} }") =~ "too complex"
        assert ClickhouseFake.calls() == []

        fields = Enum.map_join(1..300, "\n", &liquidations_field(coin, "q#{&1}", limit: 10))
        refute Map.has_key?(execute(conn, "{ #{fields} }"), "errors")
      end)
    end

    test "pages through liquidations that share the same second", %{conn: conn, coin: coin} do
      ts = unix(@from)
      # Above the max Int64, which a UInt64 key can be
      big_key = 18_446_744_073_709_551_000

      rows =
        for {key, side} <- [{1, "A"}, {2, "B"}, {3, "A"}, {big_key, "B"}, {big_key + 1, "A"}] do
          [ts, key, side, "0x#{key}", 1.0, 1.0, 1.0, 0.0, 1.0, "market", "0xhash"]
        end

      # Answers like the database: the rows after the cursor, up to the limit
      handler = fn _sql, args, _opts ->
        after_key = args["cursor_primary_key"] || 0
        rows = rows |> Enum.filter(&(Enum.at(&1, 1) > after_key)) |> Enum.take(args["limit"])
        {:ok, %{rows: rows}}
      end

      ClickhouseFake.with_stub(handler, fn ->
        fetch = fn cursor ->
          query = liquidations_query(coin, limit: 2, cursor: cursor)
          page = data(conn, query, "getHyperliquidLiquidations")
          {Enum.map(page["longs"], & &1["user"]), Enum.map(page["shorts"], & &1["user"]), page}
        end

        assert {["0x1"], ["0x2"], %{"nextCursor" => cursor1}} = fetch.(nil)
        assert {["0x3"], [short], %{"nextCursor" => cursor2}} = fetch.(cursor1)
        assert short == "0x#{big_key}"
        assert {[long], [], %{"nextCursor" => nil}} = fetch.(cursor2)
        assert long == "0x#{big_key + 1}"

        assert [first, second, third] = ClickhouseFake.calls()
        refute first.sql =~ "primaryKey >"
        assert second.sql =~ "primaryKey >"
        assert %{"cursor_dt" => ^ts, "cursor_primary_key" => 2} = second.args
        assert %{"cursor_dt" => ^ts, "cursor_primary_key" => ^big_key} = third.args
      end)
    end

    test "there is no next page when the last one is exactly full", %{conn: conn, coin: coin} do
      row = [unix(@from), 1, "A", "0xlong", 1.0, 1.0, 1.0, 0.0, 1.0, "market", "0xhash"]

      with_rows([row], fn ->
        assert %{"longs" => [_], "nextCursor" => nil} =
                 data(conn, liquidations_query(coin, limit: 1), "getHyperliquidLiquidations")
      end)
    end

    test "rejects an invalid cursor", %{conn: conn, coin: coin} do
      encode = &Base.url_encode64(&1, padding: false)

      with_rows([], fn ->
        for cursor <- [
              "",
              "not a cursor",
              encode.("1"),
              encode.("1:2:3"),
              encode.("1:x"),
              encode.("-1:2"),
              encode.("1:18446744073709551616")
            ] do
          assert error(conn, liquidations_query(coin, cursor: cursor)) =~
                   "The `cursor` is not valid"
        end

        assert ClickhouseFake.calls() == []
      end)
    end

    test "rejects `from` that is not before `to`", %{conn: conn, coin: coin} do
      with_rows([], fn ->
        assert error(conn, liquidations_query(coin, from: @to)) =~ "must be before"
        assert ClickhouseFake.calls() == []
      end)
    end

    test "does not expose database errors", %{conn: conn, coin: coin} do
      ClickhouseFake.with_stub(
        fn _sql, _args, _opts -> {:error, "secret database details"} end,
        fn ->
          error = error(conn, liquidations_query(coin))
          assert error =~ "Can't fetch Hyperliquid Liquidations"
          refute error =~ "secret database details"
        end
      )
    end
  end

  describe "range bounds" do
    for query_fun <- [:timeseries_query, :liquidations_query] do
      test "#{query_fun}: fractional seconds keep [from, to) exact", %{conn: conn, coin: coin} do
        with_rows([], fn ->
          query =
            build_query(unquote(query_fun), coin,
              from: "2026-12-13T00:00:00.500000Z",
              to: "2026-12-13T00:10:00.000001Z"
            )

          refute Map.has_key?(execute(conn, query), "errors")

          # Rows have whole-second datetimes: 00:00:00 is before `from` and
          # 00:10:00 is before `to`
          assert [%{args: args}] = ClickhouseFake.calls()
          assert args["from"] == unix("2026-12-13T00:00:01Z")
          assert args["to"] == unix("2026-12-13T00:10:01Z")
        end)
      end

      test "#{query_fun}: only identical ranges share a cached result", %{conn: conn, coin: coin} do
        with_rows([], fn ->
          run = fn to ->
            query = build_query(unquote(query_fun), coin, to: to)
            refute Map.has_key?(execute(conn, query), "errors")
          end

          run.("2026-12-13T01:00:00Z")
          run.("2026-12-13T01:00:00Z")
          assert length(ClickhouseFake.calls()) == 1

          run.("2026-12-13T01:00:01Z")
          assert length(ClickhouseFake.calls()) == 2
        end)
      end
    end
  end

  # Helpers

  defp with_rows(rows, fun) do
    ClickhouseFake.with_stub(fn _sql, _args, _opts -> {:ok, %{rows: rows}} end, fun)
  end

  defp all_queries(coin) do
    heatmap_args = ~s|coin: "#{coin}", datetime: "#{@to}"|

    [
      "{ getHyperliquidLiquidationHeatmap(#{heatmap_args}) { priceFrom } }",
      "{ getHyperliquidLiquidationHeatmapWithPositions(#{heatmap_args}) { priceFrom } }",
      timeseries_query(coin),
      liquidations_query(coin)
    ]
  end

  defp build_query(:timeseries_query, coin, opts), do: timeseries_query(coin, opts)
  defp build_query(:liquidations_query, coin, opts), do: liquidations_query(coin, opts)

  defp timeseries_query(coin, opts \\ []) do
    """
    {
      getHyperliquidLiquidationsTimeseries(#{args(coin, opts)}) {
        datetime longLiquidatedUsd shortLiquidatedUsd
      }
    }
    """
  end

  defp timeseries_variable_query(coin) do
    """
    query($interval: interval) {
      getHyperliquidLiquidationsTimeseries(#{args(coin, [])}, interval: $interval) { datetime }
    }
    """
  end

  defp liquidations_query(coin, opts \\ []) do
    "{ #{liquidations_field(coin, "getHyperliquidLiquidations", opts)} }"
  end

  defp liquidations_field(coin, name, opts) do
    fields =
      "datetime user price size usdAmount closedPnl liquidationMarkPrice liquidationMethod hash"

    """
    #{name}: getHyperliquidLiquidations(#{args(coin, opts)}) {
      longs { #{fields} }
      shorts { #{fields} }
      nextCursor
    }
    """
  end

  defp liquidations_variable_query(coin) do
    """
    query($limit: Int) {
      getHyperliquidLiquidations(#{args(coin, [])}, limit: $limit) { longs { user } }
    }
    """
  end

  defp args(coin, opts) do
    [coin: coin, from: @from, to: @to]
    |> Keyword.merge(opts)
    |> Enum.map_join(", ", fn {name, value} -> "#{name}: #{Jason.encode!(value)}" end)
  end

  defp execute(conn, query, variables \\ %{}) do
    conn
    |> post("/graphql", %{"query" => query, "variables" => variables})
    |> json_response(200)
  end

  defp data(conn, query, name) do
    response = execute(conn, query)
    refute Map.has_key?(response, "errors")
    response["data"][name]
  end

  defp error(conn, query, variables \\ %{}) do
    assert %{"errors" => [%{"message" => message} | _]} = execute(conn, query, variables)
    message
  end

  defp unix(iso8601) do
    {:ok, datetime, 0} = DateTime.from_iso8601(iso8601)
    DateTime.to_unix(datetime)
  end
end

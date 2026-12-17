defmodule SanbaseWeb.Graphql.MarketResolverTest do
  use SanbaseWeb.ConnCase, async: true

  import Sanbase.Factory
  import SanbaseWeb.Graphql.TestHelpers

  setup do
    user = insert(:user)

    insert(:market, %{exchange: "Binance"})
    insert(:market, %{exchange: "Binance", base_asset: "ETH"})
    insert(:market, %{exchange: "Binance", base_asset: "SOL"})

    insert(:market, %{exchange: "ByBit"})
    insert(:market, %{exchange: "ByBit", base_asset: "ETH"})

    insert(:market, %{exchange: "Coinbase"})

    conn = setup_jwt_auth(build_conn(), user)

    %{conn: conn}
  end

  test "returns exchanges grouped by name with pair and asset counts", %{conn: conn} do
    market_exchanges =
      market_exchanges_query(conn)
      |> json_response(200)
      |> extract_market_exchanges()

    market_exchanges =
      market_exchanges
      |> Enum.group_by(& &1["pairsCount"])

    expected_market_exchanges = %{
      1 => [%{"assetsCount" => 1, "exchange" => "Coinbase", "pairsCount" => 1}],
      2 => [%{"assetsCount" => 2, "exchange" => "ByBit", "pairsCount" => 2}],
      3 => [%{"assetsCount" => 3, "exchange" => "Binance", "pairsCount" => 3}]
    }

    assert Enum.count(market_exchanges) == 3

    assert expected_market_exchanges == market_exchanges
  end

  defp extract_market_exchanges(%{"data" => %{"getMarketExchanges" => market_exchanges}}) do
    market_exchanges
  end

  defp market_exchanges_query(conn) do
    query = """
    {
      getMarketExchanges {
        assetsCount
        exchange
        pairsCount
      }
    }
    """

    conn |> post("/graphql", query_skeleton(query))
  end
end

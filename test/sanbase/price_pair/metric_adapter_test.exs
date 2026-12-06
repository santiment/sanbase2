defmodule Sanbase.PricePair.MetricAdapterTest do
  use Sanbase.DataCase, async: false

  alias Sanbase.PricePair.MetricAdapter

  test "available_slugs/2 caches the slugs per quote asset" do
    slugs_per_quote_asset = %{
      "BTC" => ["ethereum"],
      "USD" => ["bitcoin", "ethereum"],
      "USDT" => ["tether"],
      "ETH" => ["uniswap"]
    }

    available_slugs = fn quote_asset, _opts ->
      {:ok, Map.fetch!(slugs_per_quote_asset, quote_asset)}
    end

    Mimic.stub(Sanbase.PricePair, :available_slugs, available_slugs)

    # Each call after the first one would be served the first one's cached slugs
    # if the quote asset was not part of the cache key
    for {metric, quote_asset} <- [
          {"price_btc", "BTC"},
          {"price_usd", "USD"},
          {"price_usdt", "USDT"},
          {"price_eth", "ETH"}
        ] do
      assert MetricAdapter.available_slugs(metric, []) ==
               {:ok, Map.fetch!(slugs_per_quote_asset, quote_asset)}
    end
  end
end

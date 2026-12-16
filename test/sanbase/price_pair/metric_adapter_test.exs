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

  test "available_metrics/2 with [source: nil] uses the default source and does not poison []" do
    Sanbase.Cache.clear_all()
    slug = "price-pair-nil-source-test"

    Sanbase.Mock.prepare_mock(Sanbase.ClickhouseRepo, :query, fn _sql, args, _opts ->
      # `available_quote_assets_query` passes `source` in args
      assert "cryptocompare" in Map.values(args)
      {:ok, %{rows: [["USD"]]}}
    end)
    |> Sanbase.Mock.run_with_mocks(fn ->
      assert MetricAdapter.available_metrics(%{slug: slug}, source: nil) == {:ok, ["price_usd"]}
      assert MetricAdapter.available_metrics(%{slug: slug}, []) == {:ok, ["price_usd"]}
    end)
  end
end

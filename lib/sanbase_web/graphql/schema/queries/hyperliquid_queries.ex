defmodule SanbaseWeb.Graphql.Schema.HyperliquidQueries do
  use Absinthe.Schema.Notation

  import SanbaseWeb.Graphql.Cache, only: [cache_resolve: 2]

  alias SanbaseWeb.Graphql.Middlewares.UserAuth
  alias SanbaseWeb.Graphql.Resolvers.HyperliquidLiquidationsResolver

  object :hyperliquid_queries do
    @desc ~s"""
    Entry point for Hyperliquid BBO (best bid / best offer) data.

    Returns an object with sub-fields:
      * `timeseriesData` — bucketed BBO timeseries for a given slug.
      * `availableProjects` — projects that have a `hyperliquid` source mapping.
    """
    field :hyperliquid_bbo_prices, :hyperliquid_bbo_data do
      meta(access: :free)

      middleware(UserAuth)
      resolve(fn _root, _args, _resolution -> {:ok, %{__source__: :hyperliquid_bbo_prices}} end)
    end

    @desc ~s"""
    The Hyperliquid liquidation heatmap of a coin: the latest hourly snapshot taken at or before `datetime`
    (looking back at most 24 hours), as price buckets ordered by price.
    `coin` is the Hyperliquid coin name, e.g. BTC, or xyz:TSLA for HIP-3 dexes.
    """
    field :get_hyperliquid_liquidation_heatmap,
          list_of(:hyperliquid_liquidation_heatmap_bucket) do
      meta(access: :free)

      arg(:coin, non_null(:string))
      arg(:datetime, non_null(:datetime))

      cache_resolve(&HyperliquidLiquidationsResolver.liquidation_heatmap/3,
        ttl: 300,
        max_ttl_offset: 60
      )
    end

    @desc ~s"""
    The same as getHyperliquidLiquidationHeatmap, with the number of long and short positions in every bucket.
    """
    field :get_hyperliquid_liquidation_heatmap_with_positions,
          list_of(:hyperliquid_liquidation_heatmap_bucket_with_positions) do
      meta(access: :free)

      arg(:coin, non_null(:string))
      arg(:datetime, non_null(:datetime))

      cache_resolve(&HyperliquidLiquidationsResolver.liquidation_heatmap/3,
        ttl: 300,
        max_ttl_offset: 60
      )
    end

    @desc ~s"""
    Liquidated USD amounts of a Hyperliquid coin in [from, to), split into longs and shorts and bucketed by
    `interval` (default 5m). Only intervals with at least one liquidation are returned.
    """
    field :get_hyperliquid_liquidations_timeseries,
          list_of(:hyperliquid_liquidations_timeseries_data) do
      meta(access: :free)

      arg(:coin, non_null(:string))
      arg(:from, non_null(:datetime))
      arg(:to, non_null(:datetime))
      arg(:interval, :interval, default_value: "5m")

      cache_resolve(&HyperliquidLiquidationsResolver.liquidations_timeseries/3,
        ttl: 60,
        max_ttl_offset: 30
      )
    end

    @desc ~s"""
    Every liquidation of a Hyperliquid coin in [from, to), oldest first, split into liquidated longs and shorts.
    At most `limit` liquidations (default 10000, at most 50000) are returned in total.
    """
    field :get_hyperliquid_liquidations, :hyperliquid_liquidations do
      meta(access: :free)

      arg(:coin, non_null(:string))
      arg(:from, non_null(:datetime))
      arg(:to, non_null(:datetime))
      arg(:limit, :integer, default_value: 10_000)

      cache_resolve(&HyperliquidLiquidationsResolver.liquidations/3, ttl: 60, max_ttl_offset: 30)
    end
  end
end

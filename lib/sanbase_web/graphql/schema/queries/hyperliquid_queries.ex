defmodule SanbaseWeb.Graphql.Schema.HyperliquidQueries do
  use Absinthe.Schema.Notation

  alias SanbaseWeb.Graphql.Complexity
  alias SanbaseWeb.Graphql.Middlewares.HyperliquidApiAccess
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

      middleware(HyperliquidApiAccess)
      resolve(&HyperliquidLiquidationsResolver.liquidation_heatmap/3)
    end

    @desc ~s"""
    The same as getHyperliquidLiquidationHeatmap, with the number of long and short positions in every bucket.
    """
    field :get_hyperliquid_liquidation_heatmap_with_positions,
          list_of(:hyperliquid_liquidation_heatmap_bucket_with_positions) do
      meta(access: :free)

      arg(:coin, non_null(:string))
      arg(:datetime, non_null(:datetime))

      middleware(HyperliquidApiAccess)
      resolve(&HyperliquidLiquidationsResolver.liquidation_heatmap/3)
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
      arg(:interval, non_null(:interval), default_value: "5m")

      complexity(&Complexity.from_to_interval/3)
      middleware(HyperliquidApiAccess)
      resolve(&HyperliquidLiquidationsResolver.liquidations_timeseries/3)
    end

    @desc ~s"""
    The liquidations of a Hyperliquid coin in [from, to), oldest first, split into liquidated longs and shorts.

    The result is paginated: a page has at most `limit` liquidations (default and maximum 1000), longs and shorts
    together. To get the next page, repeat the query with `cursor` set to the returned `nextCursor`, until it is null.
    """
    field :get_hyperliquid_liquidations, :hyperliquid_liquidations do
      meta(access: :free)

      arg(:coin, non_null(:string))
      arg(:from, non_null(:datetime))
      arg(:to, non_null(:datetime))
      arg(:limit, non_null(:integer), default_value: 1000)
      arg(:cursor, :string)

      complexity(&HyperliquidLiquidationsResolver.liquidations_complexity/3)
      middleware(HyperliquidApiAccess)
      resolve(&HyperliquidLiquidationsResolver.liquidations/3)
    end
  end
end

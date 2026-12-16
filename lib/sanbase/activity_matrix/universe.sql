-- Activity Matrix universe: the {{candidates}} largest assets by market cap on
-- {{date}}, pegged assets left out, with their ticker, market cap rank and
-- price changes. ranks.sql then ranks the metrics of these assets.
--
-- An asset is pegged when, over the 92 days ending on {{date}}, its daily close
-- stayed within 7% in USD, or relative to BTC, ETH, BNB or SOL: stablecoins,
-- wrapped and liquid staking tokens, and assets whose price did not move.
--
-- market_cap_rank is the rank before pegged assets are left out. Copies of one
-- asset on several chains have the same market cap and share a rank.
--
-- Daily close = last coinmarketcap price of the UTC day. Price changes compare
-- the close of {{date}} with the close 1, 7, 30 and 90 days earlier.
-- daily_price_changes holds the 1-day change of each of the 7 matrix days,
-- oldest first.
WITH
  toDate({{date}}) AS end_d,
  -- The coins pegged prices are measured against are never pegged themselves.
  ['bitcoin', 'ethereum', 'binance-coin', 'solana'] AS reference_slugs,
  pool AS (
    SELECT slug, mcap, dense_rank() OVER (ORDER BY mcap DESC) AS mcap_rank
    FROM (
      SELECT slug, argMax(price_usd, dt) AS close, argMax(marketcap_usd, dt) AS mcap
      FROM asset_prices_v3
      WHERE source = 'coinmarketcap' AND dt >= end_d AND dt < end_d + 1
      GROUP BY slug
    )
    WHERE mcap > 0 AND close > 0
      AND slug IN (SELECT name FROM asset_metadata FINAL WHERE isNotNull(name))
    -- Room for the pegged assets that are left out.
    ORDER BY mcap DESC, slug ASC
    LIMIT 2 * {{candidates}}
  ),
  daily_closes AS (
    SELECT slug, toDate(dt) AS d, argMax(price_usd, dt) AS close
    FROM asset_prices_v3
    WHERE source = 'coinmarketcap' AND dt >= end_d - 91 AND dt < end_d + 1
      AND slug IN (SELECT slug FROM pool)
    GROUP BY slug, d
    HAVING close > 0
  ),
  -- Reference closes on the days all 4 coins have one: [btc, eth, bnb, sol].
  refs AS (
    SELECT CAST((groupArray(d), groupArray(r)) AS Map(Date, Array(Float64))) AS m
    FROM (
      SELECT d, arrayMap(s -> c[s], reference_slugs) AS r
      FROM (
        SELECT d, CAST((groupArray(slug), groupArray(close)) AS Map(String, Float64)) AS c
        FROM (
          SELECT slug, toDate(dt) AS d, argMax(price_usd, dt) AS close
          FROM asset_prices_v3
          WHERE source = 'coinmarketcap' AND dt >= end_d - 91 AND dt < end_d + 1
            AND has(reference_slugs, slug)
          GROUP BY slug, d
          HAVING close > 0
        )
        GROUP BY d
      )
      WHERE length(mapKeys(c)) = length(reference_slugs)
    )
  ),
  per_slug AS (
    SELECT slug, CAST((groupArray(d), groupArray(close)) AS Map(Date, Float64)) AS c
    FROM daily_closes
    GROUP BY slug
  )
SELECT
  slug, ticker, market_cap_rank, market_cap_usd,
  price_change_1d, price_change_7d, price_change_30d, price_change_90d, daily_price_changes,
  asset_id
FROM (
  SELECT
    k.slug AS slug,
    a.ticker AS ticker,
    k.mcap_rank AS market_cap_rank,
    k.mcap AS market_cap_usd,
    if(mapContains(p.c, end_d - 1), p.c[end_d] / p.c[end_d - 1] - 1, NULL) AS price_change_1d,
    if(mapContains(p.c, end_d - 7), p.c[end_d] / p.c[end_d - 7] - 1, NULL) AS price_change_7d,
    if(mapContains(p.c, end_d - 30), p.c[end_d] / p.c[end_d - 30] - 1, NULL) AS price_change_30d,
    if(mapContains(p.c, end_d - 90), p.c[end_d] / p.c[end_d - 90] - 1, NULL) AS price_change_90d,
    arrayMap(
      i -> if(mapContains(p.c, end_d - 6 + i) AND mapContains(p.c, end_d - 7 + i),
              p.c[end_d - 6 + i] / p.c[end_d - 7 + i] - 1, NULL),
      range(7)) AS daily_price_changes,
    a.asset_id AS asset_id,
    -- The asset's closes on the days with reference closes, divided by
    -- 1 (USD) and by each reference coin's close.
    arrayFilter(day -> mapContains((SELECT m FROM refs), day), mapKeys(p.c)) AS days,
    arrayMap(j -> arrayMap(day -> p.c[day] / if(j = 0, 1, (SELECT m FROM refs)[day][j]), days),
             range(length(reference_slugs) + 1)) AS ratios,
    length(days) >= 14 AND NOT has(reference_slugs, k.slug)
      AND arrayMin(arrayMap(x -> arrayMax(x) / arrayMin(x), ratios)) <= 1.07 AS pegged,
    k.mcap AS mcap
  FROM pool k
  INNER JOIN per_slug p ON p.slug = k.slug
  INNER JOIN (
    SELECT asset_id, assumeNotNull(name) AS asset_slug, assumeNotNull(ticker_slug) AS ts,
      -- ticker_slug is '<TICKER>_<slug>'
      if(endsWith(ts, concat('_', asset_slug)), substring(ts, 1, length(ts) - length(asset_slug) - 1), '') AS ticker
    FROM asset_metadata FINAL
    WHERE isNotNull(name)
  ) a ON a.asset_slug = k.slug
)
WHERE NOT pegged
ORDER BY mcap DESC, slug ASC
LIMIT {{candidates}}

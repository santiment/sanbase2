-- Activity Matrix universe: the largest assets by market cap on {{date}}, with
-- their price changes.
--
-- Daily close = last coinmarketcap price of the UTC day. Market cap rank is the
-- rank among the slugs known to asset_metadata with a market cap and a price on
-- {{date}}. ranks.sql selects the same candidates: keep the two in step.
--
-- Price changes compare the close of {{date}} with the close 1, 7, 30 and 90
-- days earlier. daily_price_changes holds the 1-day change of each of the 7
-- matrix days, oldest first.
WITH
  toDate({{date}}) AS end_d,
  closes AS (
    SELECT slug, toDate(dt) AS d, argMax(price_usd, dt) AS close, argMax(marketcap_usd, dt) AS mcap
    FROM asset_prices_v3
    WHERE source = 'coinmarketcap'
      AND ((dt >= end_d - 90 AND dt < end_d - 89)
        OR (dt >= end_d - 30 AND dt < end_d - 29)
        OR (dt >= end_d - 7 AND dt < end_d + 1))
    GROUP BY slug, d
  ),
  ranked AS (
    SELECT slug, mcap, row_number() OVER (ORDER BY mcap DESC, slug ASC) AS mcap_rank
    FROM closes
    WHERE d = end_d AND mcap > 0 AND close > 0
      AND slug IN (SELECT name FROM asset_metadata FINAL WHERE isNotNull(name))
  ),
  per_slug AS (
    SELECT slug, CAST((groupArray(d), groupArray(close)) AS Map(Date, Float64)) AS c
    FROM closes
    WHERE close > 0
    GROUP BY slug
  )
SELECT
  r.slug AS slug,
  r.mcap_rank AS market_cap_rank,
  r.mcap AS market_cap_usd,
  if(mapContains(p.c, end_d - 1), p.c[end_d] / p.c[end_d - 1] - 1, NULL) AS price_change_1d,
  if(mapContains(p.c, end_d - 7), p.c[end_d] / p.c[end_d - 7] - 1, NULL) AS price_change_7d,
  if(mapContains(p.c, end_d - 30), p.c[end_d] / p.c[end_d - 30] - 1, NULL) AS price_change_30d,
  if(mapContains(p.c, end_d - 90), p.c[end_d] / p.c[end_d - 90] - 1, NULL) AS price_change_90d,
  arrayMap(
    i -> if(mapContains(p.c, end_d - 6 + i) AND mapContains(p.c, end_d - 7 + i),
            p.c[end_d - 6 + i] / p.c[end_d - 7 + i] - 1, NULL),
    range(7)) AS daily_price_changes
FROM ranked r
INNER JOIN per_slug p ON p.slug = r.slug
ORDER BY r.mcap_rank
LIMIT {{candidates}}

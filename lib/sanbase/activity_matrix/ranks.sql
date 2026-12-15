-- Activity Matrix ranks.
--
-- For each of the {{candidates}} largest assets by market cap on {{date}} (the
-- same candidates as universe.sql) and each of the 8 metrics, every day of the
-- 7-day matrix ending on {{date}} (the last full UTC day) is ranked against the
-- asset's own observations in the 92 days ending on {{date}}. The window is the
-- same for all 7 days, as in the original Sansheets model.
--
-- Ranked value per metric, and which end is rank 1 ("hot"):
--   active_addresses     daily active addresses            highest = 1
--   network_growth       new addresses                     highest = 1
--   whale_transactions   transfers over $100k, daily sum   highest = 1
--   top_holders          1-day % change of the top 10      biggest rise = 1
--                        holders' share of total supply
--   social_dominance     social dominance, daily average   highest = 1
--   exchange_flow        exchange balance change (net      largest outflow = 1
--                        inflow), daily sum
--   mean_dollar_age      1-day change of mean dollar       largest drop = 1
--                        invested age
--   network_profit_loss  realized profit/loss, daily sum   highest = 1
--
-- Level metrics rank 92 daily values. The two change metrics rank 91 changes,
-- computed from 92 daily levels.
--
-- Ties share the best rank (like RANK() in Sheets). Special cases:
--   * all observations are 0          -> NULL (no data)
--   * the series is flat (all but at most 2 observations share one value)
--                                     -> 45 (neutral)
--   * the observation is 0 on a non-zero series -> 90 (cold)
--
-- Returns one row per asset, metric and day that has an observation.
WITH
  toDate({{date}}) AS end_d,
  end_d - 91 AS start_d,
  -- The candidates are selected here rather than passed in: an asset_id list
  -- parameter keeps ClickHouse from using the primary key and is ~5x slower.
  candidate_ids AS (
    SELECT a.asset_id
    FROM (
      SELECT slug, argMax(price_usd, dt) AS close, argMax(marketcap_usd, dt) AS mcap
      FROM asset_prices_v3
      WHERE source = 'coinmarketcap' AND dt >= end_d AND dt < end_d + 1
      GROUP BY slug
    ) p
    INNER JOIN (SELECT asset_id, name FROM asset_metadata FINAL WHERE isNotNull(name)) a ON a.name = p.slug
    WHERE p.mcap > 0 AND p.close > 0
    ORDER BY p.mcap DESC, p.slug ASC
    LIMIT {{candidates}}
  ),
  assets AS (
    SELECT asset_id, name AS slug, contract_addresses
    FROM asset_metadata FINAL
    WHERE asset_id IN candidate_ids
  ),
  -- Top holders: the contract with the most days of data per asset.
  -- Ethereum's holders live in their own table.
  holders_daily AS (
    SELECT contract, toDate(dt) AS d,
      sumIf(value, rank > 0 AND rank <= 10)
        / nullIf(sumIf(value, rank < 0 AND address IN ('TOTAL', 'freeze')), 0) AS v
    FROM erc20_top_holders_daily
    WHERE contract IN (SELECT lower(arrayJoin(contract_addresses)) FROM assets)
      AND dt >= start_d - 1 AND dt <= end_d
      AND (rank BETWEEN 1 AND 10 OR rank < 0)
    GROUP BY contract, d
    UNION ALL
    SELECT 'ETH' AS contract, toDate(dt) AS d,
      sumIf(value, rank > 0 AND rank <= 10)
        / nullIf(sumIf(value, rank < 0 AND address IN ('TOTAL', 'freeze')), 0) AS v
    FROM eth_top_holders_daily
    WHERE dt >= start_d - 1 AND dt <= end_d
      AND (rank BETWEEN 1 AND 10 OR rank < 0)
      AND 'ethereum' IN (SELECT slug FROM assets)
    GROUP BY d
  ),
  asset_contracts AS (
    SELECT slug, if(c = 'ETH', c, lower(c)) AS contract
    FROM assets
    ARRAY JOIN if(slug = 'ethereum', ['ETH'], contract_addresses) AS c
  ),
  best_contract AS (
    SELECT slug, argMax(contract, days) AS contract
    FROM (
      SELECT ac.slug AS slug, ac.contract AS contract, count() AS days
      FROM asset_contracts ac
      INNER JOIN holders_daily h ON h.contract = ac.contract
      WHERE isNotNull(h.v)
      GROUP BY slug, contract
    )
    GROUP BY slug
  ),
  levels AS (
    SELECT a.slug AS slug,
      multiIf(m.metric_id = get_metric_id('daily_active_addresses'), 'active_addresses',
              m.metric_id = get_metric_id('network_growth'), 'network_growth',
              'mean_dollar_age') AS metric,
      m.d AS d, m.v AS v
    FROM (
      SELECT asset_id, metric_id, toDate(dt) AS d, argMax(value, computed_at) AS v
      FROM daily_metrics_v2
      WHERE asset_id IN candidate_ids
        AND metric_id IN (
          get_metric_id('daily_active_addresses'),
          get_metric_id('network_growth'),
          get_metric_id('stack_mean_age_dollar_days'))
        AND dt >= start_d - 1 AND dt <= end_d
      GROUP BY asset_id, metric_id, d
    ) m
    INNER JOIN assets a ON a.asset_id = m.asset_id

    UNION ALL

    SELECT a.slug AS slug,
      multiIf(m.metric_id = get_metric_id('whale_transaction_count_more_than_100k_usd_5min'), 'whale_transactions',
              m.metric_id = get_metric_id('social_dominance_v2'), 'social_dominance',
              m.metric_id = get_metric_id('exchange_balance'), 'exchange_flow',
              'network_profit_loss') AS metric,
      m.d AS d, m.v AS v
    FROM (
      SELECT asset_id, metric_id, toDate(dt) AS d,
        if(metric_id = get_metric_id('social_dominance_v2'), avg(value), sum(value)) AS v
      FROM (
        SELECT asset_id, metric_id, dt, argMax(value, computed_at) AS value
        FROM intraday_metrics
        WHERE asset_id IN candidate_ids
          AND metric_id IN (
            get_metric_id('whale_transaction_count_more_than_100k_usd_5min'),
            get_metric_id('social_dominance_v2'),
            get_metric_id('exchange_balance'),
            get_metric_id('network_profit_loss'))
          AND dt >= start_d AND dt < end_d + 1
        GROUP BY asset_id, metric_id, dt
      )
      GROUP BY asset_id, metric_id, d
    ) m
    INNER JOIN assets a ON a.asset_id = m.asset_id

    UNION ALL

    SELECT b.slug AS slug, 'top_holders' AS metric, h.d AS d, h.v AS v
    FROM holders_daily h
    INNER JOIN best_contract b ON b.contract = h.contract
  ),
  observations AS (
    SELECT slug, metric, d, v,
      multiIf(metric = 'mean_dollar_age', if(prev_d = d - 1, v - prev_v, NULL),
              metric = 'top_holders', if(prev_d = d - 1 AND prev_v != 0, v / prev_v - 1, NULL),
              v) AS x
    FROM (
      SELECT slug, metric, d, v,
        lagInFrame(v) OVER w AS prev_v,
        lagInFrame(d) OVER w AS prev_d
      FROM levels
      WHERE isNotNull(v)
      WINDOW w AS (PARTITION BY slug, metric ORDER BY d ROWS BETWEEN 1 PRECEDING AND CURRENT ROW)
    )
    WHERE d >= if(metric IN ('mean_dollar_age', 'top_holders'), start_d + 1, start_d)
      AND d <= end_d
      AND isNotNull(x) AND isFinite(x)
  ),
  stats AS (
    SELECT slug, metric, sum(c) AS n, max(c) AS mode_count, sumIf(c, x = 0) AS zeros
    FROM (SELECT slug, metric, x, count() AS c FROM observations GROUP BY slug, metric, x)
    GROUP BY slug, metric
  ),
  ranked AS (
    SELECT slug, metric, d, v, x,
      if(metric IN ('exchange_flow', 'mean_dollar_age'),
         rank() OVER (PARTITION BY slug, metric ORDER BY x ASC),
         rank() OVER (PARTITION BY slug, metric ORDER BY x DESC)) AS raw_rank
    FROM observations
  )
SELECT
  r.slug AS slug,
  r.metric AS metric,
  r.d AS date,
  r.v AS level,
  r.x AS value,
  if(s.zeros = s.n, NULL,
     toNullable(toUInt16(multiIf(s.mode_count >= s.n - 2, 45, r.x = 0, 90, r.raw_rank)))) AS rank
FROM ranked r
INNER JOIN stats s ON s.slug = r.slug AND s.metric = r.metric
WHERE r.d > end_d - 7
ORDER BY slug, metric, date

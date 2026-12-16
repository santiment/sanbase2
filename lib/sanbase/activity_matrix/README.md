# Activity Matrix

The Activity Matrix shows, for the largest assets, how unusual each of the
last 7 days was compared to the asset's own last 3 months, across 8 metrics.
It reproduces the Sansheets
[Activity Matrix](https://academy.santiment.net/sansheets/asset-activity-matrix/)
model, which pulls the data with one Sansheets call per asset and metric.
Here two ClickHouse queries compute it once a day and the result is stored in
Postgres, ready for an agent or an API to read.

## Files

| File | What it does |
|---|---|
| `universe.sql` | The largest assets by market cap on a date, pegged assets left out, with their ticker, market cap rank and 1d, 7d, 30d and 90d price changes. |
| `ranks.sql` | For the assets chosen by `universe.sql` (their `asset_id`s), the rank of each of the last 7 days of each metric. |
| `queries.ex` | Loads the two SQL files into `Sanbase.Clickhouse.Query` structs. |
| `activity_matrix.ex` | Runs the queries, keeps the eligible assets, stores and exports the result. |
| `asset_row.ex` | Schema of the `activity_matrix_assets` table: one row per date and asset. |
| `visualization_prompt.md` | A prompt that redraws the spreadsheet's matrix and leaderboard from the exported data. |

The SQL files can be run by hand: replace `{{date}}` with a date such as
`'2026-11-17'`, `{{candidates}}` with a number such as `700` and
`{{asset_ids:Array(UInt64)}}` with the `asset_id`s the universe query returns.

## How a rank is computed

`date` is the last full UTC day. For every asset, metric and each of the 7
days ending on `date`, the day's value is ranked against the asset's own
values in the 92 days ending on `date`. The window is the same for all 7 days.
Rank 1 is the most extreme "hot" day of the window, about 92 the coldest.

| Metric | Ranked value | Rank 1 |
|---|---|---|
| `active_addresses` | daily active addresses | highest |
| `network_growth` | new addresses | highest |
| `whale_transactions` | transfers over $100k, daily sum | highest |
| `top_holders` | 1-day % change of the share of supply held by the top 10 holders | biggest rise |
| `social_dominance` | social dominance, daily average | highest |
| `exchange_flow` | exchange balance change (net inflow), daily sum | largest net outflow |
| `mean_dollar_age` | 1-day change of mean dollar invested age | largest drop |
| `network_profit_loss` | realized profit/loss, daily sum | highest |

The two change metrics rank 91 changes computed from 92 daily values; the
others rank 92 daily values. Ties share the best rank, like `RANK()` in Sheets.
Special cases, as in the spreadsheet:

- all observations are 0: no rank (null)
- the series is flat (all but at most 2 observations share one value): 45
- the day's value is 0 on a non-zero series: 90

## Which assets are kept

The 700 largest assets by market cap on `date` (among the slugs ClickHouse
knows) are ranked, without pegged assets. An asset is pegged when, over the 92
days ending on `date`, its daily close stayed within 7% in USD, or relative to
BTC, ETH, BNB or SOL. This leaves out stablecoins, wrapped and liquid staking
tokens, and assets whose price did not move. Gold-backed tokens move with gold
and stay in.

An asset listed on several chains (for example `chainlink`, `arb-chainlink`,
`bnb-chainlink`) appears once: of the copies with the same ticker and market
cap, the one with the most ranked metrics on `date` is kept, then the shortest
slug.

An asset is kept if at least 5 of its 8 metrics have a rank on `date`, and the
200 largest kept assets are stored. `market_cap_rank` is the rank among all
assets with a market cap, before any is left out, with copies sharing a rank.
`overall_rank` is the mean of the asset's ranks on `date`.

## Schedule and storage

The `activity_matrix` job of `Sanbase.Scrapers.Scheduler` runs
`Sanbase.ActivityMatrix.run_daily/0` at 13:00 UTC. It computes the matrix of
yesterday and recomputes the 2 days before it, because their data is still
revised for a day or two. A run replaces all rows of its date.

Each row of `activity_matrix_assets` holds the asset's market cap rank, price
changes, and the 7-day `ranks`, `values` (the ranked value) and `levels` (the
metric's daily value) of every metric. See `Sanbase.ActivityMatrix.AssetRow`.

## Reading the data

```elixir
# The latest stored matrix, as a JSON-ready map
{:ok, matrix} = Sanbase.ActivityMatrix.export()

# A given date
{:ok, matrix} = Sanbase.ActivityMatrix.export(~D[2026-11-17])

# Compute without storing
{:ok, rows} = Sanbase.ActivityMatrix.compute(~D[2026-11-17], universe_size: 100)
```

The leaderboard, the anomalies view and the long/short screens of the
spreadsheet are all derived from the stored rows; `visualization_prompt.md`
describes them.

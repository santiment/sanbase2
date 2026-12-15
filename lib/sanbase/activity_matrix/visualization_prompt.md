# Activity Matrix: visualization prompt

Give this prompt to an agent together with the JSON from
`Sanbase.ActivityMatrix.export/1`. It describes the views of the original
Sansheets model, so the agent can redraw them from the stored data alone.

---

You are given one day of Santiment's Activity Matrix as JSON. Build a single
self-contained HTML page that shows it the way the original Google Sheets model
does: "all on one screen" grids of coloured squares.

## The data

- `date`: the matrix date, the last of the 7 days.
- `days`: the 7 days, oldest first. Every 7-entry list in the data follows this
  order.
- `metrics`: the 8 metric names, in display order. Use these column labels:
  Active Addresses, Network Growth, Whale Transactions, Top Holders Chg, Social
  Dominance, Exch Inflow/Outflow, Mean Dollar Age, Network Profit/Loss.
- `metric_descriptions`: what each metric measures and what rank 1 means.
- `assets`: one entry per asset, sorted by market cap:
  - `slug`, `market_cap_rank`, `market_cap_usd`
  - `price_change_1d`, `price_change_7d`, `price_change_30d`,
    `price_change_90d`: fractions (0.05 = +5%), may be null
  - `daily_price_changes`: the 1-day price change of each of the 7 days
  - `ranks`: metric → 7 ranks, null when there is no data
  - `values`: metric → the 7 values that were ranked
  - `levels`: metric → the metric's 7 daily values
  - `metrics_available`: how many metrics have a rank on `date`
  - `overall_rank`: the mean of the ranks on `date`; lower is hotter

A rank compares one day with the asset's own last 92 days: 1 is the most
extreme "hot" day of the window, about 92 the coldest. 45 means the series is
flat. Hot is not the same as bullish.

## Views

Make three views, switched by tabs at the top: Detailed, Anomalies and
Leaderboard. Above the tabs show the date range and one line of key figures for
`date`: the hottest asset by `overall_rank`, how many cells are top-3 (rank 3
or better), how many are bottom-3 (rank 89 or worse), and the mean rank of all
cells.

### Detailed (the matrix)

- One card per asset, in a grid that fills the page width, alphabetical by
  slug by default, with a sort by market cap, hottest and coldest
  (`overall_rank`), and a text filter.
- Card header: `slug (market_cap_rank)`, filled with the colour of the asset's
  `overall_rank`.
- Under it, 4 small cells with the 1d, 7d, 30d and 90d price change as signed
  percentages. Colour each by its percentile among all assets for that
  interval: red for the worst, yellow at the median, green for the best.
- Under that, the activity grid: 8 columns (metrics, in `metrics` order) by 7
  rows (days, oldest at the top). Colour each cell by its rank, in bands of
  ten:

  | Rank | Colour |
  |---|---|
  | 1–10 | #c8312b |
  | 11–20 | #e35d3a |
  | 21–30 | #f08a4b |
  | 31–40 | #f6b26b |
  | 41–50 | #fde28b |
  | 51–60 | #e8eab0 |
  | 61–70 | #b9d4c0 |
  | 71–80 | #8eb6e0 |
  | 81–90 | #5d8fd8 |
  | 91+ | #3a68c2 |

  A null rank is an empty white cell.
- Put a key card first: the 8 metric names written vertically over the
  columns, and the 7 day names (for example "Wed, Nov 11") down the side.
- Hovering a cell shows the asset, day, metric, rank, what rank 1 means for
  that metric, and the ranked value.
- A "Show ranks" switch writes the rank numbers in the cells.

Note that red means "worst" for price but "hottest" for activity, as in the
original.

### Anomalies

The same cards, but every cell is one of three colours: red when the rank is 3
or better, blue when it is 89 or worse, yellow otherwise.

### Leaderboard

13 columns side by side, each with a coloured header: 1-Day, 7-Day, 30-Day
and 90-Day Price Change Leaders, one column per metric ("Active Addresses Rank
Leaders", ...) and Overall Average Rank Leaders.

- Top 10 in a green-tinted block: the highest price changes, or the lowest
  (hottest) ranks on `date`.
- Bottom 10 in a red-tinted block: the lowest price changes, or the highest
  (coldest) ranks.
- Each entry: `slug (market_cap_rank)` and the value on the right; under it the
  asset's 1d, 7d, 30d and 90d price change as percentiles among all assets,
  100% best, written like `93% | 99% | 97% | 96%`.
- Break ties alphabetically by slug.

Under the columns add two screens:

- Possible longs ("Best Buys"): assets whose 7-day price change is in the
  bottom third of all assets (boundary ties included), ordered by
  `overall_rank`, hottest first. Heavy activity while the price lags can mean
  fear that precedes a bottom.
- Possible shorts ("Best Sells"): the same for the top third of 7-day price
  changes. Heavy activity into a rally can mean euphoria that precedes a top.

Show the top 5 of each with their `overall_rank`, 7-day change and the ranks of
the 8 metrics. Label them as research screens, not advice.

Finish with a table of daily averages: for each of the 7 days, the mean rank
of all cells, the mean rank per metric and the mean `daily_price_changes`.

## Page

Embed the JSON in the page. White sheet with a black header band, compact
spreadsheet-like density, readable in light and dark mode and at 400px wide
(cards wrap, wide tables scroll sideways).

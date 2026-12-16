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
  - `slug`, `ticker`, `market_cap_rank`, `market_cap_usd`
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
Leaderboard. Above the tabs show the date range and one line of key figures,
all for `date` only (the last row of each card): the hottest asset by
`overall_rank`, how many cells are top-3 (rank 3 or better), how many are
bottom-3 (rank 89 or worse), and the mean rank of those cells.

Shared rules for every view:

- Percentile of a price change: the share of assets (with a non-null value
  for that interval) whose change is lower than or equal to this one, as a
  whole percent. 100% is the best.
- A fractional rank such as `overall_rank` gets the colour band of its value
  rounded to the nearest integer.
- Text on the two reddest and the two bluest bands (ranks 1–20 and 81+) is
  white, otherwise dark.
- Assets with a null value are left out of a list or leaderboard column, and
  sorted last in the card grid.
- Ties are broken alphabetically by slug.

### Detailed (the matrix)

- One card per asset, in a grid that fills the page width, alphabetical by
  slug by default, with a sort by market cap, hottest and coldest
  (`overall_rank`), and a text filter.
- Card header: `slug (market_cap_rank)`, filled with the colour of the asset's
  `overall_rank`.
- Under it, 4 small cells with the 1d, 7d, 30d and 90d price change as signed
  percentages. Colour each by its percentile, on a gradient from #e67c73 (0%)
  through #ffd666 (50%) to #57bb8a (100%).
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
- Put a key card first: the 8 metric names written vertically above an empty
  8 × 7 grid, and the 7 day names (for example "Wed, Nov 11") beside its rows.
  It may span two card widths.
- Hovering a cell shows the asset, day, metric, rank, the metric's description
  from `metric_descriptions`, and the ranked value, compactly formatted. Values
  are in the metric's own units (exchange flow in coins of the asset, for
  example).
- A "Show ranks" switch writes the rank numbers in the cells, in the Detailed
  and the Anomalies view.

Note that red means "worst" for price but "hottest" for activity, as in the
original.

### Anomalies

The same cards, but every cell is one of three colours: red when the rank is 3
or better, blue when it is 89 or worse, yellow otherwise.

### Leaderboard

13 columns side by side, in a block that scrolls sideways: 1-Day, 7-Day,
30-Day and 90-Day Price Change Leaders, one column per metric ("Active
Addresses Rank Leaders", ...) and Overall Average Rank Leaders. Header colours,
as in the original: the price columns #efefef, #d9d9d9, #b7b7b7 and #999999;
the metric columns, in `metrics` order, #ea9999, #f6b26b, #ffe599, #d9ead3,
#c9daf8, #d9d2e9, #e36cf0 and #f4cccc; the overall column black with white
text.

- Top 10 in a green-tinted block: the highest price changes, or the lowest
  (hottest) ranks on `date`, best first.
- Bottom 10 in a red-tinted block: the lowest price changes, or the highest
  (coldest) ranks, worst first.
- Each entry: `slug (market_cap_rank)` and the value on the right (a signed
  percentage for price, the rank for a metric, `overall_rank` with one
  decimal); under it the asset's 1d, 7d, 30d and 90d price change
  percentiles, written like `93% | 99% | 97% | 96%`.

Under the columns add two screens:

- Possible longs ("Best Buys"): sort the 7-day price changes from lowest to
  highest and take the value at position ceil(n / 3) as the cutoff; the
  assets at or below it, ordered by `overall_rank`, hottest first. Heavy activity while the price lags can mean
  fear that precedes a bottom.
- Possible shorts ("Best Sells"): the same from the other end: the value at
  position ceil(n / 3) from the highest is the cutoff, and the assets at or
  above it qualify. Heavy activity into a rally can mean euphoria that precedes a top.

Show the top 5 of each with their `overall_rank`, 7-day change and the ranks of
the 8 metrics, and state the cutoff. Label them as research screens, not
advice.

Finish with a table of daily averages: for each of the 7 days, the mean rank
of all cells, the mean rank per metric and the mean `daily_price_changes`.

## Page

Embed the JSON in the page. White sheet with a black header band, compact
spreadsheet-like density, readable in light and dark mode and at 400px wide
(cards wrap, wide tables scroll sideways).

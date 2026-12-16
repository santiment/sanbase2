defmodule Sanbase.ActivityMatrix do
  @moduledoc ~s"""
  The Activity Matrix: for the largest assets, how unusual each of the last 7
  days was compared to the asset's own last 3 months, across 8 metrics.

  It reproduces the Sansheets Activity Matrix model. A day's rank of 1 means
  the hottest day of the 92-day window, about 92 the coldest. See `README.md`
  next to this file for the metrics, the rules and the stored data.

  A daily job (`run_daily/0`) computes the matrix and stores one
  `Sanbase.ActivityMatrix.AssetRow` per asset and date. `export/1` returns a
  stored matrix as a JSON-ready map.
  """

  import Ecto.Query

  require Logger

  alias Sanbase.ActivityMatrix.{AssetRow, Queries}
  alias Sanbase.ClickhouseRepo
  alias Sanbase.Repo

  @metrics [
    "active_addresses",
    "network_growth",
    "whale_transactions",
    "top_holders",
    "social_dominance",
    "exchange_flow",
    "mean_dollar_age",
    "network_profit_loss"
  ]

  @metric_descriptions %{
    "active_addresses" => "Daily active addresses. Rank 1 = the highest day.",
    "network_growth" => "New addresses created. Rank 1 = the highest day.",
    "whale_transactions" => "Number of transfers worth over $100k. Rank 1 = the highest day.",
    "top_holders" =>
      "1-day % change of the share of supply held by the top 10 holders. Rank 1 = the biggest rise.",
    "social_dominance" =>
      "Share of crypto social discussion about the asset. Rank 1 = the highest day.",
    "exchange_flow" =>
      "Net flow into exchanges (exchange balance change). Rank 1 = the largest net outflow.",
    "mean_dollar_age" =>
      "1-day change of mean dollar invested age. Rank 1 = the largest drop (old coins moving).",
    "network_profit_loss" =>
      "Realized profit/loss of coins moved that day. Rank 1 = the largest realized profit."
  }

  @days 7
  @candidates 700
  @universe_size 200
  @min_metrics 5
  # The daily job recomputes the latest days too: their data is still revised
  # for a day or two after the day ends.
  @recompute_days 3

  def metrics(), do: @metrics
  def metric_descriptions(), do: @metric_descriptions

  @doc ~s"""
  Scheduler entry point. Computes and stores the matrix of yesterday and
  recomputes the #{@recompute_days - 1} days before it.
  """
  @spec run_daily() :: :ok
  def run_daily() do
    yesterday = Date.add(Date.utc_today(), -1)

    for offset <- (@recompute_days - 1)..0//-1 do
      date = Date.add(yesterday, -offset)

      case run(date) do
        {:ok, count} ->
          Logger.info("[ActivityMatrix] Stored #{count} assets for #{date}")

        {:error, error} ->
          Logger.error("[ActivityMatrix] Failed for #{date}: #{inspect(error)}")
      end
    end

    :ok
  end

  @doc ~s"""
  Compute the matrix ending on `date` and replace the stored rows of that date.
  """
  @spec run(Date.t(), Keyword.t()) :: {:ok, non_neg_integer()} | {:error, any()}
  def run(%Date{} = date, opts \\ []) do
    with {:ok, rows} <- compute(date, opts) do
      store(date, rows)
    end
  end

  @doc ~s"""
  Compute the matrix ending on `date` without storing it.

  Options:
    * `:candidates` - how many of the largest assets by market cap to rank,
      stablecoins, wrapped and liquid staking tokens left out (default
      #{@candidates})
    * `:universe_size` - how many assets to keep, the largest among those with
      at least `:min_metrics` ranked metrics on `date` (default #{@universe_size})
    * `:min_metrics` - default #{@min_metrics}

  An asset listed on several chains appears once: of the copies (same ticker
  and market cap), the one with the most ranked metrics is kept.
  """
  @spec compute(Date.t(), Keyword.t()) :: {:ok, [map()]} | {:error, any()}
  def compute(%Date{} = date, opts \\ []) do
    candidates = Keyword.get(opts, :candidates, @candidates)
    universe_size = Keyword.get(opts, :universe_size, @universe_size)
    min_metrics = Keyword.get(opts, :min_metrics, @min_metrics)

    with {:ok, [_ | _] = assets} <- fetch_universe(date, candidates),
         {:ok, ranks} <- fetch_ranks(date, Enum.map(assets, & &1.asset_id)) do
      days = matrix_days(date)
      ranks_by_slug = Enum.group_by(ranks, & &1.slug)

      rows =
        assets
        |> Enum.map(&build_row(&1, Map.get(ranks_by_slug, &1.slug, []), date, days))
        |> drop_copies()
        |> Enum.filter(&(&1.metrics_available >= min_metrics))
        |> Enum.sort_by(& &1.market_cap_rank)
        |> Enum.take(universe_size)

      {:ok, rows}
    else
      {:ok, []} -> {:error, "No assets with a market cap on #{date}"}
      {:error, error} -> {:error, error}
    end
  end

  @doc "The latest date with a stored matrix, or nil."
  @spec latest_date() :: Date.t() | nil
  def latest_date() do
    Repo.one(from(r in AssetRow, select: max(r.date)))
  end

  @doc "The stored rows of `date`, by market cap rank."
  @spec list(Date.t()) :: [AssetRow.t()]
  def list(%Date{} = date) do
    from(r in AssetRow, where: r.date == ^date, order_by: [asc: r.market_cap_rank])
    |> Repo.all()
  end

  @doc ~s"""
  The stored matrix of `date` (the latest one by default) as a JSON-ready map:
  the 7 days, the metric names and descriptions, and one entry per asset.
  """
  @spec export(Date.t() | nil) :: {:ok, map()} | {:error, String.t()}
  def export(date \\ nil) do
    case date || latest_date() do
      nil ->
        {:error, "No Activity Matrix has been stored yet"}

      %Date{} = date ->
        case list(date) do
          [] ->
            {:error, "No Activity Matrix stored for #{date}"}

          rows ->
            {:ok,
             %{
               date: date,
               days: matrix_days(date),
               metrics: @metrics,
               metric_descriptions: @metric_descriptions,
               assets: Enum.map(rows, &export_row/1)
             }}
        end
    end
  end

  # Private functions

  defp matrix_days(date), do: Enum.map((@days - 1)..0//-1, &Date.add(date, -&1))

  defp fetch_universe(date, candidates) do
    date
    |> Queries.universe_query(candidates)
    |> ClickhouseRepo.query_transform(fn
      [slug, ticker, mcap_rank, mcap, p1, p7, p30, p90, daily, asset_id] ->
        %{
          asset_id: asset_id,
          slug: slug,
          ticker: ticker,
          market_cap_rank: mcap_rank,
          market_cap_usd: mcap,
          price_change_1d: p1,
          price_change_7d: p7,
          price_change_30d: p30,
          price_change_90d: p90,
          daily_price_changes: daily
        }
    end)
  end

  defp fetch_ranks(date, asset_ids) do
    date
    |> Queries.ranks_query(asset_ids)
    |> ClickhouseRepo.query_transform(fn [slug, metric, day, level, value, rank] ->
      %{slug: slug, metric: metric, date: day, level: level, value: value, rank: rank}
    end)
  end

  defp build_row(asset, ranks, date, days) do
    by_metric_day = Map.new(ranks, &{{&1.metric, &1.date}, &1})

    series = fn key ->
      Map.new(@metrics, fn metric ->
        {metric, Enum.map(days, &get_in(by_metric_day, [{metric, &1}, key]))}
      end)
    end

    latest_ranks =
      @metrics
      |> Enum.map(&get_in(by_metric_day, [{&1, date}, :rank]))
      |> Enum.reject(&is_nil/1)

    asset
    |> Map.delete(:asset_id)
    |> Map.merge(%{
      date: date,
      ranks: series.(:rank),
      values: series.(:value),
      levels: series.(:level),
      metrics_available: length(latest_ranks),
      overall_rank:
        if(latest_ranks != [], do: Enum.sum(latest_ranks) / length(latest_ranks), else: nil)
    })
  end

  # Copies of one asset on several chains share the ticker and the market cap.
  # Keep the copy with the most ranked metrics, then the shortest slug.
  defp drop_copies(rows) do
    rows
    |> Enum.group_by(&{&1.ticker, &1.market_cap_usd})
    |> Enum.map(fn {_key, copies} ->
      Enum.min_by(copies, &{-&1.metrics_available, String.length(&1.slug), &1.slug})
    end)
  end

  defp store(date, rows) do
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)
    entries = Enum.map(rows, &Map.merge(&1, %{inserted_at: now, updated_at: now}))

    Repo.transaction(fn ->
      Repo.delete_all(from(r in AssetRow, where: r.date == ^date))
      {count, _} = Repo.insert_all(AssetRow, entries)
      count
    end)
  end

  defp export_row(%AssetRow{} = row) do
    row
    |> Map.from_struct()
    |> Map.drop([:__meta__, :date, :inserted_at, :updated_at])
  end
end

defmodule Sanbase.MCP2.Catalog.AssetProfile do
  @moduledoc """
  Loads the sections of an asset profile.

  Every section that needs ClickHouse is loaded on its own: when it is slow or fails, only
  that section is missing from the answer.
  """

  import Ecto.Query

  alias Sanbase.Clickhouse.ExchangeAddress
  alias Sanbase.Clickhouse.Exchanges
  alias Sanbase.Clickhouse.TopHolders
  alias Sanbase.MCP2.Catalog.AssetIndex
  alias Sanbase.MCP2.Catalog.MetricIndex
  alias Sanbase.MCP2.SocialTrends
  alias Sanbase.Metric
  alias Sanbase.Model.LatestCoinmarketcapData
  alias Sanbase.NonCryptoAsset
  alias Sanbase.Project
  alias Sanbase.Repo
  alias Sanbase.SocialData.TrendingWords

  require Logger, warn: false

  @section_timeout 20_000
  @concurrency 6
  @top_holders 10
  @top_exchanges 5
  @exchanges_lookback_days 90
  @holders_lookback_days 7
  @holders_infrastructure "ETH"
  @trending_words 10
  @trending_lookback_hours 3

  @dev_metric "dev_activity"
  @dev_contributors_metric "dev_activity_contributors_count"

  def dev_metric(), do: @dev_metric
  def dev_contributors_metric(), do: @dev_contributors_metric
  def top_holders(), do: @top_holders
  def exchanges_lookback_days(), do: @exchanges_lookback_days
  def trending_words(), do: @trending_words

  @doc "The stored records of the assets by slug: the project or the non-crypto asset."
  @spec records([AssetIndex.asset()]) :: %{String.t() => Project.t() | NonCryptoAsset.t()}
  def records(assets) do
    slugs = Enum.map(assets, & &1.slug)

    projects =
      Repo.all(
        from(p in Project,
          where: p.slug in ^slugs,
          preload: [:contract_addresses, :github_organizations]
        )
      )

    Map.new(NonCryptoAsset.by_slugs(slugs) ++ projects, &{&1.slug, &1})
  end

  @doc """
  The CoinMarketCap snapshot of the projects by slug, `{:stale, time}` when the asset is no
  longer updated there.
  """
  @spec market([Project.t()]) :: %{
          String.t() => LatestCoinmarketcapData.t() | {:stale, NaiveDateTime.t()}
        }
  def market(projects) do
    latest = AssetIndex.latest_snapshot_time()

    slug_by_id =
      for p <- projects, p.coinmarketcap_id, into: %{}, do: {p.coinmarketcap_id, p.slug}

    from(l in LatestCoinmarketcapData, where: l.coinmarketcap_id in ^Map.keys(slug_by_id))
    |> Repo.all()
    |> Map.new(fn row ->
      value =
        if AssetIndex.fresh?(row.update_time, latest), do: row, else: {:stale, row.update_time}

      {Map.fetch!(slug_by_id, row.coinmarketcap_id), value}
    end)
  end

  @type job ::
          {:dev, [String.t()], {DateTime.t(), DateTime.t()}}
          | {:data, String.t(), String.t()}
          | {:holders, String.t()}
          | {:exchanges, String.t()}
          | :trending

  @doc "Run the jobs in parallel. A job that fails or is too slow has `:error` as a result."
  @spec run([job()]) :: %{job() => {:ok, term()} | :error}
  def run(jobs) do
    results =
      Sanbase.Parallel.map(jobs, &load/1,
        ordered: true,
        max_concurrency: @concurrency,
        timeout: @section_timeout,
        on_timeout: :kill_task,
        request_context: Sanbase.RequestContext.current()
      )

    jobs
    |> Enum.zip(results)
    |> Map.new(fn
      {job, {:ok, value}} ->
        {job, {:ok, value}}

      {job, error} ->
        Logger.warning("[MCP2] No #{inspect(job)} for the asset profile: #{inspect(error)}")
        {job, :error}
    end)
  end

  defp load({:dev, slugs, {from, to}}) do
    with {:ok, activity} <-
           Metric.aggregated_timeseries_data(@dev_metric, %{slug: slugs}, from, to),
         {:ok, contributors} <-
           Metric.aggregated_timeseries_data(@dev_contributors_metric, %{slug: slugs}, from, to) do
      {:ok, %{activity: activity, contributors: contributors}}
    end
  end

  # The numbers of metrics by category, of the metrics that search_metrics finds
  defp load({:data, slug, access_level}) do
    case Metric.available_metrics_for_selector(%{slug: slug},
           user_metric_access_level: access_level
         ) do
      {:ok, metrics} -> {:ok, {count_by_category(metrics, access_level), :complete}}
      {:nocache, {:ok, metrics}} -> {:ok, {count_by_category(metrics, access_level), :partial}}
      error -> error
    end
  end

  defp load({:holders, slug}) do
    now = DateTime.utc_now()
    from = DateTime.add(now, -@holders_lookback_days, :day)

    case TopHolders.percent_of_total_supply(slug, @top_holders, from, now, "1d") do
      {:ok, rows} -> {:ok, Enum.max_by(rows, & &1.datetime, DateTime, fn -> nil end)}
      {:error, {:missing_contract, _}} -> {:ok, :not_covered}
      error -> error
    end
  end

  defp load({:exchanges, slug}) do
    chain = Project.slug_to_blockchain(slug)

    if chain in ExchangeAddress.supported_blockchains(),
      do: Exchanges.recent_top_exchanges(slug, chain, @top_exchanges, @exchanges_lookback_days),
      else: {:ok, :not_covered}
  end

  defp load(:trending) do
    now = DateTime.utc_now()
    from = DateTime.add(now, -@trending_lookback_hours, :hour)

    with {:ok, by_datetime} <-
           TrendingWords.get_trending_words(
             from,
             now,
             "1h",
             @trending_words,
             SocialTrends.all_sources()
           ) do
      case Enum.max_by(by_datetime, &elem(&1, 0), DateTime, fn -> nil end) do
        nil -> {:ok, nil}
        {datetime, words} -> {:ok, {datetime, Enum.sort_by(words, & &1.score, :desc)}}
      end
    end
  end

  defp count_by_category(metrics, access_level) do
    metrics = MapSet.new(metrics)

    MetricIndex.visible_entries(access_level)
    |> Enum.filter(&(&1.metric in metrics and not &1.deprecated?))
    |> Enum.frequencies_by(&(&1.category || "Uncategorized"))
    |> Enum.sort_by(fn {name, count} -> {-count, name} end)
  end

  @doc "Whether there is data about the biggest holders. It covers one chain."
  @spec holders_supported?(AssetIndex.asset()) :: boolean()
  def holders_supported?(asset), do: asset.infrastructure == @holders_infrastructure

  @doc "The 1-based position of the asset among the trending words, nil when it is not there."
  @spec trending_position([map()], AssetIndex.asset()) :: pos_integer() | nil
  def trending_position(words, asset) do
    names = [asset.slug, String.downcase(asset.name)]

    # A ticker can be an ordinary word, the words that mean an asset come with its slug
    case Enum.find_index(words, &(&1.slug == asset.slug or String.downcase(&1.word) in names)) do
      nil -> nil
      index -> index + 1
    end
  end
end

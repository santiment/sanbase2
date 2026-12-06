defmodule Sanbase.PricePair.MetricAdapter do
  @behaviour Sanbase.Metric.Behaviour
  alias Sanbase.PricePair
  alias Sanbase.ClickhouseRepo
  alias Sanbase.Clickhouse.MetricAdapter.SqlQuery

  @aggregations [:any, :sum, :avg, :min, :max, :last, :first, :median, :ohlc, :count]
  @default_aggregation :last

  @timeseries_metrics ["price_usd", "price_eth", "price_usdt", "price_btc"]
  @histogram_metrics []
  @table_metrics []

  @metrics @histogram_metrics ++ @timeseries_metrics ++ @table_metrics

  # plan related - the plan is upcase string
  @min_plan_map Enum.into(@metrics, %{}, fn metric -> {metric, "FREE"} end)

  # restriction related - the restriction is atom :free or :restricted
  @access_map Enum.into(@metrics, %{}, fn metric -> {metric, :free} end)

  @free_metrics Enum.filter(@access_map, fn {_, level} -> level == :free end)
                |> Enum.map(&elem(&1, 0))
  @restricted_metrics Enum.filter(@access_map, fn {_, level} -> level == :restricted end)
                      |> Enum.map(&elem(&1, 0))

  @required_selectors Enum.into(@metrics, %{}, &{&1, []})
  @default_complexity_weight 0.3

  @impl Sanbase.Metric.Behaviour
  def has_incomplete_data?(_), do: false

  @impl Sanbase.Metric.Behaviour
  def complexity_weight(_), do: @default_complexity_weight
  @impl Sanbase.Metric.Behaviour
  def required_selectors(), do: @required_selectors

  @impl Sanbase.Metric.Behaviour
  def broken_data(_metric, _selector, _from, _to), do: {:ok, []}

  @impl Sanbase.Metric.Behaviour
  def timeseries_data(metric, %{slug: slug}, from, to, interval, opts) do
    quote_asset = metric_to_quote_asset(metric)
    opts = update_opts(opts)
    PricePair.timeseries_data(slug, quote_asset, from, to, interval, opts)
  end

  @impl Sanbase.Metric.Behaviour
  def timeseries_data_per_slug(metric, %{slug: slug}, from, to, interval, opts) do
    quote_asset = metric_to_quote_asset(metric)
    opts = update_opts(opts)

    PricePair.timeseries_data_per_slug(slug, quote_asset, from, to, interval, opts)
  end

  @impl Sanbase.Metric.Behaviour
  def aggregated_timeseries_data(metric, %{slug: slug}, from, to, opts) do
    quote_asset = metric_to_quote_asset(metric)
    opts = update_opts(opts)
    PricePair.aggregated_timeseries_data(slug, quote_asset, from, to, update_opts(opts))
  end

  @impl Sanbase.Metric.Behaviour
  def slugs_by_filter(metric, from, to, operator, threshold, opts) do
    quote_asset = metric_to_quote_asset(metric)
    opts = update_opts(opts)
    PricePair.slugs_by_filter(quote_asset, from, to, operator, threshold, opts)
  end

  @impl Sanbase.Metric.Behaviour
  def slugs_order(metric, from, to, direction, opts) do
    quote_asset = metric_to_quote_asset(metric)
    opts = update_opts(opts)
    PricePair.slugs_order(quote_asset, from, to, direction, opts)
  end

  @impl Sanbase.Metric.Behaviour
  def first_datetime(metric, %{slug: slug}, _opts) do
    quote_asset = metric_to_quote_asset(metric)
    opts = update_opts([])
    PricePair.first_datetime(slug, quote_asset, opts)
  end

  @impl Sanbase.Metric.Behaviour
  def last_datetime_computed_at(metric, %{slug: slug}, _opts) do
    quote_asset = metric_to_quote_asset(metric)
    opts = update_opts([])
    PricePair.last_datetime_computed_at(slug, quote_asset, opts)
  end

  @impl Sanbase.Metric.Behaviour
  def metadata(metric) do
    {:ok,
     %{
       metric: metric,
       internal_metric: metric,
       has_incomplete_data: has_incomplete_data?(metric),
       min_interval: "1s",
       # Same source as the Sanbase.Prices.MetricAdapter price metrics
       stabilization_period: "1h",
       can_mutate: false,
       default_aggregation: @default_aggregation,
       available_aggregations: @aggregations,
       available_selectors: [:slug],
       required_selectors: [:slug],
       data_type: :timeseries,
       is_timebound: false,
       complexity_weight: @default_complexity_weight,
       is_label_fqn_metric: false,
       is_deprecated: false,
       docs: [%{link: "https://academy.santiment.net/metrics/price"}],
       hard_deprecate_after: nil,
       status: "released"
     }}
  end

  @impl Sanbase.Metric.Behaviour
  def human_readable_name(metric) do
    case metric do
      "price_usd" -> {:ok, "Price in USD"}
      "price_btc" -> {:ok, "Price in BTC"}
      "price_usdt" -> {:ok, "Price in USDT"}
      "price_eth" -> {:ok, "Price in ETH"}
    end
  end

  @impl Sanbase.Metric.Behaviour
  def available_aggregations(), do: @aggregations

  @impl Sanbase.Metric.Behaviour
  def available_timeseries_metrics(), do: @timeseries_metrics

  @impl Sanbase.Metric.Behaviour
  def available_histogram_metrics(), do: @histogram_metrics

  @impl Sanbase.Metric.Behaviour
  def available_table_metrics(), do: @table_metrics

  @impl Sanbase.Metric.Behaviour
  def available_metrics(), do: @metrics

  @impl Sanbase.Metric.Behaviour
  def available_metrics(%{address: _address}, _opts), do: {:ok, []}

  def available_metrics(%{contract_address: contract_address}, opts) do
    Sanbase.Metric.Utils.available_metrics_for_contract(__MODULE__, contract_address, opts)
  end

  def available_metrics(%{slug: slug}, opts) do
    source = Keyword.get(opts, :source)
    lookback_days = Keyword.get(opts, :lookback_days)

    cache_key =
      {__MODULE__, :has_price_data?, slug, source, lookback_days} |> Sanbase.Cache.hash()

    cache_key_with_ttl = {cache_key, 900}

    case Sanbase.Cache.get_or_store(cache_key_with_ttl, fn ->
           PricePair.available_quote_assets(slug, Keyword.take(opts, [:source, :lookback_days]))
         end) do
      {:ok, quote_assets} ->
        metrics =
          if("BTC" in quote_assets, do: ["price_btc"], else: []) ++
            if("USD" in quote_assets, do: ["price_usd"], else: []) ++
            if("USDT" in quote_assets, do: ["price_usdt"], else: []) ++
            if("ETH" in quote_assets, do: ["price_eth"], else: [])

        {:ok, metrics}

      {:error, error} ->
        {:error, error}
    end
  end

  @impl Sanbase.Metric.Behaviour
  def available_slugs() do
    cache_key = {__MODULE__, :slugs_with_prices} |> Sanbase.Cache.hash()
    Sanbase.Cache.get_or_store({cache_key, 600}, fn -> PricePair.available_slugs() end)
  end

  @impl Sanbase.Metric.Behaviour
  def available_slugs(metric, _opts) when metric in @metrics do
    quote_asset = metric_to_quote_asset(metric)
    opts = update_opts([])

    # The quote asset must be part of the key: each price pair metric has its own slugs
    cache_key = {__MODULE__, :available_slugs_for_metric, quote_asset} |> Sanbase.Cache.hash()

    Sanbase.Cache.get_or_store({cache_key, 600}, fn ->
      PricePair.available_slugs(quote_asset, opts)
    end)
  end

  @impl Sanbase.Metric.Behaviour
  def available_non_crypto_asset_slugs(_metric, [], _opts), do: {:ok, []}

  def available_non_crypto_asset_slugs(metric, slugs, opts) when metric in @metrics do
    # Price metrics are stored in `available_metrics` under their own name, so
    # they need no registry translation.
    SqlQuery.available_slugs_for_metric_and_slugs_query(metric, slugs, opts)
    |> ClickhouseRepo.query_transform(fn [slug] -> slug end)
  end

  def available_non_crypto_asset_slugs(_metric, _slugs, _opts), do: {:ok, []}

  @impl Sanbase.Metric.Behaviour
  def incomplete_metrics(), do: []

  @impl Sanbase.Metric.Behaviour
  def free_metrics(), do: @free_metrics

  @impl Sanbase.Metric.Behaviour
  def restricted_metrics(), do: @restricted_metrics

  @impl Sanbase.Metric.Behaviour
  def access_map(), do: @access_map

  @impl Sanbase.Metric.Behaviour
  def min_plan_map(), do: @min_plan_map

  # Private functions
  defp update_opts(opts) do
    Keyword.update(opts, :aggregation, @default_aggregation, &(&1 || @default_aggregation))
  end

  defp metric_to_quote_asset("price_btc"), do: "BTC"
  defp metric_to_quote_asset("price_usd"), do: "USD"
  defp metric_to_quote_asset("price_usdt"), do: "USDT"
  defp metric_to_quote_asset("price_eth"), do: "ETH"
end

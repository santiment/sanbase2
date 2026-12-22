defmodule Sanbase.MCP2.Query.Measure do
  @moduledoc """
  One number per asset for a window: the aggregated value of a metric (`:level`), or how it
  changed from the window of the same length just before (`:change`).

  The windows of metrics with daily values consist of whole days, so the current day is not
  in them: 5 hours of today against a whole day would always look like a fall.

  The backends drop the parts of a big request that failed and return the rest. A ranking
  without some of the assets looks complete, so the requests are split here and one failed
  part is an error.
  """

  alias Sanbase.MCP2.Catalog.MetricIndex
  alias Sanbase.MCP2.Error
  alias Sanbase.MCP2.Query.Interval
  alias Sanbase.MCP2.Query.LabelOverlap
  alias Sanbase.MCP2.Query.Names
  alias Sanbase.Metric

  require Logger

  @clickhouse Sanbase.Clickhouse.MetricAdapter
  @bulk_modules [@clickhouse, Sanbase.Price.MetricAdapter, Sanbase.PricePair.MetricAdapter]
  @github Sanbase.Clickhouse.Github.MetricAdapter
  @github_metrics ["dev_activity", "github_activity"]
  @social Sanbase.SocialData.MetricAdapter

  @chunk_size 1000
  @bulk_concurrency 3
  @bulk_timeout 40_000
  @per_asset_concurrency 4
  @per_asset_timeout 25_000
  @cache_ttl_seconds 300

  @day 86_400
  # A last value older than this is not the current value of the asset any more. The API
  # ranks assets by the same rule.
  @last_value_days 7

  @enforce_keys [:entry, :measure, :aggregation, :change_mode, :route]
  defstruct [:entry, :measure, :aggregation, :change_mode, :route]

  @type route :: :bulk | :github | :per_asset
  @type t :: %__MODULE__{
          entry: MetricIndex.entry(),
          measure: :level | :change,
          aggregation: atom(),
          change_mode: :percent | :difference | nil,
          route: route()
        }

  @type period :: {DateTime.t(), DateTime.t()}
  @type windows :: %{current: period(), previous: period() | nil}

  @doc "Validate `%{metric, measure, aggregation, change_mode}` of the arguments."
  @spec parse(map(), %{String.t() => MetricIndex.entry()}) :: {:ok, t()} | {:error, Error.t()}
  def parse(spec, by_name) do
    with {:ok, entry} <- Names.find_metric(spec[:metric], by_name),
         {:ok, route} <- route(entry),
         {:ok, aggregation} <- Names.aggregation(entry, spec[:aggregation]) do
      measure = if spec[:measure] == "change", do: :change, else: :level

      {:ok,
       %__MODULE__{
         entry: entry,
         measure: measure,
         aggregation: aggregation,
         change_mode: if(measure == :change, do: change_mode(spec[:change_mode], entry)),
         route: route
       }}
    end
  end

  defp change_mode("percent", _entry), do: :percent
  defp change_mode("difference", _entry), do: :difference
  defp change_mode(nil, entry), do: entry.description.change_mode

  defp route(entry) do
    module = Metric.get_module(entry.metric, selector: %{slug: "bitcoin"})
    other_selectors = Enum.reject(entry.required_selectors, &(&1 == [:slug]))

    cond do
      entry.selectors != [] and :slug not in entry.selectors ->
        not_rankable(entry, "it is not about assets")

      other_selectors != [] or LabelOverlap.labelled?(entry.metric) ->
        not_rankable(entry, "it needs an owner or a label")

      module in @bulk_modules ->
        {:ok, :bulk}

      module == @github and entry.metric in @github_metrics ->
        {:ok, :github}

      module == @social ->
        {:ok, :per_asset}

      true ->
        not_rankable(entry, "its values cannot be aggregated for many assets")
    end
  end

  defp not_rankable(entry, reason) do
    {:error,
     Error.permanent(
       :invalid_argument,
       "#{entry.metric} cannot be used in a screen: #{reason}.",
       [
         "Use fetch_metrics for it."
       ]
     )}
  end

  @doc "The windows the measure is computed for, given the window of the call."
  @spec windows(t(), DateTime.t(), DateTime.t(), DateTime.t()) ::
          {:ok, windows()} | {:error, Error.t()}
  def windows(%__MODULE__{} = measure, from, to, now \\ DateTime.utc_now(:second)) do
    to = Enum.min([to, now], DateTime)

    {from, to} =
      if daily?(measure),
        do: {Interval.bucket_start(from, "1d"), Interval.bucket_start(to, "1d")},
        else: {from, to}

    seconds = DateTime.diff(to, from)

    cond do
      seconds <= 0 ->
        invalid(
          measure,
          if(daily?(measure),
            do: "has daily values and the window has no complete day. Move from back",
            else: "has no values in a window that is in the future"
          )
        )

      measure.aggregation == :sum and measure.entry.description.deduplicated != nil and
          seconds > min_interval(measure) ->
        invalid(
          measure,
          "counts #{measure.entry.description.deduplicated}, a sum over the window would count " <>
            "the same ones repeatedly. Use another aggregation"
        )

      true ->
        previous =
          if measure.measure == :change, do: {DateTime.add(from, -seconds, :second), from}

        {:ok, %{current: {from, to}, previous: previous}}
    end
  end

  defp invalid(measure, reason),
    do: {:error, Error.permanent(:invalid_argument, "#{measure.entry.metric} #{reason}.")}

  defp daily?(%{route: :bulk} = measure) do
    Metric.get_module(measure.entry.metric, selector: %{slug: "bitcoin"}) == @clickhouse and
      rem(min_interval(measure), @day) == 0
  end

  defp daily?(_measure), do: false

  defp min_interval(measure), do: Interval.seconds(measure.entry.min_interval || "1s")

  @doc """
  The value of every asset, nil when it has no values or its change is undefined, and how
  many assets failed. Only the metrics that are fetched asset by asset can fail for some.
  """
  @spec values(t(), windows(), [String.t()]) ::
          {:ok, %{String.t() => number() | nil}, failed :: non_neg_integer()} | {:error, term()}
  def values(_measure, _windows, []), do: {:ok, %{}, 0}

  def values(%__MODULE__{measure: :level} = measure, windows, slugs) do
    with {:ok, values, failed} <- fetch(measure, windows.current, slugs),
         do: {:ok, Map.new(slugs, &{&1, values[&1]}), failed}
  end

  def values(%__MODULE__{measure: :change} = measure, windows, slugs) do
    with {:ok, current, failed} <- fetch(measure, windows.current, slugs),
         {:ok, previous, previous_failed} <- fetch(measure, windows.previous, slugs) do
      changes = Map.new(slugs, &{&1, change(previous[&1], current[&1], measure.change_mode)})
      {:ok, changes, max(failed, previous_failed)}
    end
  end

  @doc """
  The change between two values. A percentage of zero or of a negative value is undefined.

  ## Examples

      iex> Sanbase.MCP2.Query.Measure.change(50, 75, :percent)
      50.0

      iex> Sanbase.MCP2.Query.Measure.change(-2, 3, :difference)
      5

      iex> Sanbase.MCP2.Query.Measure.change(0, 3, :percent)
      nil
  """
  @spec change(number() | nil, number() | nil, :percent | :difference) :: number() | nil
  def change(previous, current, _mode) when is_nil(previous) or is_nil(current), do: nil
  def change(previous, current, :difference), do: current - previous

  def change(previous, current, :percent) when previous > 0,
    do: 100 * (current - previous) / previous

  def change(_previous, _current, :percent), do: nil

  # Fetching

  defp fetch(measure, period, slugs) do
    period = shorten(measure, period)
    slugs = Enum.sort(slugs)

    key = {__MODULE__, measure.entry.metric, measure.aggregation, period, slugs}

    # Errors are not cached. A result with failed assets is not either.
    case Sanbase.Cache.get_or_store({Sanbase.Cache.hash(key), @cache_ttl_seconds}, fn ->
           case load(measure, period, slugs) do
             {:ok, values, 0} -> {:ok, values}
             {:ok, values, failed} -> {:error, {:partial, values, failed}}
             error -> error
           end
         end) do
      {:ok, values} -> {:ok, values, 0}
      {:error, {:partial, values, failed}} -> {:ok, values, failed}
      error -> error
    end
  end

  defp shorten(%{aggregation: :last} = measure, {from, to}) do
    if min_interval(measure) < @last_value_days * @day,
      do: {Enum.max([from, DateTime.add(to, -@last_value_days, :day)], DateTime), to},
      else: {from, to}
  end

  defp shorten(_measure, period), do: period

  defp load(%{route: :bulk} = measure, {from, to}, slugs) do
    # The queries of daily metrics include the day of `to`
    to = if daily?(measure), do: DateTime.add(to, -1, :second), else: to

    slugs
    |> Enum.chunk_every(@chunk_size)
    |> Sanbase.Parallel.map_or_error(
      &aggregate(measure, %{slug: &1}, from, to),
      max_concurrency: @bulk_concurrency,
      timeout: @bulk_timeout,
      request_context: Sanbase.RequestContext.current()
    )
    |> case do
      {:ok, maps} -> {:ok, Enum.reduce(maps, %{}, &Map.merge/2), 0}
      error -> error
    end
  end

  # An organization can be behind several assets, and each of them gets its activity
  defp load(%{route: :github} = measure, {from, to}, slugs) do
    by_slug =
      slugs
      |> Sanbase.Project.List.github_organizations_by_slug()
      |> Map.new(fn {slug, names} ->
        {slug, names |> Enum.map(&String.downcase/1) |> Enum.uniq()}
      end)

    organizations = by_slug |> Map.values() |> List.flatten() |> Enum.uniq()

    with {:ok, values} <- aggregate(measure, %{organizations: organizations}, from, to) do
      values = Map.new(values, fn {name, value} -> {String.downcase(name), value} end)

      # Organizations without activity have a zero, one that is missing was not loaded
      if Enum.all?(organizations, &is_map_key(values, &1)) do
        {:ok,
         for(
           {slug, [_ | _] = names} <- by_slug,
           into: %{},
           do: {slug, Enum.sum_by(names, &Map.fetch!(values, &1))}
         ), 0}
      else
        {:error, :partial_github_data}
      end
    end
  end

  defp load(%{route: :per_asset} = measure, {from, to}, slugs) do
    # The backend answers with a zero for the assets that the metric does not have
    slugs = with_data(measure.entry.metric, slugs)

    results =
      Sanbase.Parallel.map(
        slugs,
        fn slug ->
          case aggregate(measure, %{slug: slug}, from, to) do
            {:ok, %{value: value}} -> {:ok, slug, value}
            _ -> :error
          end
        end,
        ordered: true,
        max_concurrency: @per_asset_concurrency,
        timeout: @per_asset_timeout,
        on_timeout: :kill_task,
        request_context: Sanbase.RequestContext.current()
      )

    values = for {:ok, slug, value} <- results, into: %{}, do: {slug, value}
    failed = length(slugs) - map_size(values)

    if slugs != [] and map_size(values) == 0,
      do: {:error, :all_assets_failed},
      else: {:ok, values, failed}
  end

  # An empty list means that the adapter cannot tell
  defp with_data(metric, slugs) do
    case Metric.available_slugs(metric) do
      {:ok, [_ | _] = available} ->
        available = MapSet.new(available)
        Enum.filter(slugs, &(&1 in available))

      _ ->
        slugs
    end
  end

  defp aggregate(_measure, %{organizations: []}, _from, _to), do: {:ok, %{}}

  defp aggregate(%{entry: entry} = measure, selector, from, to) do
    # The version 1.0 activity has only its default aggregation
    opts = if measure.route == :github, do: [], else: [aggregation: measure.aggregation]

    with {:error, error} <-
           Metric.aggregated_timeseries_data(entry.metric, selector, from, to, opts) do
      Logger.warning("[MCP2] Failed to aggregate #{entry.metric}: #{inspect(error)}")
      {:error, error}
    end
  rescue
    error ->
      Logger.warning("[MCP2] Failed to aggregate #{entry.metric}: #{Exception.message(error)}")
      {:error, error}
  end
end

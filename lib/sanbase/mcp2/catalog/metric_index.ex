defmodule Sanbase.MCP2.Catalog.MetricIndex do
  @moduledoc """
  Every timeseries metric with the fields the MCP tools show and filter by, built on
  top of `Sanbase.Metric.Catalog.Directory` so that the public metrics directory and
  the MCP server agree. Hidden metrics are left out.

  `visible_entries/1` is the only way to read it, so a caller always states the user's
  metric access level and alpha/beta metrics cannot leak.
  """

  alias Sanbase.Cache.PersistentTermTtl
  alias Sanbase.MCP2.Catalog.MetricDescription
  alias Sanbase.MCP2.Catalog.MetricFamily
  alias Sanbase.MCP2.Catalog.MetricSearch
  alias Sanbase.Metric
  alias Sanbase.Metric.Catalog.Directory

  @pt_key {__MODULE__, :entries}
  @ttl_ms :timer.minutes(10)
  @day_in_seconds 86_400

  @type entry :: %{
          metric: String.t(),
          name: String.t(),
          category: String.t() | nil,
          group: String.t() | nil,
          min_interval: String.t() | nil,
          intraday?: boolean(),
          deprecated?: boolean(),
          status: String.t(),
          selectors: [atom()],
          required_selectors: [[atom()]],
          family: String.t(),
          description: MetricDescription.t(),
          search_words: %{atom() => [String.t()]}
        }

  @doc """
  The metrics a user with the given `metric_access_level` can see, sorted by name.
  """
  @spec visible_entries(String.t() | nil) :: [entry()]
  def visible_entries(metric_access_level) do
    Enum.filter(entries(), &Metric.status_accessible?(&1.status, metric_access_level))
  end

  @doc "Drop the cached index so the next read rebuilds it."
  @spec expire_cache!() :: :ok
  def expire_cache!(), do: PersistentTermTtl.expire(@pt_key)

  defp entries() do
    PersistentTermTtl.get_or_store(@pt_key, @ttl_ms, fn -> {:store, build_entries()} end)
  end

  defp build_entries() do
    timeseries_metrics = Metric.Helper.timeseries_metrics_mapset()
    hidden = Metric.hidden_metrics()
    alpha = Metric.alpha_metrics()
    beta = Metric.beta_metrics()

    metrics =
      for entry <- Directory.entries(),
          entry.metric in timeseries_metrics,
          entry.metric not in hidden do
        %{
          metric: entry.metric,
          name: entry.human_readable_name || entry.metric,
          category: entry.category_name,
          group: entry.group_name,
          min_interval: entry.min_interval,
          intraday?: intraday?(entry.min_interval),
          deprecated?: entry.is_deprecated,
          status: status(entry.metric, alpha, beta),
          docs: Enum.map(entry.docs, & &1.link)
        }
      end

    descriptions = MetricDescription.build(metrics)

    Enum.map(metrics, fn %{metric: metric} = entry ->
      {:ok, selectors} = Metric.available_selectors(metric)
      {:ok, required_selectors} = Metric.required_selectors(metric)

      entry =
        entry
        |> Map.delete(:docs)
        |> Map.merge(%{
          selectors: selectors,
          required_selectors: Enum.map(required_selectors, &List.wrap/1),
          family: MetricFamily.key(metric),
          description: Map.fetch!(descriptions, metric)
        })

      Map.put(entry, :search_words, MetricSearch.search_words(entry))
    end)
  end

  defp status(metric, alpha, beta) do
    cond do
      metric in alpha -> "alpha"
      metric in beta -> "beta"
      true -> "released"
    end
  end

  defp intraday?(nil), do: false

  defp intraday?(min_interval),
    do: Sanbase.Utils.DateTime.str_to_sec(min_interval) < @day_in_seconds
end

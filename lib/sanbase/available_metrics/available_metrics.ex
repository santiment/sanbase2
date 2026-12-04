defmodule Sanbase.AvailableMetrics do
  use Ecto.Schema

  import Ecto.Query
  import Ecto.Changeset

  require Logger

  schema "available_metrics_data" do
    field(:metric, :string)
    field(:available_slugs, {:array, :string})

    timestamps()
  end

  @doc false
  def changeset(available_metrics, attrs) do
    available_metrics
    |> cast(attrs, [
      :metric,
      :available_slugs
    ])
    |> validate_required([:metric])
  end

  def get_not_updated_recently() do
    from(
      av in __MODULE__,
      where: av.updated_at < ^DateTime.add(DateTime.utc_now(), -2 * 86_400),
      order_by: [asc: av.updated_at],
      select: av.metric
    )
    |> Sanbase.Repo.all()
  end

  def get_all_updated() do
    from(
      av in __MODULE__,
      select: av.metric
    )
    |> Sanbase.Repo.all()
  end

  def update_metric(metric) do
    {:ok, slugs} = Sanbase.Metric.available_slugs(metric)
    {:ok, _} = create_or_update(%{metric: metric, available_slugs: slugs})
  rescue
    _ -> {:error, "Failed to update available slugs for #{metric}"}
  end

  def update_all() do
    metrics = Sanbase.Metric.available_metrics()

    metrics_not_updated_at_all = metrics -- get_all_updated()
    metrics_not_updated_recently = get_not_updated_recently()

    ordered_metrics = metrics_not_updated_at_all ++ metrics_not_updated_recently ++ metrics

    # Use the fact that Enum.uniq/1 keeps the order of the first occurence.
    # After the uniqueness is applied it is guaranteed that first we'll update the never updated metrics,
    # then those who were not updated recently, and then the rest
    ordered_metrics = Enum.uniq(ordered_metrics)

    for metric <- ordered_metrics do
      try do
        {:ok, slugs} = Sanbase.Metric.available_slugs(metric)
        {:ok, _} = create_or_update(%{metric: metric, available_slugs: slugs})
      rescue
        e ->
          Logger.error("Error updating available slugs for #{metric}: #{Exception.message(e)}")
      end
    end
  end

  def create_or_update(attrs \\ %{}) do
    %__MODULE__{}
    |> changeset(attrs)
    |> Sanbase.Repo.insert(
      conflict_target: :metric,
      on_conflict: {:replace, [:available_slugs, :updated_at]}
    )
  end

  def get_metrics_map() do
    metrics = Sanbase.Metric.available_metrics()
    metric_to_supported_assets_map = metric_to_available_slugs_maps()
    access_map = Sanbase.Metric.Helper.access_map()
    metric_to_categories = metric_to_categories_map()
    hidden_metrics = Sanbase.Metric.hidden_metrics()

    metrics
    |> Enum.map(fn metric ->
      {:ok, m} = Sanbase.Metric.metadata(metric)
      {:ok, available_selectors} = Sanbase.Metric.available_selectors(metric)

      categories = Map.get(metric_to_categories, m.metric, [])

      %{
        metric: m.metric,
        internal_name: m.internal_metric,
        status: m.status,
        docs: Map.get(m, :docs) || [],
        # `is_deprecated` is the derived flag: the registry's own column, or a
        # `hard_deprecate_after` that is set - including a date still in the
        # future, which is a metric on its way out and not worth advertising.
        is_deprecated: Map.get(m, :is_deprecated) == true,
        hard_deprecate_after: Map.get(m, :hard_deprecate_after),
        is_hidden: MapSet.member?(hidden_metrics, m.metric),
        available_assets: Map.get(metric_to_supported_assets_map, m.metric) || [],
        default_aggregation: m.default_aggregation,
        frequency: m.min_interval,
        stabilization_period: Map.get(m, :stabilization_period, nil),
        can_mutate: Map.get(m, :can_mutate, nil),
        frequency_seconds: Sanbase.Utils.DateTime.str_to_sec(m.min_interval),
        sanbase_access: "free",
        sanapi_access: "free",
        available_selectors: available_selectors,
        required_selectors: m.required_selectors,
        access: Map.get(access_map, metric),
        categories: categories
      }
    end)
    |> Enum.sort_by(& &1.metric, :asc)
    |> Map.new(fn m -> {m.metric, m} end)
  end

  def get_metric_available_slugs(metric) do
    query = from(am in __MODULE__, where: am.metric == ^metric, select: am.available_slugs)

    case Sanbase.Repo.one(query) do
      nil -> {:error, "No record for available slugs for #{metric} found"}
      available_slugs -> {:ok, available_slugs}
    end
  end

  @hidden_group_names ["Deprecated", "Internal Metrics"]

  # Every position is a tuple, so a metric with no category sorts after every
  # metric that has one, and an ungrouped metric after every grouped one in the
  # same category.
  @order_sentinel 1_000_000

  @doc ~s"""
  Order the metrics the way the taxonomy does: by category, then by group inside
  the category, then by the metric's position inside the group. The metric name
  is only a tiebreaker.

  The three `display_order` columns behind this are written by
  `Sanbase.Metric.Category.TaxonomyImporter` from the Notion data plan pages, so
  the page reads in the same order as the source document. Anything the taxonomy
  does not place - an ungrouped metric, a metric in no category - sorts last.
  """
  def sort_by_taxonomy(metrics) when is_list(metrics) do
    Enum.sort_by(metrics, &{taxonomy_position(&1), &1.metric})
  end

  @doc ~s"""
  The category and group a metric is listed under, as names. Either can be nil -
  no group, or no category at all. Hidden groups are never picked.

  A metric can be mapped more than once (a narrow group and a roll-up, or two
  categories). The one that comes first in the taxonomy wins, so it matches
  where `sort_by_taxonomy/1` puts the row.
  """
  def taxonomy_placement(%{} = metric), do: taxonomy_placement(metric[:categories] || [])

  def taxonomy_placement(categories) when is_list(categories) do
    case primary_categorization(categories) do
      nil -> %{category_name: nil, group_name: nil}
      categorization -> Map.take(categorization, [:category_name, :group_name])
    end
  end

  defp taxonomy_position(%{} = metric) do
    case primary_categorization(metric[:categories] || []) do
      nil -> categorization_position(%{})
      categorization -> categorization_position(categorization)
    end
  end

  defp primary_categorization(categories) do
    categories
    |> Enum.reject(&(&1[:group_name] in @hidden_group_names))
    |> Enum.min_by(&categorization_position/1, fn -> nil end)
  end

  defp categorization_position(categorization) do
    {
      categorization[:category_display_order] || @order_sentinel,
      categorization[:category_name] || "",
      categorization[:group_display_order] || @order_sentinel,
      categorization[:group_name] || "",
      categorization[:display_order] || @order_sentinel
    }
  end

  @doc ~s"""
  Groups that exist for bookkeeping only and are never shown to users.

  A metric that lives only in such a group is not part of any sold package, so
  it is excluded from the available metrics page and its CSV export, and the
  groups themselves are not offered as a filter.
  """
  def hidden_group_names, do: @hidden_group_names

  def apply_filters(metrics_map, filters) when is_map(metrics_map) do
    metrics_map
    |> Map.values()
    |> apply_filters(filters)
  end

  def apply_filters(metrics_list, filters) when is_list(metrics_list) do
    metrics_list
    |> reject_hidden_group_metrics()
    |> reject_hidden_and_deprecated_metrics()
    |> maybe_apply_filter(:docs, filters)
    |> maybe_apply_filter(:only_with_docs, filters)
    |> maybe_apply_filter(:only_intraday_metrics, filters)
    |> maybe_apply_filter(:match_metric_name, filters)
    |> maybe_apply_filter(:metric_supports_asset, filters)
    |> maybe_apply_filter(:only_asset_metrics, filters)
    |> maybe_apply_filter(:categorization, filters)
  end

  # Dropped only when every group the metric belongs to is hidden. A metric that
  # is also in a sellable group keeps its row there.
  defp reject_hidden_group_metrics(metrics) do
    Enum.reject(metrics, fn metric ->
      categories = metric.categories || []

      categories != [] and
        Enum.all?(categories, &(&1.group_name in @hidden_group_names))
    end)
  end

  # The page lists what the API will actually serve.
  #
  # `is_hidden` means "keep out of metric lists", so it is dropped here. A
  # `hard_deprecate_after` that has passed makes every request fail, so it is
  # dropped too - `Sanbase.Metric.available_metrics/0` normally does that already,
  # but it filters at refresh time into a cache with no TTL, so a date that passes
  # between refreshes leaves the metric listed. Filtering again here is what keeps
  # the page honest in that window, and it also catches a name that a code adapter
  # keeps advertising while the registry deprecates it.
  #
  # A metric that is only `is_deprecated` is deliberately kept: it still returns
  # data, with no end date, so it belongs in the inventory. Note that it is not in
  # any package - `Bundle.PackageSnapshot.sellable?/1` rejects the flag - so the
  # page shows it while nobody can buy it any more.
  defp reject_hidden_and_deprecated_metrics(metrics) do
    now = DateTime.utc_now()

    Enum.reject(metrics, fn metric ->
      metric[:is_hidden] == true or hard_deprecated?(metric[:hard_deprecate_after], now)
    end)
  end

  defp hard_deprecated?(%DateTime{} = deprecate_after, now),
    do: DateTime.before?(deprecate_after, now)

  defp hard_deprecated?(_deprecate_after, _now), do: false

  # "with" | "without" | "all". `only_with_docs` is the older boolean form of the
  # same thing - the page sends `docs`, links and saved exports may still send the
  # checkbox.
  defp maybe_apply_filter(metrics, :docs, %{"docs" => "with"}) do
    metrics
    |> Enum.filter(&(&1.docs != []))
  end

  defp maybe_apply_filter(metrics, :docs, %{"docs" => "without"}) do
    metrics
    |> Enum.filter(&(&1.docs == []))
  end

  defp maybe_apply_filter(metrics, :only_with_docs, %{"only_with_docs" => "on"}) do
    metrics
    |> Enum.filter(&(&1.docs != []))
  end

  defp maybe_apply_filter(metrics, :only_intraday_metrics, %{"only_intraday_metrics" => "on"}) do
    metrics
    |> Enum.filter(&(&1.frequency_seconds < 86_400))
  end

  defp maybe_apply_filter(metrics, :match_metric_name, %{"match_metric_name" => query})
       when query != "" do
    query = String.downcase(query)

    metrics
    |> Enum.filter(
      &(String.contains?(&1.metric, query) or String.contains?(&1.internal_name, query))
    )
  end

  defp maybe_apply_filter(metrics, :metric_supports_asset, %{"metric_supports_asset" => str})
       when str != "" do
    metrics
    |> Enum.filter(&Enum.member?(&1.available_assets, str))
  end

  defp maybe_apply_filter(metrics, :only_asset_metrics, %{"only_asset_metrics" => "on"}) do
    metrics
    |> Enum.filter(&(&1.available_assets != [] and :slug in &1.available_selectors))
  end

  defp maybe_apply_filter(metrics, :categorization, filters) do
    category_id = normalize_filter_id(Map.get(filters, "category_id"))
    group_id = normalize_filter_id(Map.get(filters, "group_id"))

    if category_id == :all and group_id == :all do
      metrics
    else
      Enum.filter(metrics, &matches_categorization?(&1.categories || [], category_id, group_id))
    end
  end

  defp maybe_apply_filter(metrics, _, _), do: metrics

  defp matches_categorization?(_categories, :all, :all), do: true

  defp matches_categorization?(categories, :none, _group_id), do: categories == []

  defp matches_categorization?(categories, :all, :none) do
    Enum.any?(categories, &is_nil(&1.group_id))
  end

  defp matches_categorization?(categories, category_id, :all) when is_integer(category_id) do
    Enum.any?(categories, &(&1.category_id == category_id))
  end

  defp matches_categorization?(categories, category_id, :none) when is_integer(category_id) do
    Enum.any?(categories, &(&1.category_id == category_id and is_nil(&1.group_id)))
  end

  defp matches_categorization?(categories, :all, group_id) when is_integer(group_id) do
    Enum.any?(categories, &(&1.group_id == group_id))
  end

  defp matches_categorization?(categories, category_id, group_id)
       when is_integer(category_id) and is_integer(group_id) do
    Enum.any?(categories, &(&1.category_id == category_id and &1.group_id == group_id))
  end

  defp normalize_filter_id(nil), do: :all
  defp normalize_filter_id(""), do: :all
  defp normalize_filter_id("all"), do: :all
  defp normalize_filter_id("none"), do: :none

  defp normalize_filter_id(id) when is_binary(id) do
    case Integer.parse(id) do
      {int, ""} -> int
      _ -> :all
    end
  end

  defp normalize_filter_id(id) when is_integer(id), do: id
  defp normalize_filter_id(_), do: :all

  defp metric_to_available_slugs_maps() do
    Sanbase.Repo.all(__MODULE__)
    |> Map.new(&{&1.metric, &1.available_slugs})
  end

  @doc ~s"""
  Map every public metric name to the list of categorizations (category and
  group names, ids and display orders) it is mapped to. Registry mappings are
  expanded to all the names the registry row resolves to. Metrics that are not
  mapped anywhere are absent from the map.
  """
  def metric_to_categories_map() do
    alias Sanbase.Metric.Category.MetricCategoryMapping
    alias Sanbase.Metric.Registry

    mappings = MetricCategoryMapping.list_all()

    registry_id_to_public_names =
      mappings
      |> Enum.map(& &1.metric_registry_id)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Registry.by_ids()
      |> Enum.reduce(%{}, fn registry, acc ->
        Map.put(acc, registry.id, resolved_public_names(registry))
      end)

    Enum.reduce(mappings, %{}, fn mapping, acc ->
      categorization = %{
        category_id: mapping.category_id,
        category_name: mapping.category && mapping.category.name,
        category_display_order: mapping.category && mapping.category.display_order,
        group_id: mapping.group_id,
        group_name: mapping.group && mapping.group.name,
        group_display_order: mapping.group && mapping.group.display_order,
        display_order: mapping.display_order
      }

      public_names =
        cond do
          mapping.metric_registry_id ->
            Map.get(registry_id_to_public_names, mapping.metric_registry_id, [])

          is_binary(mapping.metric) ->
            [mapping.metric]

          true ->
            []
        end

      Enum.reduce(public_names, acc, fn name, inner_acc ->
        Map.update(inner_acc, name, [categorization], fn existing ->
          if Enum.any?(
               existing,
               &(&1.category_id == categorization.category_id and
                   &1.group_id == categorization.group_id)
             ) do
            existing
          else
            [categorization | existing]
          end
        end)
      end)
    end)
  end

  # One broken template must not break every page built on the taxonomy: it is
  # logged and its names are left out, as the registry adapter does.
  defp resolved_public_names(registry) do
    registry
    |> Sanbase.Metric.Registry.resolve_registry()
    |> Enum.map(& &1.metric)
  rescue
    error ->
      Logger.warning(
        "[AvailableMetrics] Cannot resolve metric registry row #{registry.id}: " <>
          Exception.message(error)
      )

      []
  end
end

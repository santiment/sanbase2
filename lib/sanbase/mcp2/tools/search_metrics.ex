defmodule Sanbase.MCP2.Tools.SearchMetrics do
  @moduledoc """
  Find metrics across the whole Santiment catalog by meaning, name, category or asset.

  Use it when the user describes what they want in words ("exchange outflows"), when a
  guessed metric name failed, or to browse a category. It returns metric names and
  metadata, never metric values.

  With no arguments it returns the categories and groups with the number of metrics in
  each. Variants of one metric (lookback, change window, holder band, social source) are
  collapsed into one row that lists them. An exact metric name is always the first row.
  """

  use Anubis.Server.Component, type: :tool

  alias Sanbase.MCP2.AssetResolver
  alias Sanbase.MCP2.Catalog.MetricIndex
  alias Sanbase.MCP2.Catalog.MetricSearch
  alias Sanbase.MCP2.Error
  alias Sanbase.MCP2.Response

  @tool "search_metrics"
  @default_limit 10
  @max_limit 50
  @max_query_length 200
  @max_variants_shown 6
  @closest_families 3
  @selector_types ~w(any asset text source address label ecosystem contract_address holders_count)

  # The argument name on the left, the selectors of the metric on the right.
  @selectors_by_type %{
    "asset" => [:slug],
    "text" => [:text],
    "source" => [:source],
    "address" => [:address, :blockchain_address],
    "label" => [:label, :owner, :label_fqn, :label_fqns],
    "ecosystem" => [:ecosystem],
    "contract_address" => [:contract_address],
    "holders_count" => [:holders_count]
  }

  def name(), do: @tool

  @impl true
  def annotations() do
    %{
      "title" => "Search Metrics",
      "readOnlyHint" => true,
      "idempotentHint" => true,
      "destructiveHint" => false,
      "openWorldHint" => false
    }
  end

  schema do
    field(:query, :string,
      description:
        "Free text or a partial metric name, 2-200 characters. Example: exchange inflow"
    )

    field(:categories, {:list, :string},
      description: "Keep only these categories. Call without arguments to list them."
    )

    field(:groups, {:list, :string},
      description: "Keep only these groups. Call without arguments to list them."
    )

    field(:asset, :string,
      description:
        "Keep only metrics that have data for this asset (slug, or an unambiguous ticker). Example: ethereum"
    )

    field(:selector_type, :enum,
      type: :string,
      values: @selector_types,
      description: "Keep only metrics that accept this kind of selector. Default: any"
    )

    field(:resolution, :enum,
      type: :string,
      values: ~w(any intraday daily),
      description: "Keep only intraday metrics (finer than 1d) or daily ones. Default: any"
    )

    field(:collapse_variants, :boolean,
      description: "One row per metric family with its variants listed. Default: true"
    )

    field(:include_deprecated, :boolean,
      description: "Include deprecated metrics. Default: false"
    )

    field(:limit, :integer, description: "Rows to return, 1-50. Default: 10")
    field(:offset, :integer, description: "Rows to skip. Default: 0")
  end

  @impl true
  def execute(params, frame) do
    params = Map.reject(params, fn {_key, value} -> value in [nil, "", []] end)
    entries = MetricIndex.visible_entries(frame.assigns.current_user.metric_access_level)

    with {:ok, params} <- validate_params(params, entries),
         {:ok, params} <- resolve_asset(params),
         {:ok, asset_metrics} <- asset_metrics(params, frame) do
      Response.ok(search(entries, asset_metrics, params), frame)
    else
      {:error, %Error{} = error} -> Response.error(error, frame)
    end
  end

  # Validation

  defp validate_params(params, entries) do
    params =
      Map.merge(%{limit: @default_limit, offset: 0, collapse_variants: true}, params)

    with :ok <- validate_query(params[:query]),
         :ok <- validate_range(:limit, params.limit, 1, @max_limit),
         :ok <- validate_range(:offset, params.offset, 0, nil),
         {:ok, categories} <-
           validate_names(:unknown_category, params[:categories], entries, :category),
         {:ok, groups} <- validate_names(:unknown_group, params[:groups], entries, :group) do
      {:ok, Map.merge(params, %{categories: categories, groups: groups})}
    end
  end

  defp validate_query(nil), do: :ok

  defp validate_query(query) do
    if String.length(String.trim(query)) in 2..@max_query_length,
      do: :ok,
      else:
        {:error,
         Error.permanent(:invalid_argument, "query must be 2-#{@max_query_length} characters.")}
  end

  defp validate_range(_field, value, min, max)
       when value >= min and (is_nil(max) or value <= max),
       do: :ok

  defp validate_range(field, value, min, max) do
    allowed = if max, do: "between #{min} and #{max}", else: "at least #{min}"
    {:error, Error.permanent(:invalid_argument, "#{field} must be #{allowed}, got #{value}.")}
  end

  # Names are matched without case and returned the way the catalog spells them.
  defp validate_names(_code, nil, _entries, _field), do: {:ok, nil}

  defp validate_names(code, names, entries, field) do
    known = entries |> Enum.map(&Map.get(&1, field)) |> Enum.reject(&is_nil/1) |> Enum.uniq()
    by_downcased = Map.new(known, &{String.downcase(&1), &1})

    case Enum.reject(names, &Map.has_key?(by_downcased, String.downcase(&1))) do
      [] ->
        {:ok, Enum.map(names, &Map.fetch!(by_downcased, String.downcase(&1)))}

      [unknown | _] ->
        hint =
          case Error.closest(unknown, known) do
            [] when field == :category -> "Categories: #{known |> Enum.sort() |> Enum.join(", ")}"
            [] -> "Call search_metrics without arguments to list the #{field} names."
            closest -> "Did you mean: #{Enum.join(closest, ", ")}?"
          end

        {:error, Error.permanent(code, "\"#{unknown}\" is not a #{field}.", [hint])}
    end
  end

  defp resolve_asset(%{asset: asset} = params) do
    with {:ok, slug, note} <- AssetResolver.resolve(asset),
         do: {:ok, Map.merge(params, %{asset: slug, asset_note: note})}
  end

  defp resolve_asset(params), do: {:ok, params}

  defp asset_metrics(%{asset: slug}, frame) do
    access_level = frame.assigns.current_user.metric_access_level

    case Sanbase.Metric.available_metrics_for_selector(%{slug: slug},
           user_metric_access_level: access_level
         ) do
      {:ok, metrics} -> {:ok, {slug, MapSet.new(metrics), :complete}}
      # Some of the metric sources did not answer
      {:nocache, {:ok, metrics}} -> {:ok, {slug, MapSet.new(metrics), :partial}}
      _error -> {:error, asset_metrics_error(slug)}
    end
  end

  defp asset_metrics(_params, _frame), do: {:ok, nil}

  defp asset_metrics_error(slug) do
    Error.transient(:upstream_error, "Could not load the metrics of #{slug}.", [
      "Retry, or search without asset."
    ])
  end

  # Search

  defp search(entries, asset_metrics, params) do
    filtered = Enum.filter(entries, &matches_facets?(&1, params))
    available = filter_by_asset(filtered, asset_metrics)

    if catalog_map?(params),
      do: render_catalog_map(available),
      else: render_search(available, filtered, asset_metrics, params)
  end

  defp catalog_map?(params) do
    facets = [:query, :categories, :groups, :asset, :selector_type, :resolution]
    Enum.all?(facets, &(params[&1] in [nil, "any"]))
  end

  defp matches_facets?(entry, params) do
    (params[:include_deprecated] == true or not entry.deprecated?) and
      (is_nil(params.categories) or entry.category in params.categories) and
      (is_nil(params.groups) or entry.group in params.groups) and
      matches_selector_type?(entry, params[:selector_type]) and
      matches_resolution?(entry, params[:resolution])
  end

  defp matches_selector_type?(_entry, type) when type in [nil, "any"], do: true

  defp matches_selector_type?(entry, type),
    do: Enum.any?(Map.fetch!(@selectors_by_type, type), &(&1 in entry.selectors))

  defp matches_resolution?(_entry, resolution) when resolution in [nil, "any"], do: true
  defp matches_resolution?(entry, "intraday"), do: entry.intraday?
  defp matches_resolution?(entry, "daily"), do: not entry.intraday?

  defp filter_by_asset(entries, nil), do: entries

  defp filter_by_asset(entries, {_slug, metrics, _}),
    do: Enum.filter(entries, &(&1.metric in metrics))

  defp hits(entries, params) do
    ranked =
      case params[:query] do
        nil -> Enum.map(entries, &{&1, 0.0})
        query -> MetricSearch.rank(entries, query)
      end

    if params.collapse_variants,
      do: MetricSearch.collapse(ranked, entries),
      else: Enum.map(ranked, fn {entry, score} -> %{entry: entry, variants: [], score: score} end)
  end

  # Rendering

  defp render_search(available, filtered, asset_metrics, params) do
    case hits(available, params) do
      [] -> render_no_results(available, filtered, asset_metrics, params)
      hits -> render_hits(hits, available, asset_metrics, params)
    end
  end

  defp render_hits(hits, entries, asset_metrics, params) do
    total = length(hits)
    page = Enum.slice(hits, params.offset, params.limit)
    names = MapSet.new(entries, & &1.metric)
    kind = if params.collapse_variants, do: "families", else: "metrics"
    order = if params[:query], do: "ranked by relevance", else: "ordered by name"

    Response.render(
      header(params, asset_metrics) ++ ["#{length(page)} of #{total} #{kind}", order],
      Enum.map(page, &render_hit(&1, names)),
      [
        params[:asset_note],
        if(page == [], do: "offset #{params.offset} is past the last row"),
        Response.next_offset(params.offset, length(page), total),
        ignored_words_note(entries, params[:query]),
        partial_note(asset_metrics)
      ]
    )
  end

  defp render_no_results(available, filtered, asset_metrics, params) do
    header = header(params, asset_metrics) ++ ["0 results"]

    body =
      case {asset_metrics, params[:query]} do
        {{slug, _, _}, query} when is_binary(query) ->
          [
            "no metrics matching \"#{query}\" have data for #{slug}",
            closest_with_data(available, filtered, query, slug),
            coverage(slug, available)
          ]

        {{slug, _, _}, nil} ->
          "no metrics that pass the filters have data for #{slug}"

        {nil, _query} ->
          [
            "no metrics match",
            closest_names(available, params[:query]),
            category_counts(available)
          ]
      end

    Response.render(header, body, [params[:asset_note], partial_note(asset_metrics)])
  end

  # The families that match the query but have no data for the asset say what the caller
  # is after: suggest families from the same groups that do have data.
  defp closest_with_data(available, filtered, query, slug) do
    matching = filtered |> MetricSearch.rank(query) |> Enum.map(&elem(&1, 0))
    groups = matching |> Enum.map(&{&1.category, &1.group}) |> Enum.uniq()
    by_group = Enum.group_by(available, &{&1.category, &1.group})

    case groups |> Enum.flat_map(&Map.get(by_group, &1, [])) |> families() do
      [] -> []
      families -> ["closest with #{slug} data:" | Enum.map(families, &"- #{render_title(&1)}")]
    end
  end

  defp families(entries) do
    entries
    |> Enum.map(&{&1, 0.0})
    |> MetricSearch.collapse(entries)
    |> Enum.take(@closest_families)
    |> Enum.map(& &1.entry)
  end

  defp closest_names(_entries, nil), do: []

  defp closest_names(entries, query) do
    name = query |> String.trim() |> String.replace(~r/\s+/, "_")

    case Error.closest(name, Enum.map(entries, & &1.metric), @closest_families) do
      [] -> []
      names -> "closest names: #{Enum.join(names, ", ")}"
    end
  end

  defp coverage(slug, entries), do: "#{slug} coverage: #{counts_by_category(entries)}"

  defp category_counts([]), do: []
  defp category_counts(entries), do: "categories: #{counts_by_category(entries)}"

  defp counts_by_category(entries) do
    entries
    |> Enum.frequencies_by(&category_name/1)
    |> Enum.sort_by(fn {name, count} -> {-count, name} end)
    |> Enum.map_join(" · ", fn {name, count} -> "#{name} #{count}" end)
  end

  defp render_catalog_map(entries) do
    body =
      entries
      |> Enum.group_by(&category_name/1)
      |> Enum.sort_by(fn {name, in_category} -> {-length(in_category), name} end)
      |> Enum.map(fn {name, in_category} ->
        groups =
          in_category
          |> Enum.frequencies_by(&(&1.group || "Other"))
          |> Enum.sort_by(fn {group, count} -> {-count, group} end)
          |> Enum.map_join(", ", fn {group, count} -> "#{group} (#{count})" end)

        "- **#{name}** (#{length(in_category)}): #{groups}"
      end)

    Response.render([@tool, "catalog map", "#{length(entries)} metrics"], body, [
      "Pass query to search, or categories / groups to browse."
    ])
  end

  defp header(params, asset_metrics) do
    [
      @tool,
      if(params[:query], do: "query=#{inspect(params.query)}"),
      with({slug, _, _} <- asset_metrics, do: "asset=#{slug}")
    ]
  end

  defp ignored_words_note(_entries, nil), do: nil

  defp ignored_words_note(entries, query) do
    case MetricSearch.unmatched_words(entries, query) do
      [] -> nil
      words -> "ignored, no metric here matches: #{Enum.join(words, ", ")}"
    end
  end

  defp partial_note({slug, _, :partial}),
    do: "Some metric sources did not answer, so metrics of #{slug} may be missing. Retry later."

  defp partial_note(_asset_metrics), do: nil

  defp render_hit(%{entry: entry, variants: variants}, names) do
    [
      "- #{render_title(entry)}",
      entry.description.summary,
      render_currency_pair(entry, names),
      render_required_selectors(entry),
      render_variants(variants)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n  ")
  end

  defp render_title(entry) do
    taxonomy = [category_name(entry), entry.group] |> Enum.reject(&is_nil/1) |> Enum.join("/")

    [
      "**#{entry.metric}** (#{entry.name})",
      taxonomy,
      entry.min_interval && "min #{entry.min_interval}",
      entry.description.unit && "unit: #{entry.description.unit}",
      if(entry.deprecated?, do: "deprecated")
    ]
    |> Enum.reject(&(&1 in [nil, false]))
    |> Enum.join(" · ")
  end

  # Mixing up the token amount and its USD value gives a wrong answer, so each of the
  # two names the other.
  defp render_currency_pair(%{metric: metric}, names) do
    usd = metric <> "_usd"
    native = String.replace_suffix(metric, "_usd", "")

    cond do
      usd in names -> "differs from: #{usd} (valued in USD)"
      native != metric and native in names -> "differs from: #{native} (not valued in USD)"
      true -> nil
    end
  end

  defp render_required_selectors(%{required_selectors: required}) do
    case Enum.reject(required, &(&1 == [:slug])) do
      [] ->
        nil

      extra ->
        "requires selector: #{Enum.map_join(extra, ", ", &Enum.join(&1, "|"))}. " <>
          "Complete it with describe_metrics."
    end
  end

  defp render_variants([]), do: nil

  defp render_variants(variants) do
    shown = variants |> Enum.take(@max_variants_shown) |> Enum.map_join(", ", & &1.metric)

    case length(variants) - @max_variants_shown do
      more when more > 0 ->
        "variants: #{shown} (+#{more} more, collapse_variants=false lists all)"

      _ ->
        "variants: #{shown}"
    end
  end

  defp category_name(entry), do: entry.category || "Uncategorized"
end

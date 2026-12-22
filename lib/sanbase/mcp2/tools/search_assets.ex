defmodule Sanbase.MCP2.Tools.SearchAssets do
  @moduledoc """
  Find assets by name, ticker, slug or contract address, or list the names other tools
  take as arguments: market segments, ecosystems, exchanges and watchlists.

  Use it to get the slug of an asset, or the assets of a segment, an ecosystem or a chain,
  or those that have data for a metric. For what one asset is, use get_asset_profile.

  With no arguments it returns how many assets, segments, ecosystems, exchanges and
  watchlists there are and the biggest of them.
  """

  use Anubis.Server.Component, type: :tool

  alias Sanbase.MCP2.AssetResolver
  alias Sanbase.MCP2.Catalog.AssetIndex
  alias Sanbase.MCP2.Catalog.AssetSearch
  alias Sanbase.MCP2.Catalog.EntityLists
  alias Sanbase.MCP2.Catalog.MetricIndex
  alias Sanbase.MCP2.Csv
  alias Sanbase.MCP2.Error
  alias Sanbase.MCP2.Query.Names
  alias Sanbase.MCP2.Response
  alias Sanbase.Metric

  require Logger, warn: false

  @tool "search_assets"
  @default_limit 10
  @max_limit 100
  @max_query_length 100
  @overview_values 10
  @asset_filters [:asset_type, :market_segments, :ecosystems, :infrastructure, :has_metric, :sort]
  @columns ~w(slug name ticker type rank)

  def name(), do: @tool

  @impl true
  def annotations() do
    %{
      "title" => "Search Assets",
      "readOnlyHint" => true,
      "idempotentHint" => true,
      "destructiveHint" => false,
      "openWorldHint" => false
    }
  end

  schema do
    field(:query, :string,
      description:
        "Name, ticker, slug or contract address, or a part of a name, 1-100 characters. " <>
          "With list_kind: a part of the listed name. Example: eth"
    )

    field(:asset_type, :enum,
      type: :string,
      values: ~w(any crypto non_crypto group),
      description:
        "crypto, non_crypto (stocks, commodities, indices) or group (total_market and similar). " <>
          "Default: any"
    )

    field(:list_kind, :enum,
      type: :string,
      values: ~w(segments ecosystems exchanges watchlists),
      description:
        "List these names instead of assets. watchlists are your own and the public ones. " <>
          "Combines only with query, limit and offset."
    )

    field(:market_segments, {:list, :string},
      description: "Keep only assets in any of these segments. Example: DeFi"
    )

    field(:ecosystems, {:list, :string},
      description: "Keep only assets in any of these ecosystems. Example: ethereum"
    )

    field(:infrastructure, :string,
      description: "Keep only assets on this chain, by its code. Example: ETH"
    )

    field(:has_metric, :string,
      description: "Keep only assets that have data for this metric. Example: mvrv_usd"
    )

    field(:sort, :enum,
      type: :string,
      values: ~w(relevance rank),
      description: "relevance (needs query) or market-cap rank. Default: relevance"
    )

    field(:limit, :integer, description: "Rows to return, 1-100. Default: 10")
    field(:offset, :integer, description: "Rows to skip. Default: 0")
  end

  @impl true
  def execute(params, frame) do
    params =
      params
      |> Map.reject(fn {_key, value} -> value in [nil, "", []] end)
      |> then(&Map.merge(%{limit: @default_limit, offset: 0}, &1))

    user = frame.assigns.current_user

    with :ok <- validate(params),
         {:ok, text} <- respond(params, user) do
      Response.ok(text, frame)
    else
      {:error, %Error{} = error} -> Response.error(error, frame)
    end
  end

  # Arguments

  defp validate(params) do
    query = params[:query]

    cond do
      query && String.length(String.trim(query)) not in 1..@max_query_length ->
        invalid("query must be 1-#{@max_query_length} characters.")

      params.limit not in 1..@max_limit ->
        invalid("limit must be between 1 and #{@max_limit}, got #{params.limit}.")

      params.offset < 0 ->
        invalid("offset must be at least 0, got #{params.offset}.")

      params[:list_kind] && Enum.any?(@asset_filters, &is_map_key(params, &1)) ->
        invalid("list_kind combines only with query, limit and offset.")

      true ->
        :ok
    end
  end

  defp invalid(message), do: {:error, Error.permanent(:invalid_argument, message)}

  defp respond(%{list_kind: kind} = params, user), do: list(kind, params, user)

  defp respond(params, user) do
    if Enum.any?([:query | @asset_filters], &is_map_key(params, &1)),
      do: search(params, user),
      else: {:ok, overview(user)}
  end

  # Search

  defp search(params, user) do
    with {:ok, segments} <- known(params[:market_segments], :segments),
         {:ok, ecosystems} <- known(params[:ecosystems], :ecosystems),
         {:ok, infrastructure} <- known(List.wrap(params[:infrastructure]), :infrastructure),
         {:ok, with_metric} <- slugs_with_metric(params[:has_metric], user) do
      assets =
        Enum.filter(AssetIndex.assets(), fn asset ->
          of_type?(asset, params[:asset_type]) and any_in?(asset.segments, segments) and
            any_in?(asset.ecosystems, ecosystems) and
            any_in?([asset.infrastructure], infrastructure) and
            (is_nil(with_metric) or asset.slug in with_metric)
        end)

      {:ok, render_search(hits(assets, params), params)}
    end
  end

  defp of_type?(_asset, type) when type in [nil, "any"], do: true
  defp of_type?(asset, type), do: to_string(asset.type) == type

  defp any_in?(_values, []), do: true
  defp any_in?(values, wanted), do: Enum.any?(values, &(&1 in wanted))

  # The index is ordered by rank
  defp hits(assets, %{query: query} = params) do
    hits = AssetSearch.rank(assets, query)

    if params[:sort] == "rank",
      do: Enum.sort_by(hits, fn {asset, _} -> {is_nil(asset.rank), asset.rank, asset.slug} end),
      else: resolved_first(hits, query)
  end

  defp hits(assets, _params), do: Enum.map(assets, &{&1, nil})

  # The asset the other tools take for the same text, also when others match it exactly
  defp resolved_first(hits, query) do
    case AssetResolver.resolve(query) do
      {:ok, slug, _note} ->
        {resolved, others} = Enum.split_with(hits, fn {asset, _} -> asset.slug == slug end)
        resolved ++ others

      {:error, _} ->
        hits
    end
  end

  # Names are matched without case and returned the way the catalog spells them
  defp known(names, _kind) when names in [nil, []], do: {:ok, []}

  defp known(names, kind) do
    by_downcased = Map.new(names_of(kind), &{String.downcase(&1), &1})

    case Enum.reject(names, &is_map_key(by_downcased, String.downcase(&1))) do
      [] ->
        {:ok, Enum.map(names, &Map.fetch!(by_downcased, String.downcase(&1)))}

      [unknown | _] ->
        {:error, unknown_name(kind, unknown, Map.values(by_downcased))}
    end
  end

  defp names_of(:infrastructure), do: Enum.map(EntityLists.infrastructures(), &elem(&1, 0))
  defp names_of(kind), do: Enum.map(EntityLists.counts(kind), &elem(&1, 0))

  defp unknown_name(kind, unknown, known) do
    {code, title} =
      case kind do
        :segments -> {:unknown_segment, "a market segment"}
        :ecosystems -> {:unknown_ecosystem, "an ecosystem"}
        :infrastructure -> {:unknown_infrastructure, "an infrastructure code"}
      end

    hint =
      case Error.closest(unknown, known) do
        [] when kind == :infrastructure ->
          "The most used codes: #{:infrastructure |> names_of() |> Enum.take(@overview_values) |> Enum.join(", ")}"

        [] ->
          "List them with search_assets(list_kind=\"#{kind}\")."

        closest ->
          "Did you mean: #{Enum.join(closest, ", ")}?"
      end

    Error.permanent(code, "#{inspect(unknown)} is not #{title}.", [hint])
  end

  defp slugs_with_metric(nil, _user), do: {:ok, nil}

  defp slugs_with_metric(metric, user) do
    known = Enum.map(MetricIndex.visible_entries(user.metric_access_level), & &1.metric)
    metric = Names.canonical_metric(metric, known)

    if metric in known do
      load_slugs_with_metric(metric)
    else
      hint =
        case Error.closest(metric, known, 3) do
          [] -> "Find the name with search_metrics."
          closest -> "Did you mean: #{Enum.join(closest, ", ")}?"
        end

      {:error, Error.permanent(:unknown_metric, "#{inspect(metric)} is not a metric.", [hint])}
    end
  end

  defp load_slugs_with_metric(metric) do
    with {:ok, projects} <- Metric.available_slugs(metric),
         {:ok, groups} <- Metric.available_group_slugs(metric),
         {:ok, non_crypto} <- Metric.available_non_crypto_asset_slugs(metric) do
      {:ok, MapSet.new(projects ++ groups ++ non_crypto)}
    else
      error ->
        Logger.warning("[MCP2] No assets of #{metric}: #{inspect(error)}")

        {:error,
         Error.transient(:upstream_error, "Could not load the assets of #{metric}.", [
           "Retry, or search without has_metric."
         ])}
    end
  end

  defp render_search([], params) do
    note =
      if Enum.any?(@asset_filters, &is_map_key(params, &1)) and params[:query],
        do: "Search with the query alone to see if the filters leave the asset out."

    Response.render(header(params, 0, 0, nil), "no assets match", [note])
  end

  defp render_search(hits, params) do
    total = length(hits)
    page = Enum.slice(hits, params.offset, params.limit)
    query = params[:query]

    order =
      if query && params[:sort] != "rank",
        do: "relevance, then market-cap rank",
        else: "market-cap rank"

    rows =
      for {asset, matched} <- page do
        row = [asset.slug, asset.name, asset.ticker, type(asset), asset.rank]
        if query, do: row ++ [matched], else: row
      end

    columns = if query, do: @columns ++ ["matched"], else: @columns

    Response.render(
      header(params, length(page), total, order),
      if(page == [], do: [], else: Csv.lines(columns, rows)),
      [
        past_the_end(page, params),
        Response.next_offset(params.offset, length(page), total),
        query && resolution_note(query)
      ]
    )
  end

  defp header(params, shown, total, order) do
    filters =
      for key <- [:asset_type, :market_segments, :ecosystems, :infrastructure, :has_metric],
          value = params[key],
          do: "#{key}=#{value |> List.wrap() |> Enum.join("|")}"

    [@tool, params[:query] && "query=#{inspect(params.query)}"] ++
      filters ++ ["#{shown} of #{total}", order]
  end

  defp type(%{subtype: nil, type: type}), do: to_string(type)
  defp type(%{subtype: subtype, type: type}), do: "#{type} (#{subtype})"

  # What the other tools do with the same text
  defp resolution_note(query) do
    case AssetResolver.resolve(query) do
      {:ok, slug, _note} ->
        "#{inspect(query)} as an asset argument of the other tools is #{slug}."

      {:error, %Error{code: :ambiguous_asset}} ->
        "#{inspect(query)} is ambiguous, pass one of the slugs to the other tools."

      {:error, _} ->
        nil
    end
  end

  defp past_the_end([], params), do: "offset #{params.offset} is past the last row"
  defp past_the_end(_page, _params), do: nil

  # Lists

  defp list("exchanges", params, _user) do
    case EntityLists.exchanges() do
      {:ok, exchanges} ->
        rows = for {name, chains} <- exchanges, do: [name, Enum.join(chains, " ")]

        note =
          "The names are values for the owner selector. " <>
            "describe_metrics lists the ones a metric has data for."

        {:ok, render_list(rows, ["exchange", "chains"], params, [note])}

      error ->
        Logger.warning("[MCP2] No exchanges: #{inspect(error)}")
        {:error, Error.transient(:upstream_error, "Could not load the exchanges.", ["Retry."])}
    end
  end

  defp list("watchlists", params, user) do
    rows =
      for watchlist <- EntityLists.watchlists(user.id) do
        [
          watchlist.name,
          watchlist.id,
          watchlist.slug,
          if(watchlist.own?, do: "you", else: "other"),
          if(watchlist.public?, do: "public", else: "private"),
          watchlist.size
        ]
      end

    columns = ~w(name id slug owner visibility assets)
    dynamic = "dynamic: the assets are picked by a rule and change with the data."
    dynamic? = Enum.any?(rows, &(List.last(&1) == :dynamic))
    {:ok, render_list(rows, columns, params, [if(dynamic?, do: dynamic)])}
  end

  defp list(kind, params, _user) do
    {field, column} =
      if kind == "segments", do: {:segments, "segment"}, else: {:ecosystems, "ecosystem"}

    rows = for {name, count} <- EntityLists.counts(field), do: [name, count]
    {:ok, render_list(rows, [column, "assets"], params, [])}
  end

  # The name is the first column
  defp render_list(rows, columns, params, notes) do
    query = params |> Map.get(:query, "") |> String.trim() |> String.downcase()
    matching = Enum.filter(rows, &(&1 |> hd() |> String.downcase() |> String.contains?(query)))
    page = Enum.slice(matching, params.offset, params.limit)
    total = length(matching)

    header = [
      @tool,
      params.list_kind,
      params[:query] && "query=#{inspect(params.query)}",
      "#{length(page)} of #{total}"
    ]

    case {matching, page} do
      {[], _} ->
        Response.render(header, "no #{params.list_kind} match", [])

      {_, []} ->
        Response.render(header, [], [past_the_end([], params)])

      _ ->
        notes = [Response.next_offset(params.offset, length(page), total) | notes]
        Response.render(header, Csv.lines(columns, page), notes)
    end
  end

  # Overview

  defp overview(user) do
    assets = AssetIndex.assets()
    {own, public} = Enum.split_with(EntityLists.watchlists(user.id), & &1.own?)
    types = Enum.frequencies_by(assets, & &1.type)

    body = [
      "assets: " <>
        Enum.map_join([:crypto, :non_crypto, :group], " · ", &"#{&1} #{Map.get(types, &1, 0)}"),
      counts_line("segments", EntityLists.counts(:segments)),
      counts_line("ecosystems", EntityLists.counts(:ecosystems)),
      counts_line("infrastructure", EntityLists.infrastructures()),
      exchanges_line(EntityLists.exchanges()),
      "your watchlists (#{length(own)}): " <> names(own, &"#{&1.name} (id #{&1.id})"),
      "public watchlists: #{length(public)}"
    ]

    Response.render([@tool, "overview"], body, [
      "Pass query to find an asset, or list_kind for a whole list."
    ])
  end

  defp counts_line(title, counts) do
    "#{title} (#{length(counts)}): " <>
      names(counts, fn {name, count} -> "#{name} (#{count})" end)
  end

  defp exchanges_line({:ok, exchanges}),
    do: "exchanges (#{length(exchanges)}): " <> names(exchanges, &elem(&1, 0))

  defp exchanges_line(error) do
    Logger.warning("[MCP2] No exchanges: #{inspect(error)}")
    "exchanges: could not be loaded, retry later"
  end

  defp names([], _title), do: "none"

  defp names(items, title) do
    more = if length(items) > @overview_values, do: ", ...", else: ""
    (items |> Enum.take(@overview_values) |> Enum.map_join(", ", title)) <> more
  end
end

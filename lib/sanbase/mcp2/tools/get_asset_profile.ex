defmodule Sanbase.MCP2.Tools.GetAssetProfile do
  @moduledoc """
  What an asset is, how it is classified, and a dated market snapshot.

  Use it when the user asks about a project in general, or before a deeper analysis. More
  sections come with include: links, contracts, development activity, the available data,
  the biggest holders and exchanges, and whether the asset is trending.

  Do not use it for time series or for how holdings change over time: a snapshot cannot
  show that.
  """

  use Anubis.Server.Component, type: :tool

  alias Sanbase.Knowledge.AcademyMetricDoc
  alias Sanbase.MCP2.AssetResolver
  alias Sanbase.MCP2.Catalog.AssetIndex
  alias Sanbase.MCP2.Catalog.AssetProfile
  alias Sanbase.MCP2.Csv
  alias Sanbase.MCP2.Error
  alias Sanbase.MCP2.Number
  alias Sanbase.MCP2.Response
  alias Sanbase.MCP2.TimeWindow
  alias Sanbase.Metric
  alias Sanbase.Model.LatestCoinmarketcapData
  alias Sanbase.Project

  @tool "get_asset_profile"
  @max_assets 5
  @max_assets_with_data 3
  @max_identity_length 600
  @max_contracts 10
  @default_sections ~w(identity classification market)
  @sections @default_sections ++ ~w(links contracts dev data whales trending)

  @links [
    website: :website_link,
    twitter: :twitter_link,
    github: :github_link,
    discord: :discord_link,
    telegram: :telegram_link,
    reddit: :reddit_link,
    blog: :blog_link,
    whitepaper: :whitepaper_link
  ]

  def name(), do: @tool

  @impl true
  def annotations() do
    %{
      "title" => "Get Asset Profile",
      "readOnlyHint" => true,
      "idempotentHint" => true,
      "destructiveHint" => false,
      "openWorldHint" => false
    }
  end

  schema do
    field(:assets, {:list, :string},
      required: true,
      description: "1-5 assets: slugs, or unambiguous tickers. Example: [\"arbitrum\"]"
    )

    field(:include, {:list, {:enum, @sections}},
      description:
        "Sections to return. dev needs from and to. data works with up to 3 assets. " <>
          "Default: identity, classification, market"
    )

    field(:from, :string,
      description:
        "Start of the dev window, required with dev. ISO 8601 UTC or utc_now-<duration>. " <>
          "Example: utc_now-30d"
    )

    field(:to, :string,
      description: "End of the dev window, not included, required with dev. Example: utc_now"
    )
  end

  @impl true
  def execute(params, frame) do
    sections =
      case params[:include] do
        empty when empty in [nil, []] -> @default_sections
        include -> Enum.filter(@sections, &(&1 in include))
      end

    with :ok <- validate_count(params.assets, sections),
         {:ok, window} <- window(sections, params),
         {:ok, slugs, notes} <- AssetResolver.resolve_all(params.assets) do
      assets = Enum.map(slugs, &AssetIndex.get/1)
      access_level = frame.assigns.current_user.metric_access_level
      Response.ok(profile(assets, sections, window, access_level, notes), frame)
    else
      {:error, %Error{} = error} -> Response.error(error, frame)
    end
  end

  # Arguments

  defp validate_count(assets, sections) do
    count = length(assets)

    cond do
      count not in 1..@max_assets ->
        invalid("assets must have 1-#{@max_assets} names, got #{count}.")

      "data" in sections and count > @max_assets_with_data ->
        invalid(
          "the data section works with up to #{@max_assets_with_data} assets, got #{count}."
        )

      true ->
        :ok
    end
  end

  defp invalid(message), do: {:error, Error.permanent(:invalid_argument, message)}

  defp window(sections, params) do
    if "dev" in sections,
      do: TimeWindow.parse(params[:from], params[:to]),
      else: {:ok, nil}
  end

  # Profile

  defp profile(assets, sections, window, access_level, notes) do
    records = AssetProfile.records(assets)
    projects = for {_slug, %Project{} = project} <- records, do: project
    market = if "market" in sections, do: AssetProfile.market(projects), else: %{}
    loaded = assets |> jobs(sections, window, access_level) |> AssetProfile.run()

    data = %{
      records: records,
      market: market,
      loaded: loaded,
      window: window,
      access_level: access_level,
      crypto_slugs: crypto_slugs(assets)
    }

    body =
      for asset <- assets do
        [title(asset) | Enum.map(sections, &render(&1, asset, data))]
      end

    count = length(assets)

    Response.render(
      [@tool, "#{count} #{if count == 1, do: "asset", else: "assets"}"],
      body,
      notes ++ section_notes(sections)
    )
  end

  defp jobs(assets, sections, window, access_level) do
    crypto = Enum.filter(assets, &(&1.type == :crypto))

    Enum.flat_map(sections, fn
      "dev" when crypto != [] ->
        [{:dev, crypto_slugs(assets), window}]

      "data" ->
        Enum.map(assets, &{:data, &1.slug, access_level})

      "whales" ->
        holders = Enum.filter(crypto, &AssetProfile.holders_supported?/1)
        Enum.map(holders, &{:holders, &1.slug}) ++ Enum.map(crypto, &{:exchanges, &1.slug})

      "trending" when crypto != [] ->
        [:trending]

      _ ->
        []
    end)
  end

  defp crypto_slugs(assets), do: for(%{type: :crypto, slug: slug} <- assets, do: slug)

  defp section_notes(sections) do
    [
      if("whales" in sections,
        do:
          "whales is a snapshot, it does not show how holdings developed over time. " <>
            "An empty change means that no balance was observed in the period."
      ),
      case @sections -- sections do
        [] -> nil
        more -> "More sections: include=[#{Enum.map_join(more, ", ", &inspect/1)}]"
      end
    ]
  end

  # Rendering

  defp title(asset) do
    type = if asset.subtype, do: "#{asset.type} (#{asset.subtype})", else: to_string(asset.type)
    ticker = if asset.ticker, do: " (#{asset.ticker})", else: ""

    ["## #{asset.slug} — #{asset.name}#{ticker}", type, asset.rank && "rank #{asset.rank}"]
    |> join()
  end

  defp render("identity", asset, data) do
    record = data.records[asset.slug]

    description =
      [record && Map.get(record, :long_description), record && record.description]
      |> Enum.find(&(is_binary(&1) and String.trim(&1) != ""))

    case description do
      nil ->
        "identity: no description"

      text ->
        "identity: " <> (text |> one_line() |> AcademyMetricDoc.shorten(@max_identity_length))
    end
  end

  defp render("classification", %{type: :crypto} = asset, _data) do
    "classification: " <>
      join([
        "infrastructure #{asset.infrastructure || "unknown"}",
        "segments: #{list(asset.segments)}",
        "ecosystems: #{list(asset.ecosystems)}"
      ])
  end

  defp render("classification", asset, _data),
    do: "classification: #{asset.type}#{asset.subtype && ", #{asset.subtype}"}"

  defp render("market", %{type: :crypto} = asset, data) do
    case data.market[asset.slug] do
      nil ->
        "market: no snapshot"

      {:stale, time} ->
        "market: no recent snapshot, the last one is from #{TimeWindow.format_minute(time)}"

      %LatestCoinmarketcapData{} = row ->
        "market (as of #{TimeWindow.format_minute(row.update_time)}): " <>
          join([
            row.price_usd && "price $#{Number.significant(row.price_usd)}",
            row.market_cap_usd && "market cap $#{Number.compact(row.market_cap_usd)}",
            row.volume_usd && "volume 24h $#{Number.compact(row.volume_usd)}",
            row.percent_change_24h && "24h #{Number.change(row.percent_change_24h)}%",
            row.percent_change_7d && "7d #{Number.change(row.percent_change_7d)}%"
          ])
    end
  end

  defp render("links", asset, data) do
    record = data.records[asset.slug]

    links =
      for {title, field} <- @links,
          link = record && Map.get(record, field),
          String.trim(link) != "",
          do: "#{title} #{one_line(link)}"

    "links: " <> if(links == [], do: "none", else: join(links))
  end

  defp render("contracts", %{type: :crypto} = asset, data) do
    case associated(data.records[asset.slug], :contract_addresses) do
      [] ->
        "contracts: none"

      contracts ->
        shown = Enum.map(Enum.take(contracts, @max_contracts), &contract/1)
        more = length(contracts) - @max_contracts
        ["contracts:", shown, if(more > 0, do: "- and #{more} more", else: [])]
    end
  end

  defp render("dev", %{type: :crypto} = asset, data) do
    {from, to} = data.window
    window = "#{TimeWindow.format(from)} to #{TimeWindow.format(to)}"

    case data.loaded[{:dev, data.crypto_slugs, data.window}] do
      :error ->
        failed("dev")

      {:ok, %{activity: activity, contributors: contributors}} ->
        metrics = "#{AssetProfile.dev_metric()} version #{Metric.default_version()}"

        case length(associated(data.records[asset.slug], :github_organizations)) do
          0 ->
            "dev (#{window}): no data, no GitHub organization is tracked for this asset"

          organizations ->
            "dev (#{window}): " <>
              join([
                "#{Number.format(activity[asset.slug] || 0)} events (#{metrics})",
                "#{Number.format(contributors[asset.slug] || 0)} contributors " <>
                  "(#{AssetProfile.dev_contributors_metric()})",
                # Somebody who works in two of them is counted twice
                if(organizations > 1, do: "summed over #{organizations} GitHub organizations")
              ])
        end
    end
  end

  defp render("data", asset, data) do
    case data.loaded[{:data, asset.slug, data.access_level}] do
      :error ->
        failed("data")

      {:ok, {[], _}} ->
        "data (as of now): no metrics"

      {:ok, {counts, status}} ->
        total = counts |> Enum.map(&elem(&1, 1)) |> Enum.sum()
        partial = if status == :partial, do: ", some sources did not answer", else: ""

        "data (as of #{TimeWindow.format_minute(DateTime.utc_now())}#{partial}): #{total} metrics · " <>
          Enum.map_join(counts, " · ", fn {name, count} -> "#{name} #{count}" end)
    end
  end

  defp render("whales", %{type: :crypto} = asset, data) do
    [
      render_holders(AssetProfile.holders_supported?(asset), data.loaded[{:holders, asset.slug}]),
      render_exchanges(data.loaded[{:exchanges, asset.slug}])
    ]
  end

  defp render("trending", %{type: :crypto} = asset, data) do
    case data.loaded[:trending] do
      :error ->
        failed("trending")

      {:ok, nil} ->
        "trending: no recent snapshot"

      {:ok, {datetime, words}} ->
        position =
          case AssetProfile.trending_position(words, asset) do
            nil -> "not in the top #{AssetProfile.trending_words()} trending words"
            position -> "position #{position} of the top #{AssetProfile.trending_words()} words"
          end

        "trending (as of #{TimeWindow.format_minute(datetime)}): #{position}"
    end
  end

  # The other sections have only crypto assets
  defp render(section, asset, _data), do: "#{section}: not available for #{asset.type} assets"

  defp render_holders(false, _result),
    do: "whales, top holders: not available, only assets on ETH are covered"

  defp render_holders(true, :error), do: failed("whales, top holders")

  defp render_holders(true, {:ok, :not_covered}),
    do: "whales, top holders: not available, no contract is known"

  defp render_holders(true, {:ok, nil}), do: "whales, top holders: no recent data"

  defp render_holders(true, {:ok, row}) do
    "whales, top #{AssetProfile.top_holders()} holders (as of #{TimeWindow.format(row.datetime)}): " <>
      "#{percent(row.in_top_holders_total)} of the supply, " <>
      "#{percent(row.in_exchanges)} on exchanges and #{percent(row.outside_exchanges)} outside"
  end

  defp render_exchanges(:error), do: failed("whales, exchanges")

  defp render_exchanges({:ok, :not_covered}),
    do: "whales, exchanges: not available, the chain of this asset is not covered"

  defp render_exchanges({:ok, []}) do
    "whales, exchanges: no balances observed in the last #{AssetProfile.exchanges_lookback_days()} days"
  end

  # An exchange without transfers has an old observation, so each row has its own time
  defp render_exchanges({:ok, rows}) do
    columns = ~w(exchange balance change_1d change_7d change_30d last_observed)

    [
      "whales, exchanges with the biggest labelled balance, in tokens:"
      | Csv.lines(
          columns,
          for row <- rows do
            [
              row.owner,
              Number.compact(row.balance),
              amount_change(row.balance_change1d),
              amount_change(row.balance_change7d),
              amount_change(row.balance_change30d),
              TimeWindow.format_minute(row.datetime)
            ]
          end
        )
    ]
  end

  defp amount_change(nil), do: nil
  defp amount_change(value) when value > 0, do: "+" <> Number.compact(value)
  defp amount_change(value), do: Number.compact(value)

  defp percent(value), do: "#{Number.format(Float.round(value / 1, 1))}%"

  defp contract(contract) do
    details =
      [contract.label, contract.decimals && "#{contract.decimals} decimals"]
      |> Enum.reject(&(&1 in [nil, ""]))

    "- #{contract.address}" <> if(details == [], do: "", else: " (#{Enum.join(details, ", ")})")
  end

  defp associated(nil, _field), do: []
  defp associated(record, field), do: Map.fetch!(record, field)

  defp failed(section), do: "#{section}: could not be loaded, retry later"

  defp list([]), do: "none"
  defp list(names), do: Enum.join(names, ", ")

  defp join(parts), do: parts |> Enum.reject(&is_nil/1) |> Enum.join(" · ")

  defp one_line(text), do: text |> String.trim() |> String.replace(~r/\s+/, " ")
end

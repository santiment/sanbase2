defmodule Sanbase.MCP2.Query.Universe do
  @moduledoc """
  The assets a screen looks at. All conditions have to hold.

  Only crypto assets, because ranks and market caps compare only them. The copies of a token
  on other chains are left out, they would rank next to the token itself, unless they are
  asked for by name or are in the watchlist.
  """

  import Ecto.Query

  alias Sanbase.MCP2.AssetResolver
  alias Sanbase.MCP2.Catalog.AssetIndex
  alias Sanbase.MCP2.Error
  alias Sanbase.MCP2.Number
  alias Sanbase.MCP2.Query.Names
  alias Sanbase.Model.LatestCoinmarketcapData
  alias Sanbase.Project
  alias Sanbase.Repo

  @max_assets 200

  @type t :: %{assets: [AssetIndex.asset()], description: String.t(), notes: [String.t()]}

  @spec resolve(map(), number() | nil, pos_integer()) :: {:ok, t()} | {:error, Error.t()}
  def resolve(conditions, min_volume_usd, user_id) do
    initial = %{assets: crypto_assets(), description: [], notes: []}

    with {:ok, universe} <- apply_all(conditions, initial, user_id) do
      universe = universe |> drop_copies(conditions) |> min_volume(min_volume_usd)

      description =
        case Enum.reverse(universe.description) do
          [] -> "all crypto assets"
          parts -> Enum.join(parts, " and ")
        end

      if universe.assets == [],
        do: {:error, Error.permanent(:invalid_argument, "no assets match #{description}.")},
        else: {:ok, %{universe | description: description}}
    end
  end

  defp crypto_assets(), do: Enum.filter(AssetIndex.assets(), &(&1.type == :crypto))

  defp apply_all(conditions, universe, user_id) do
    Enum.reduce_while(conditions, {:ok, universe}, fn {field, value}, {:ok, universe} ->
      case condition(field, value, user_id) do
        {:ok, keep?, notes} ->
          text = "#{field}=[#{value |> List.wrap() |> Enum.join(", ")}]"

          {:cont,
           {:ok,
            %{
              assets: Enum.filter(universe.assets, keep?),
              description: [short(field, value) || text | universe.description],
              notes: universe.notes ++ notes
            }}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  defp short(:assets, assets) when length(assets) > 10, do: "#{length(assets)} given assets"
  defp short(_field, _value), do: nil

  defp condition(:assets, assets, _user_id) when length(assets) > @max_assets do
    invalid("universe.assets can have at most #{@max_assets} assets, got #{length(assets)}.")
  end

  defp condition(:assets, assets, _user_id) do
    with {:ok, slugs, notes} <- AssetResolver.resolve_all(assets) do
      case Enum.reject(slugs, &(AssetIndex.get(&1).type == :crypto)) do
        [] ->
          one_of(slugs, notes)

        others ->
          invalid("only crypto assets can be screened, not #{Enum.join(others, ", ")}.", [
            "Use fetch_metrics for them."
          ])
      end
    end
  end

  defp condition(:watchlist, watchlist, user_id) do
    with {:ok, slugs} <- Names.watchlist_slugs(watchlist, user_id), do: one_of(slugs, [])
  end

  defp condition(:market_segments, segments, _user_id) do
    with {:ok, segments} <- Names.known_names(segments, :segments, "market segment"),
         do: {:ok, fn asset -> Enum.any?(segments, &(&1 in asset.segments)) end, []}
  end

  defp condition(:ecosystems, ecosystems, _user_id) do
    with {:ok, ecosystems} <- Names.known_names(ecosystems, :ecosystems, "ecosystem"),
         do: {:ok, fn asset -> Enum.any?(ecosystems, &(&1 in asset.ecosystems)) end, []}
  end

  defp condition(:exchanges, exchanges, _user_id) do
    case Sanbase.Market.slugs_by_exchange_any_of(exchanges) do
      {:ok, []} ->
        {:error,
         Error.permanent(
           :unknown_selector_value,
           "no assets are known to trade on #{Enum.join(exchanges, ", ")}."
         )}

      {:ok, slugs} ->
        one_of(slugs, [])
    end
  end

  defp condition(:asset_class, "erc20", _user_id),
    do: {:ok, &(&1.infrastructure == "ETH" and &1.contracts != []), []}

  defp one_of(slugs, notes) do
    slugs = MapSet.new(slugs)
    {:ok, &(&1.slug in slugs), notes}
  end

  defp drop_copies(universe, conditions)
       when is_map_key(conditions, :assets) or is_map_key(conditions, :watchlist),
       do: universe

  defp drop_copies(universe, _conditions) do
    borrowed = slugs_with_borrowed_market_data()

    {copies, assets} =
      Enum.split_with(universe.assets, &(&1.copy_of != nil or &1.slug in borrowed))

    note =
      if copies != [],
        do:
          "#{length(copies)} copies of tokens on other chains are left out. Pass them in " <>
            "universe.assets to include them"

    %{universe | assets: assets, notes: universe.notes ++ List.wrap(note)}
  end

  # A wrapped token can have the CoinMarketCap id of the original. It would be ranked by the
  # market cap of the original, right below it.
  defp slugs_with_borrowed_market_data() do
    from(p in Project,
      join: original in Project,
      on: original.slug == p.coinmarketcap_id and original.id != p.id,
      where: is_nil(original.is_hidden) or not original.is_hidden,
      select: p.slug
    )
    |> Repo.all()
    |> MapSet.new()
  end

  defp min_volume(universe, nil), do: universe

  defp min_volume(universe, min_volume_usd) do
    latest = AssetIndex.latest_snapshot_time()

    slugs =
      from(p in Project,
        join: l in LatestCoinmarketcapData,
        on: l.coinmarketcap_id == p.coinmarketcap_id,
        where: l.volume_usd >= ^min_volume_usd,
        select: {p.slug, l.update_time}
      )
      |> Repo.all()
      |> Enum.filter(fn {_slug, update_time} -> AssetIndex.fresh?(update_time, latest) end)
      |> MapSet.new(&elem(&1, 0))

    %{
      universe
      | assets: Enum.filter(universe.assets, &(&1.slug in slugs)),
        description: [
          "24h volume of at least #{Number.format(min_volume_usd)} USD now" | universe.description
        ]
    }
  end

  defp invalid(message, hints \\ []),
    do: {:error, Error.permanent(:invalid_argument, message, hints)}
end

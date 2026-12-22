defmodule Sanbase.MCP2.AssetResolver do
  @moduledoc """
  Turns what a caller typed as an asset into a slug.

  Slugs are the canonical values. A ticker, a name or a contract address is accepted when
  it can mean only one asset, or when one candidate has a rank at least 10 times better
  than all the others: `SOL` is Solana and not the unknown token with the slug `sol`.
  Otherwise the call fails and lists the candidates. Every resolution of something else
  than a slug comes with a note, so the caller can see what was understood.
  """

  alias Sanbase.MCP2.Catalog.AssetIndex
  alias Sanbase.MCP2.Catalog.AssetSearch
  alias Sanbase.MCP2.Error

  @dominance 10
  # An asset without a rank counts as one far down the list
  @no_rank 10_000
  @max_candidates 5

  @type resolved :: {:ok, String.t(), note :: String.t() | nil}

  @spec resolve(String.t()) :: resolved() | {:error, Error.t()}
  def resolve(input) do
    input = String.trim(input)
    matches = input |> AssetIndex.exact_matches() |> without_copies()

    case AssetIndex.get(input) do
      nil -> resolve_matches(input, matches)
      asset -> resolve_slug(input, asset, matches)
    end
  end

  # USDT is tether, and not one of its copies on the other chains that share its ticker
  defp without_copies(matches) do
    slugs = Enum.map(matches, fn {asset, _kind} -> asset.slug end)
    Enum.reject(matches, fn {asset, _kind} -> asset.copy_of in slugs end)
  end

  @doc "Resolve several assets, the notes of all of them are returned."
  @spec resolve_all([String.t()]) :: {:ok, [String.t()], [String.t()]} | {:error, Error.t()}
  def resolve_all(inputs) do
    inputs
    |> Enum.reduce_while({[], []}, fn input, {slugs, notes} ->
      case resolve(input) do
        {:ok, slug, note} -> {:cont, {[slug | slugs], [note | notes]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:error, _} = error ->
        error

      {slugs, notes} ->
        {:ok, slugs |> Enum.reverse() |> Enum.uniq(),
         notes |> Enum.reverse() |> Enum.reject(&is_nil/1)}
    end
  end

  # An exact slug, unless it is also the ticker or name of a far bigger asset. Gold and
  # the group slugs have no rank and nothing takes their slug from them.
  defp resolve_slug(input, asset, matches) do
    others = Enum.reject(matches, fn {other, _kind} -> other.slug == asset.slug end)

    with :crypto <- asset.type,
         {best, kind} <- dominant(others, [{asset, :slug}]) do
      {:ok, best.slug, note(input, best, kind, [asset])}
    else
      _ -> {:ok, asset.slug, nil}
    end
  end

  defp resolve_matches(input, []), do: {:error, unknown(input)}

  defp resolve_matches(input, [{asset, kind}]),
    do: {:ok, asset.slug, note(input, asset, kind, [])}

  defp resolve_matches(input, matches) do
    case dominant(matches, []) do
      {best, kind} ->
        others = for {asset, _} <- matches, asset.slug != best.slug, do: asset
        {:ok, best.slug, note(input, best, kind, others)}

      nil ->
        {:error, ambiguous(input, Enum.map(matches, &elem(&1, 0)))}
    end
  end

  # Ranks compare only crypto assets: a token does not take the ticker of a stock
  defp dominant([], _against), do: nil

  defp dominant(candidates, against) do
    [{best, _kind} = first | rest] = Enum.sort_by(candidates, fn {asset, _} -> rank(asset) end)

    if best.type == :crypto and
         Enum.all?(rest ++ against, fn {other, _} ->
           other.type == :crypto and rank(best) * @dominance <= rank(other)
         end),
       do: first
  end

  defp rank(asset), do: asset.rank || @no_rank

  defp note(input, asset, kind, others) do
    also =
      case others |> Enum.sort_by(&rank/1) |> Enum.take(@max_candidates) do
        [] -> ""
        others -> ", also matches #{Enum.map_join(others, ", ", & &1.slug)}"
      end

    # The slug in another case, "Bitcoin" or "BITCOIN", needs no explanation
    if others != [] or String.downcase(input) != String.downcase(asset.slug),
      do: "resolved: #{input} -> #{asset.slug} (#{kind}#{also})"
  end

  defp ambiguous(input, assets) do
    candidates =
      assets
      |> Enum.sort_by(&{rank(&1), &1.slug})
      |> Enum.take(@max_candidates)
      |> Enum.map(&describe/1)

    Error.permanent(
      :ambiguous_asset,
      "#{inspect(input)} matches #{length(assets)} assets.",
      ["Use one of the slugs:" | candidates]
    )
  end

  defp unknown(input) do
    hint =
      case AssetIndex.assets() |> AssetSearch.rank(input) |> Enum.take(3) do
        [] -> "Find the slug with search_assets."
        hits -> "Did you mean: #{Enum.map_join(hits, ", ", fn {asset, _} -> asset.slug end)}?"
      end

    Error.permanent(:unknown_asset, "#{inspect(input)} is not an asset.", [hint])
  end

  defp describe(asset) do
    rank = if asset.rank, do: "rank #{asset.rank}", else: "no rank"
    "- #{asset.slug} (#{asset.name}, #{asset.ticker || "no ticker"}, #{rank})"
  end
end

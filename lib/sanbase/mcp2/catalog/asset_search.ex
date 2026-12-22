defmodule Sanbase.MCP2.Catalog.AssetSearch do
  @moduledoc """
  Finds assets by ticker, name, slug or contract address.

  Exact matches come first, then the assets that start with the query, then those that
  contain it, then those that are spelled similarly. Within each of them the asset with
  the better market-cap rank is first.
  """

  alias Sanbase.MCP2.Catalog.AssetIndex

  @min_similar_length 4
  @min_similarity 0.85
  # Ticker, name and slug, in the order a match is reported
  @fields [:ticker, :name, :slug]
  @no_rank 1_000_000_000

  @type hit :: {AssetIndex.asset(), String.t()}

  @doc "The matching assets, best first, and how each one matched."
  @spec rank([AssetIndex.asset()], String.t()) :: [hit()]
  def rank(assets, query) do
    query = query |> String.trim() |> String.downcase()

    assets
    |> Enum.flat_map(fn asset ->
      case match(asset, query) do
        nil -> []
        {tier, matched} -> [{{tier, asset.rank || @no_rank, asset.slug}, asset, matched}]
      end
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {_key, asset, matched} -> {asset, matched} end)
  end

  defp match(asset, query) do
    texts = for field <- @fields, text = asset[field], do: {field, String.downcase(text)}

    exact(texts, asset, query) || find(texts, 1, "prefix", &String.starts_with?(&1, query)) ||
      find(texts, 2, "contains", &String.contains?(&1, query)) || similar(texts, query)
  end

  defp exact(texts, asset, query) do
    find(texts, 0, "exact", &(&1 == query)) ||
      if(Enum.any?(asset.contracts, &(String.downcase(&1) == query)), do: {0, "contract exact"})
  end

  defp similar(texts, query) do
    if String.length(query) >= @min_similar_length,
      do: find(texts, 3, "similar", &(String.jaro_distance(&1, query) >= @min_similarity))
  end

  defp find(texts, tier, kind, matches?) do
    Enum.find_value(texts, fn {field, text} ->
      if matches?.(text), do: {tier, "#{field} #{kind}"}
    end)
  end
end

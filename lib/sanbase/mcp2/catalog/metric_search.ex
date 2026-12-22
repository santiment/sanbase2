defmodule Sanbase.MCP2.Catalog.MetricSearch do
  @moduledoc """
  Ranks metric index entries against a free text query, by words, without any
  external call.

  Every query word is looked for in the metric name, the human readable name, the
  hand-written keywords, the group, the summary and the category. Rare words weigh more
  than common ones, and entries that match more of the query rank higher. The exact metric name always comes first.
  Words that no entry has are ignored, see `unmatched_words/2`.
  """

  alias Sanbase.MCP2.Catalog.MetricFamily
  alias Sanbase.MCP2.Catalog.MetricIndex

  @type family_hit :: %{
          entry: MetricIndex.entry(),
          variants: [MetricIndex.entry()],
          score: float()
        }

  @field_weights [
    metric: 3.0,
    name: 2.5,
    keywords: 1.5,
    group: 1.0,
    summary: 0.7,
    category: 0.5
  ]
  @prefix_match_factor 0.6
  @min_prefix_length 3
  # An entry must match at least this part of the query, weighted by word rarity.
  @min_coverage 0.5
  @exact_name_score 1_000.0
  # The large assets are here because they name the subject and not the measure: without
  # it "is bitcoin overvalued" finds only the metrics with bitcoin in the name.
  @stopwords ~w(bitcoin ethereum a about an and are as at by certain count do does for from given how i in is
    it many me metric metrics more much number of on or particular people per project show single
    specific such tell than that the to use using what which with working)

  @doc """
  The words of each searched field. Kept in the index as `search_words`, so a search
  does not split all the names again.
  """
  @spec search_words(map()) :: %{atom() => [String.t()]}
  def search_words(%{description: description} = entry) do
    fields = Map.merge(entry, Map.take(description, [:keywords, :summary]))
    Map.new(@field_weights, fn {field, _weight} -> {field, words(Map.get(fields, field))} end)
  end

  @doc """
  The entries that match the query, best first, with their scores.
  """
  @spec rank([MetricIndex.entry()], String.t()) :: [{MetricIndex.entry(), float()}]
  def rank(entries, query) do
    words = words(query)
    exact_name = query |> String.trim() |> String.downcase() |> String.replace(~r/[\s-]+/, "_")
    documents = Enum.map(entries, &{&1, &1.search_words})
    weights = word_weights(words, documents)

    documents
    |> Enum.map(fn {entry, document} ->
      if String.downcase(entry.metric) == exact_name,
        do: {entry, @exact_name_score},
        else: {entry, score(document, weights)}
    end)
    |> Enum.filter(fn {_entry, score} -> score > 0 end)
    |> Enum.sort_by(&sort_key/1)
  end

  @doc """
  The query words that no entry has, so the caller can be told they were ignored.
  """
  @spec unmatched_words([MetricIndex.entry()], String.t()) :: [String.t()]
  def unmatched_words(entries, query) do
    words = words(query)
    weights = word_weights(words, Enum.map(entries, &{&1, &1.search_words}))
    Enum.reject(words, &Map.has_key?(weights, &1))
  end

  @doc """
  One hit per metric family, in the order of the family's best match.

  The family is shown by its base metric. A hit on the exact name of a variant stays
  its own first row, so asking for `mvrv_usd_365d` returns that metric and not only
  `mvrv_usd`.
  """
  @spec collapse([{MetricIndex.entry(), float()}], [MetricIndex.entry()]) :: [family_hit()]
  def collapse(ranked, all_entries) do
    members_by_family = Enum.group_by(all_entries, & &1.family)
    ranked_by_family = Enum.group_by(ranked, fn {entry, _} -> entry.family end)

    ranked
    |> Enum.uniq_by(fn {entry, _score} -> entry.family end)
    |> Enum.flat_map(fn {best, score} ->
      members = Map.fetch!(members_by_family, best.family)
      representative = representative(best.family, members)
      matched = ranked_by_family |> Map.fetch!(best.family) |> Enum.map(&elem(&1, 0))
      variants = Enum.uniq(matched ++ members) -- [representative]

      family_hit = %{entry: representative, variants: variants, score: score}

      if score == @exact_name_score and best != representative,
        do: [%{entry: best, variants: [], score: score}, family_hit],
        else: [family_hit]
    end)
  end

  defp representative(family, members) do
    name = MetricFamily.representative(family, Enum.map(members, & &1.metric))
    Enum.find(members, &(&1.metric == name))
  end

  # Released, short and alphabetically first names win a tie, so the order is stable.
  defp sort_key({entry, score}),
    do: {-score, entry.deprecated?, String.length(entry.metric), entry.metric}

  defp words(nil), do: []

  defp words(text) do
    text
    |> String.downcase()
    |> String.split(~r/[^a-z0-9.]+/, trim: true)
    |> Enum.reject(&(&1 in @stopwords))
    |> Enum.map(&singular/1)
    |> Enum.uniq()
  end

  # "inflows" finds "inflow" and "addresses" finds "address". Both sides go through
  # this, so it only has to be consistent, not correct English.
  defp singular(word) do
    cond do
      String.length(word) <= 3 -> word
      String.ends_with?(word, "sses") -> String.replace_suffix(word, "es", "")
      String.ends_with?(word, "ss") -> word
      String.ends_with?(word, "ies") -> String.replace_suffix(word, "ies", "y")
      true -> String.replace_suffix(word, "s", "")
    end
  end

  defp word_weights(words, documents) do
    total = length(documents)

    for word <- words,
        matching = Enum.count(documents, fn {_, doc} -> match_strength(doc, word) > 0 end),
        matching > 0,
        into: %{},
        do: {word, :math.log(1 + total / matching)}
  end

  defp score(_document, weights) when weights == %{}, do: 0.0

  defp score(document, weights) do
    strengths =
      Enum.map(weights, fn {word, weight} -> {match_strength(document, word), weight} end)

    total_weight = weights |> Map.values() |> Enum.sum()
    matched_weight = for({strength, weight} <- strengths, strength > 0, do: weight) |> Enum.sum()
    coverage = if total_weight > 0, do: matched_weight / total_weight, else: 0.0

    if coverage >= @min_coverage do
      relevance =
        strengths |> Enum.map(fn {strength, weight} -> strength * weight end) |> Enum.sum()

      # Words of the name that were not asked for make it a less precise match.
      extra_words = max(length(document.metric) - map_size(weights), 0)
      relevance * coverage * coverage / (1 + 0.1 * extra_words)
    else
      0.0
    end
  end

  # The best field wins. A word is not counted again for each field it appears in.
  defp match_strength(document, word) do
    @field_weights
    |> Enum.map(fn {field, weight} -> weight * word_match(Map.fetch!(document, field), word) end)
    |> Enum.max()
  end

  defp word_match(document_words, word) do
    cond do
      word in document_words -> 1.0
      Enum.any?(document_words, &prefix_match?(&1, word)) -> @prefix_match_factor
      true -> 0.0
    end
  end

  defp prefix_match?(document_word, word),
    do: String.length(word) >= @min_prefix_length and String.starts_with?(document_word, word)
end

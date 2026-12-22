defmodule Sanbase.MCP2.SocialTrends do
  @moduledoc """
  The stored hourly rankings of trending words, stories and projects.

  A ranking is always read as it was stored. Rankings of different hours are never merged.
  """

  alias Sanbase.SocialData.TrendingStories
  alias Sanbase.SocialData.TrendingWords
  alias Sanbase.Utils.Config

  # A snapshot is stored every hour. The second look back is for gaps in the data.
  @lookback_hours [3, 48]
  @history_top 20

  @type kind :: String.t()
  @type item :: %{
          name: String.t(),
          slug: String.t() | nil,
          score: number(),
          summary: String.t() | nil,
          bullish: number() | nil,
          bearish: number() | nil,
          # Of words
          context: [%{word: String.t(), score: number()}],
          document_ids: [String.t()],
          # Of stories
          query: String.t() | nil,
          related_tokens: [String.t()]
        }
  @type snapshot :: {DateTime.t(), [item()]}

  @doc "How many positions of a snapshot `history/4` looks at."
  def history_top(), do: @history_top

  @doc """
  The name of the ranking over all sources.

  Outside of production `:all` means a list of sources that only staging has.
  """
  @spec all_sources() :: atom() | String.t()
  def all_sources() do
    case Config.module_get(Sanbase, :deployment_env) do
      "stage" -> :all
      _ -> "reddit,telegram,twitter_crypto"
    end
  end

  @doc "`count` parts of the window with equal length, oldest first."
  @spec slices(DateTime.t(), DateTime.t(), pos_integer()) :: [{DateTime.t(), DateTime.t()}]
  def slices(from, to, count) do
    seconds = DateTime.diff(to, from)
    bound = fn index -> DateTime.add(from, div(seconds * index, count), :second) end
    for index <- 1..count, do: {bound.(index - 1), bound.(index)}
  end

  @doc "How far from the end of a window `last_snapshot/5` looks."
  def max_lookback_hours(), do: Enum.max(@lookback_hours)

  @doc "The last ranking stored in the window, nil when there is none near its end."
  @spec last_snapshot(kind(), String.t(), DateTime.t(), DateTime.t(), pos_integer()) ::
          {:ok, snapshot() | nil} | {:error, term()}
  def last_snapshot(kind, source, from, to, size) do
    Enum.reduce_while(@lookback_hours, {:ok, nil}, fn hours, _none ->
      start = Enum.max([from, DateTime.add(to, -hours, :hour)], DateTime)

      case load(kind, source, start, to, size) do
        {:ok, by_datetime} when by_datetime == %{} -> {:cont, {:ok, nil}}
        {:ok, by_datetime} -> {:halt, {:ok, latest(by_datetime, size)}}
        error -> {:halt, error}
      end
    end)
  end

  defp latest(by_datetime, size) do
    {datetime, items} = Enum.max_by(by_datetime, &elem(&1, 0), DateTime)
    {datetime, items |> Enum.sort_by(& &1.score, :desc) |> Enum.take(size) |> Enum.map(&item/1)}
  end

  # The time of a snapshot is rounded down to the interval, so the interval is short

  defp load("words", source, from, to, size),
    do: TrendingWords.get_trending_words(from, to, "5m", size, words_source(source))

  defp load("projects", source, from, to, size),
    do: TrendingWords.get_trending_words(from, to, "5m", size, words_source(source), :project)

  defp load("stories", source, from, to, size),
    do: TrendingStories.get_trending_stories(from, to, "5m", size, source)

  defp words_source("all"), do: all_sources()
  defp words_source(source), do: source

  defp item(%{title: title} = story) do
    %{
      name: title,
      slug: nil,
      score: story.score,
      summary: story.summary,
      bullish: story.bullish_ratio,
      bearish: story.bearish_ratio,
      context: [],
      document_ids: [],
      query: story.search_text,
      related_tokens: story.related_tokens || []
    }
  end

  defp item(word) do
    %{
      name: word.word,
      slug: word.slug,
      score: word.score,
      summary: word.summary,
      bullish: word[:positive_bb_sentiment_ratio],
      bearish: word[:negative_bb_sentiment_ratio],
      context: word[:context] || [],
      document_ids: word[:top_documents_ids] || [],
      query: nil,
      related_tokens: []
    }
  end

  @doc "The hours in which a word or an asset was in the top #{@history_top} and its position."
  @spec history(
          {:text, String.t()} | {:asset, String.t()},
          String.t(),
          DateTime.t(),
          DateTime.t()
        ) ::
          {:ok, [%{datetime: DateTime.t(), position: pos_integer()}]} | {:error, term()}
  def history({:text, word}, source, from, to) do
    word
    |> TrendingWords.get_word_trending_history(from, to, "1h", @history_top, words_source(source))
    |> sorted()
  end

  def history({:asset, slug}, source, from, to) do
    slug
    |> TrendingWords.get_project_trending_history(
      from,
      to,
      "1h",
      @history_top,
      words_source(source)
    )
    |> sorted()
  end

  defp sorted({:ok, positions}), do: {:ok, Enum.sort_by(positions, & &1.datetime, DateTime)}
  defp sorted(error), do: error

  @doc "The word or asset as it was stored in the snapshot of this hour."
  @spec stored({:text, String.t()} | {:asset, String.t()}, String.t(), DateTime.t()) ::
          {:ok, item() | nil} | {:error, term()}
  def stored(topic, source, hour) do
    with {:ok, snapshot} <-
           last_snapshot("words", source, hour, DateTime.add(hour, 1, :hour), @history_top) do
      {_datetime, items} = snapshot || {nil, []}

      {:ok,
       Enum.find(items, fn item ->
         case topic do
           {:text, word} -> item.name == word
           {:asset, slug} -> item.slug == slug
         end
       end)}
    end
  end
end

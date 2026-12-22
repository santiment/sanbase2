defmodule Sanbase.MCP2.Tools.GetSocialTrends do
  @moduledoc """
  What the crypto crowd is talking about: the trending words, stories and projects, with
  summaries. With topic: the words used together with a word or an asset, and when it was
  trending.

  Trending means unusually many mentions, not the most mentions. Rankings are stored every
  hour. The tool has no time series, for the volume, dominance or sentiment of a topic over
  time use fetch_metrics.
  """

  use Anubis.Server.Component, type: :tool

  alias Sanbase.MCP2.AssetResolver
  alias Sanbase.MCP2.Catalog.AssetIndex
  alias Sanbase.MCP2.Csv
  alias Sanbase.MCP2.Error
  alias Sanbase.MCP2.Number
  alias Sanbase.MCP2.Response
  alias Sanbase.MCP2.SocialTrends
  alias Sanbase.MCP2.TimeWindow
  alias Sanbase.MCP2.Untrusted
  alias Sanbase.SocialData
  alias Sanbase.SocialData.SocialDocument

  require Logger, warn: false

  @tool "get_social_trends"
  @kinds ~w(words stories projects)
  @default_kinds ~w(words stories)
  @topic_sections ~w(context trending_history top_posts)
  @default_topic_sections ~w(context trending_history)
  @sources ~w(all twitter_crypto telegram reddit)
  @story_sources ~w(twitter_crypto telegram)
  @market_fields [:kinds, :snapshots]

  @default_size 10
  @max_size 20
  @max_snapshots 7
  @max_topic_length 100
  @max_topic_days 90
  @max_posts 5
  # Longer histories are printed per day
  @hourly_history_hours 48
  @text_length 280
  @title_length 120
  @timeout 25_000

  def name(), do: @tool

  @impl true
  def annotations() do
    %{
      "title" => "Get Social Trends",
      "readOnlyHint" => true,
      "idempotentHint" => true,
      "destructiveHint" => false,
      "openWorldHint" => false
    }
  end

  @impl true
  def meta(), do: %{"ui" => %{"resourceUri" => Sanbase.MCP.SocialTrendsUI.current_uri()}}

  schema do
    field(:from, :string,
      required: true,
      description:
        "Start of the window, included. ISO 8601 UTC or utc_now-<duration>. Example: utc_now-1d"
    )

    field(:to, :string,
      required: true,
      description:
        "End of the window, not included. You get the last ranking before it. Example: utc_now"
    )

    embeds_one :topic,
      description: "One word or asset. Without it you get the trends of the whole market" do
      field(:text, :string, description: "Word or phrase, 1-100 characters. Example: halving")
      field(:asset, :string, description: "Asset slug. Example: solana")
    end

    field(:kinds, {:list, {:enum, @kinds}},
      description: "Without topic: which rankings. Default: [\"words\", \"stories\"]"
    )

    field(:topic_include, {:list, {:enum, @topic_sections}},
      description:
        "With topic: context (words used with it), trending_history, top_posts (only when it " <>
          "was trending). Default: [\"context\", \"trending_history\"]"
    )

    field(:source, :enum,
      type: :string,
      values: @sources,
      description:
        "Default: all. Stories have only twitter_crypto and telegram. Their default is twitter_crypto"
    )

    field(:snapshots, :integer,
      description:
        "Without topic: how many rankings, evenly spaced over the window, 1-7. Default: 1"
    )

    field(:size, :integer, description: "Rows in a ranking or context, 1-20. Default: 10")
  end

  @impl true
  def execute(params, frame) do
    params =
      params
      |> Map.reject(fn {_key, value} -> value in [nil, "", []] end)
      |> then(&Map.merge(%{size: @default_size}, &1))

    with :ok <- validate(params),
         {:ok, {from, to}} <- TimeWindow.parse(params[:from], params[:to]),
         {:ok, topic, notes} <- topic(params[:topic]) do
      if topic,
        do: topic_trends(topic, params, {from, to}, notes, frame),
        else: market_trends(params, {from, to}, frame)
    else
      {:error, %Error{} = error} -> Response.error(error, frame)
    end
  end

  # Arguments

  defp validate(params) do
    topic? = is_map_key(params, :topic)

    cond do
      params.size not in 1..@max_size ->
        invalid("size must be between 1 and #{@max_size}, got #{params.size}.")

      (params[:snapshots] || 1) not in 1..@max_snapshots ->
        invalid("snapshots must be between 1 and #{@max_snapshots}, got #{params.snapshots}.")

      topic? and Enum.any?(@market_fields, &is_map_key(params, &1)) ->
        invalid("kinds and snapshots work only without topic.")

      not topic? and is_map_key(params, :topic_include) ->
        invalid("topic_include works only with topic.")

      not topic? and "stories" in kinds(params) and
          params[:source] not in [nil | @story_sources] ->
        invalid("stories have no source #{params.source}.", [
          "Use #{Enum.join(@story_sources, " or ")}, or kinds without stories."
        ])

      true ->
        :ok
    end
  end

  defp kinds(params), do: Enum.uniq(params[:kinds] || @default_kinds)

  defp topic(nil), do: {:ok, nil, []}

  defp topic(topic) do
    text = String.trim(topic[:text] || "")
    asset = String.trim(topic[:asset] || "")

    cond do
      text == "" == (asset == "") ->
        invalid("topic must have either text or asset.")

      text != "" and String.length(text) > @max_topic_length ->
        invalid("topic.text can have at most #{@max_topic_length} characters.")

      text != "" ->
        {:ok, {:text, String.downcase(text)}, []}

      true ->
        asset_topic(asset)
    end
  end

  defp asset_topic(asset) do
    with {:ok, slug, note} <- AssetResolver.resolve(asset) do
      if AssetIndex.get(slug).type == :crypto,
        do: {:ok, {:asset, slug}, List.wrap(note)},
        else: invalid("trends are known only for crypto assets, use topic.text for #{slug}.")
    end
  end

  defp invalid(message, hints \\ []),
    do: {:error, Error.permanent(:invalid_argument, message, hints)}

  # Runs the functions by key at the same time
  defp load_all(functions) do
    functions
    |> Sanbase.Parallel.map(fn {_key, function} -> safely(function) end,
      ordered: true,
      max_concurrency: 8,
      timeout: @timeout,
      on_timeout: :kill_task,
      request_context: Sanbase.RequestContext.current()
    )
    |> Enum.zip_with(functions, fn
      {:ok, _} = result, {key, _function} ->
        {key, result}

      error, {key, _function} ->
        Logger.warning("[MCP2] Failed to load social trends #{inspect(key)}: #{inspect(error)}")
        {key, :error}
    end)
  end

  defp safely(function) do
    function.()
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp nothing_loaded() do
    Error.transient(:upstream_error, "could not load the social trends.", ["Retry the call."])
  end

  # The whole market

  defp market_trends(params, {from, to}, frame) do
    slices = SocialTrends.slices(from, to, params[:snapshots] || 1)

    results =
      load_all(
        for kind <- kinds(params), {slice_from, slice_to} = slice <- slices do
          source = source(kind, params)

          {{kind, slice},
           fn ->
             SocialTrends.last_snapshot(kind, source, slice_from, slice_to, params.size)
           end}
        end
      )

    if Enum.all?(results, &match?({_, :error}, &1)) do
      Response.error(nothing_loaded(), frame)
    else
      by_kind =
        for kind <- kinds(params),
            do: {kind, for({{^kind, slice}, result} <- results, do: {slice, result})}

      text = render_market(by_kind, params, {from, to})
      Response.with_widget(text, widget(by_kind), frame)
    end
  end

  defp source("stories", params), do: params[:source] || "twitter_crypto"
  defp source(_kind, params), do: params[:source] || "all"

  defp render_market(by_kind, params, window) do
    Response.render(
      [@tool, "market-wide", format_window(window)],
      Enum.map(by_kind, fn {kind, snapshots} ->
        [render_snapshots(kind, snapshots, params) | follow_up(kind, snapshots, window)]
      end),
      [
        if((params[:snapshots] || 1) > 1,
          do: "a rank is not a volume: a topic can rise in rank while its mentions fall"
        ),
        "scores can be compared only within one ranking",
        "summaries are written by a model from public posts and can repeat false claims"
      ]
    )
  end

  # Newest first. Only the newest has summaries.
  defp render_snapshots(kind, snapshots, params) do
    newest_first = Enum.reverse(snapshots)
    previous = Enum.drop(newest_first, 1) ++ [nil]

    newest_first
    |> Enum.zip(previous)
    |> Enum.with_index(fn {{slice, result}, previous}, index ->
      title = "## #{kind} · source: #{source(kind, params)} · #{population(kind)}"

      case result do
        {:ok, {datetime, items}} ->
          previous_ranks = ranks(previous)

          rows =
            items
            |> Enum.with_index(1)
            |> Enum.map(&render_item(&1, kind, previous_ranks, index == 0, params.size))

          ["#{title} · snapshot #{TimeWindow.format_minute(datetime)}" | rows]

        {:ok, nil} ->
          [
            "#{title} · #{format_window(slice)}",
            "no ranking was stored in the last #{SocialTrends.max_lookback_hours()} hours of this period"
          ]

        :error ->
          ["#{title} · #{format_window(slice)}", "could not be loaded, retry later"]
      end
    end)
  end

  defp population("words"), do: "trending words"
  defp population("projects"), do: "crypto assets among the trending words"
  defp population("stories"), do: "clusters of posts"

  defp ranks({_slice, {:ok, {_datetime, items}}}),
    do: items |> Enum.with_index(1) |> Map.new(fn {item, rank} -> {item.name, rank} end)

  defp ranks(_none), do: nil

  defp render_item({item, rank}, kind, previous_ranks, details?, size) do
    facts =
      [
        "score #{Number.significant(item.score)}",
        item.slug && "asset #{item.slug}",
        details? && sentiment(item),
        details? && item.query && "query #{quoted(item.query)}",
        details? && item.related_tokens != [] &&
          "assets: #{Enum.map_join(item.related_tokens, ", ", &token_slug/1)}",
        previous_ranks && previous(previous_ranks[item.name], size)
      ]
      |> Enum.filter(&is_binary/1)
      |> Enum.join(" · ")

    name =
      if kind == "stories",
        do: Untrusted.wrap(item.name, "story_title", @title_length),
        else: quoted(item.name)

    summary =
      if details? and item.summary not in [nil, ""],
        do: ["   " <> Untrusted.wrap(item.summary, "summary", @text_length)],
        else: []

    ["#{rank}. #{name} (#{facts})" | summary]
  end

  # Single words and queries of them are too short to be instructions
  defp quoted(text), do: text |> String.slice(0, @title_length) |> inspect()

  # BTC_bitcoin
  defp token_slug(token), do: token |> String.split("_", parts: 2) |> List.last()

  defp previous(nil, size), do: "previous: not in the top #{size}"
  defp previous(rank, _size), do: "previous: #{rank}"

  defp sentiment(%{bullish: bullish, bearish: bearish})
       when is_number(bullish) and is_number(bearish),
       do: "bullish #{round(100 * bullish)}% bearish #{round(100 * bearish)}%"

  defp sentiment(_item), do: nil

  # What gives the mentions of an item over time
  defp follow_up(kind, snapshots, window) do
    if Enum.any?(snapshots, &match?({_, {:ok, {_, [_ | _]}}}, &1)) do
      selector =
        case kind do
          "words" -> %{text: "<word>"}
          "stories" -> %{text: "<query>"}
          "projects" -> %{asset: "<asset>"}
        end

      ["mentions over time: " <> volume_call(selector, window)]
    else
      []
    end
  end

  defp volume_call(selector, {from, to}) do
    series = Jason.encode!([%{metric: "social_volume_total", selector: selector}])
    interval = if DateTime.diff(to, from, :day) <= 14, do: "1h", else: "1d"

    "fetch_metrics(series=#{series}, from=\"#{TimeWindow.format_minute(from)}\", " <>
      "to=\"#{TimeWindow.format_minute(to)}\", interval=\"#{interval}\")"
  end

  defp format_window({from, to}),
    do: "[#{TimeWindow.format_minute(from)}, #{TimeWindow.format_minute(to)}) UTC"

  # See `priv/mcp_widgets/social-trends.html`, it shows only stories
  defp widget(by_kind) do
    stories =
      for {"stories", snapshots} <- by_kind, {_slice, {:ok, {datetime, items}}} <- snapshots do
        %{
          datetime: DateTime.to_iso8601(datetime),
          top_stories:
            for item <- items do
              %{
                title: item.name,
                summary: item.summary,
                bearish_sentiment_ratio: item.bearish,
                bullish_sentiment_ratio: item.bullish,
                score: item.score,
                query: item.query,
                related_tokens: item.related_tokens
              }
            end
        }
      end

    %{trending_stories: stories}
  end

  # One topic

  defp topic_trends(topic, params, {from, to} = window, notes, frame) do
    include = Enum.uniq(params[:topic_include] || @default_topic_sections)
    source = params[:source] || "all"

    if DateTime.diff(to, from) > @max_topic_days * 86_400 do
      {:error, error} =
        invalid("the window of a topic can have at most #{@max_topic_days} days.", [
          "For a longer history: #{volume_call(selector(topic), window)}"
        ])

      Response.error(error, frame)
    else
      results =
        %{
          "context" => fn -> context(topic, source, params.size, window) end,
          "trending" => fn -> trending(topic, source, window, "top_posts" in include) end
        }
        |> Map.take(["trending" | include])
        |> then(&if(include == ["context"], do: Map.delete(&1, "trending"), else: &1))
        |> Enum.to_list()
        |> load_all()
        |> Map.new()

      if Enum.all?(results, &match?({_, :error}, &1)) do
        Response.error(nothing_loaded(), frame)
      else
        text = render_topic(topic, include, results, source, window, notes)
        Response.with_widget(text, %{trending_stories: []}, frame)
      end
    end
  end

  defp context(topic, source, size, {from, to}),
    do:
      SocialData.word_context(
        context_word(topic),
        String.to_existing_atom(source),
        size,
        from,
        to
      )

  defp context_word({:text, text}), do: text
  defp context_word({:asset, slug}), do: String.downcase(AssetIndex.get(slug).name)

  # When it was trending, how it was described the last time and the posts of that time
  defp trending(topic, source, {from, to}, posts?) do
    with {:ok, history} <- SocialTrends.history(topic, source, from, to),
         {:ok, last} <- last_stored(topic, source, List.last(history)) do
      {:ok, %{history: history, last: last, posts: if(posts?, do: posts(last))}}
    end
  end

  defp last_stored(_topic, _source, nil), do: {:ok, nil}
  defp last_stored(topic, source, %{datetime: hour}), do: SocialTrends.stored(topic, source, hour)

  defp posts(%{document_ids: [_ | _] = ids}) do
    with {:error, error} <- SocialDocument.get_documents(Enum.take(ids, @max_posts)) do
      Logger.warning("[MCP2] Failed to load social posts: #{inspect(error)}")
      :error
    end
  end

  defp posts(_none), do: {:ok, []}

  defp render_topic(topic, include, results, source, window, notes) do
    sections =
      for section <- include do
        result = if section == "context", do: results["context"], else: results["trending"]
        [title(section, topic, source) | render_section(section, result, window)]
      end

    Response.render(
      [@tool, "topic #{format_topic(topic)}", format_window(window)],
      sections ++ ["mentions over time: " <> volume_call(selector(topic), window)],
      (notes ++
         [
           (match?({:text, _}, topic) and String.contains?(elem(topic, 1), " ") and
              "trending_history" in include) &&
             "the rankings have single words, a phrase is never in them"
         ])
      |> Enum.filter(&is_binary/1)
    )
  end

  defp format_topic({:text, text}), do: inspect(text)
  defp format_topic({:asset, slug}), do: slug

  defp selector({:text, text}), do: %{text: text}
  defp selector({:asset, slug}), do: %{asset: slug}

  defp title("context", topic, source) do
    "## context · source: #{source} · words used in posts with #{inspect(context_word(topic))}, " <>
      "score is the share of the posts"
  end

  defp title("trending_history", _topic, source),
    do:
      "## trending_history · source: #{source} · top #{SocialTrends.history_top()} trending words"

  defp title("top_posts", _topic, source),
    do: "## top_posts · source: #{source} · when it was last trending"

  defp render_section(_section, :error, _window), do: ["could not be loaded, retry later"]

  defp render_section("context", {:ok, []}, _window), do: ["no posts in the window"]

  defp render_section("context", {:ok, words}, _window) do
    words = Enum.map_join(words, ", ", &"#{&1.word} #{Number.significant(&1.score)}")
    [Untrusted.wrap(words, "context", 1000)]
  end

  defp render_section("trending_history", {:ok, %{history: []}}, _window),
    do: ["not in the top #{SocialTrends.history_top()} in any hour of the window"]

  defp render_section("trending_history", {:ok, %{history: history, last: last}}, window) do
    best = Enum.min_by(history, & &1.position)

    [
      "in the top #{SocialTrends.history_top()} in #{length(history)} hours, best position " <>
        "#{best.position} at #{TimeWindow.format_minute(best.datetime)}, last at " <>
        "#{TimeWindow.format_minute(List.last(history).datetime)}",
      if(last && last.summary not in [nil, ""],
        do: [
          "described then as: " <>
            Untrusted.wrap(last.summary, "summary", @text_length)
        ],
        else: []
      ),
      history_table(history, window)
    ]
  end

  defp render_section("top_posts", {:ok, %{posts: :error}}, _window),
    do: ["could not be loaded, retry later"]

  defp render_section("top_posts", {:ok, %{posts: {:ok, []}}}, _window),
    do: ["no posts are stored for it, they are only for topics that were trending on Twitter"]

  defp render_section("top_posts", {:ok, %{posts: {:ok, posts}}}, _window) do
    for post <- posts do
      "- " <> Untrusted.wrap(post.text || "", post.source || "post", @text_length)
    end
  end

  defp history_table(history, {from, to}) do
    if DateTime.diff(to, from, :hour) <= @hourly_history_hours do
      Csv.lines(
        ["hour", "position"],
        Enum.map(history, &[TimeWindow.format_minute(&1.datetime), &1.position])
      )
    else
      rows =
        history
        |> Enum.chunk_by(&DateTime.to_date(&1.datetime))
        |> Enum.map(fn [first | _] = day ->
          [
            DateTime.to_date(first.datetime),
            length(day),
            day |> Enum.map(& &1.position) |> Enum.min()
          ]
        end)

      Csv.lines(["day", "hours_in_top", "best_position"], rows)
    end
  end
end

defmodule Sanbase.SocialData.MetricshubLiveTest do
  @moduledoc ~s"""
  Integration tests that call a live metricshub server (production by default) and check
  that sanbase parses its real responses.

  The other social data tests mock the HTTP responses, so they cannot notice when
  metricshub changes its response format (as metrics-hub v1.4.0 did, by keying the data
  of single-element requests by the element).

  These tests only send read requests. They are excluded by default. Run them with:

      mix test --only metricshub_live test/sanbase/social_data/metricshub_live_test.exs

  Set METRICS_HUB_LIVE_URL to test against another metricshub server.
  """
  # DataCase gives the slug tests a local test database to store the project in
  use Sanbase.DataCase, async: false

  import Sanbase.Factory

  alias Sanbase.SocialData.{ActiveUsers, Community, Sentiment, SocialVolume, Tweet}

  @moduletag :metricshub_live
  @moduletag timeout: 120_000

  @default_url "http://metricshub.production.san:31080"

  # The sources sanbase sends for social volume and sentiment metrics, e.g. social_volume_telegram
  @sources ["total" | Enum.map(Sanbase.SocialData.SocialHelper.sources(), &to_string/1)]

  setup_all do
    url = System.get_env("METRICS_HUB_LIVE_URL", @default_url)
    original_env = Application.fetch_env!(:sanbase, Sanbase.SocialData)

    Application.put_env(
      :sanbase,
      Sanbase.SocialData,
      Keyword.put(original_env, :metricshub_url, url)
    )

    on_exit(fn -> Application.put_env(:sanbase, Sanbase.SocialData, original_env) end)

    # Three full days that ended before today, so every bucket is complete.
    to = Date.utc_today() |> DateTime.new!(~T[00:00:00], "Etc/UTC")
    from = DateTime.add(to, -3, :day)

    %{from: from, to: to, url: url}
  end

  describe "community messages count (/social_volume_unit)" do
    for source <- ["telegram", "reddit"] do
      @source source
      test "source #{source}", context do
        assert {:ok, data} =
                 Community.community_messages_count(
                   %{slug: "santiment"},
                   context.from,
                   context.to,
                   "1d",
                   @source
                 )

        assert_daily_timeseries(data, :mentions_count, context)
      end
    end

    test "all sources is the sum of telegram and reddit", context do
      fetch = fn source ->
        {:ok, data} =
          Community.community_messages_count(
            %{slug: "bitcoin"},
            context.from,
            context.to,
            "1d",
            source
          )

        data
      end

      total = fetch.(:total)
      assert_daily_timeseries(total, :mentions_count, context)

      sum_by_datetime =
        (fetch.("telegram") ++ fetch.("reddit"))
        |> Enum.group_by(& &1.datetime, & &1.mentions_count)
        |> Map.new(fn {datetime, values} -> {datetime, Enum.sum(values)} end)

      assert Map.new(total, &{&1.datetime, &1.mentions_count}) == sum_by_datetime
    end

    test "hourly interval", context do
      from = DateTime.add(context.to, -1, :day)

      assert {:ok, data} =
               Community.community_messages_count(
                 %{slug: "santiment"},
                 from,
                 context.to,
                 "1h",
                 "telegram"
               )

      assert Enum.map(data, & &1.datetime) == datetimes(from, context.to, 3600)
    end

    test "a slug without own channels returns no data", context do
      assert {:ok, []} =
               Community.community_messages_count(
                 %{slug: "no-such-slug-metricshub-live-test"},
                 context.from,
                 context.to,
                 "1d",
                 "telegram"
               )
    end
  end

  describe "social volume (/social_volume)" do
    for source <- @sources do
      @source source
      test "a search text from source #{source}", context do
        assert {:ok, data} =
                 SocialVolume.social_volume(
                   %{text: "bitcoin"},
                   context.from,
                   context.to,
                   "1d",
                   @source
                 )

        assert_daily_timeseries(data, :mentions_count, context)
      end
    end

    test "a search text from all sources", context do
      assert {:ok, data} =
               SocialVolume.social_volume(
                 %{text: "bitcoin OR btc"},
                 context.from,
                 context.to,
                 "1d",
                 :total
               )

      assert_daily_timeseries(data, :mentions_count, context)
      assert Enum.sum_by(data, & &1.mentions_count) > 0
    end

    test "a single word", context do
      assert {:ok, [%{word: "bitcoin", timeseries_data: data}]} =
               SocialVolume.social_volume(
                 %{words: ["bitcoin"]},
                 context.from,
                 context.to,
                 "1d",
                 :total
               )

      assert_daily_timeseries(data, :mentions_count, context)
    end

    test "several words", context do
      assert {:ok, result} =
               SocialVolume.social_volume(
                 %{words: ["bitcoin", "ethereum"]},
                 context.from,
                 context.to,
                 "1d",
                 :total
               )

      assert result |> Enum.map(& &1.word) |> Enum.sort() == ["bitcoin", "ethereum"]

      for %{timeseries_data: data} <- result do
        assert_daily_timeseries(data, :mentions_count, context)
      end
    end
  end

  describe "slug selector" do
    # A slug is sent to metricshub as the project's social query, and metricshub keys
    # the response data by that query string.
    setup do
      project = insert(:random_project, slug: "bitcoin", name: "Bitcoin", ticker: "BTC")
      # The default social query of the project
      assert {:ok, "search_text", ~s/"btc" OR "bitcoin"/} =
               Sanbase.SocialData.SocialHelper.social_metrics_selector_handler(%{slug: "bitcoin"})

      %{project: project}
    end

    test "social volume", context do
      assert {:ok, data} =
               SocialVolume.social_volume(
                 %{slug: "bitcoin"},
                 context.from,
                 context.to,
                 "1d",
                 :total
               )

      assert_daily_timeseries(data, :mentions_count, context)
      assert Enum.sum_by(data, & &1.mentions_count) > 0
    end

    test "social volume with a stored social query", context do
      insert(:social_volume_query, project: context.project, query: "bitcoin OR btc")

      assert {:ok, data} =
               SocialVolume.social_volume(
                 %{slug: "bitcoin"},
                 context.from,
                 context.to,
                 "1d",
                 "telegram"
               )

      assert_daily_timeseries(data, :mentions_count, context)
    end

    for type <- ["positive", "balance"] do
      @type_name type
      test "sentiment #{type}", context do
        assert {:ok, data} =
                 Sentiment.sentiment(
                   %{slug: "bitcoin"},
                   context.from,
                   context.to,
                   "1d",
                   "total",
                   @type_name
                 )

        assert_daily_timeseries(data, :value, context)
      end
    end
  end

  describe "sentiment (/sentiment_<type>)" do
    for type <- Sentiment.supported_sentiment_types() do
      @type_name type
      test "sentiment #{type} for a search text", context do
        assert {:ok, data} =
                 Sentiment.sentiment(
                   %{text: "bitcoin"},
                   context.from,
                   context.to,
                   "1d",
                   "total",
                   @type_name
                 )

        assert_daily_timeseries(data, :value, context)
      end
    end
  end

  describe "sentiment (/sentiment_<type>) per source" do
    # positive goes through the generic code path in metricshub, balance and
    # volume_consumed have their own
    for source <- @sources -- ["total"], type <- ["positive", "balance", "volume_consumed"] do
      @source source
      @type_name type
      test "sentiment #{type} from source #{source}", context do
        assert {:ok, data} =
                 Sentiment.sentiment(
                   %{text: "bitcoin"},
                   context.from,
                   context.to,
                   "1d",
                   @source,
                   @type_name
                 )

        assert_daily_timeseries(data, :value, context)
      end
    end
  end

  describe "social active users (/social_active_users)" do
    for source <- ["telegram", "twitter_crypto", "twitter", "reddit", "bitcointalk"] do
      @source source
      test "source #{source}", context do
        assert {:ok, data} =
                 ActiveUsers.social_active_users(
                   %{source: @source},
                   context.from,
                   context.to,
                   "1d"
                 )

        # For twitter sources metricshub also returns the bucket that starts at `to`
        # (it did so before v1.4.0 too), so drop it before checking the range.
        data = Enum.reject(data, &(DateTime.compare(&1.datetime, context.to) == :eq))
        assert_daily_timeseries(data, :value, context)
      end
    end
  end

  describe "most tweets (/fetch_documents)" do
    test "most retweeted tweets for a slug", context do
      assert {:ok, [%{slug: "bitcoin", tweets: tweets}]} =
               Tweet.get_most_tweets(
                 %{slug: "bitcoin"},
                 :most_retweets,
                 context.from,
                 context.to,
                 2
               )

      assert is_list(tweets)

      for tweet <- tweets do
        assert is_binary(tweet.tweet_id)
        assert is_binary(tweet.text)
        assert %DateTime{} = tweet.datetime
      end
    end
  end

  # Exactly one data point per day in [from, to), sorted, with a number value.
  defp assert_daily_timeseries(data, value_key, %{from: from, to: to}) do
    assert is_list(data)
    assert Enum.map(data, & &1.datetime) == datetimes(from, to, 86_400)

    for point <- data do
      assert is_number(Map.fetch!(point, value_key))
    end
  end

  defp datetimes(from, to, step_seconds) do
    from
    |> Stream.iterate(&DateTime.add(&1, step_seconds, :second))
    |> Enum.take_while(&(DateTime.compare(&1, to) == :lt))
  end
end

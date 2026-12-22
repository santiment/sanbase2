defmodule Sanbase.MCP2.FetchMetricsTest do
  @moduledoc "`fetch_metrics` called through the whole HTTP stack of `/mcp2`."
  use SanbaseWeb.ConnCase, async: false

  import Sanbase.Factory
  import Sanbase.MCP2.TestHelpers

  alias Sanbase.MCP2.Query.LabelOverlap
  alias Sanbase.Metric

  @moduletag capture_log: true
  @window %{"from" => "2026-05-01", "to" => "2026-05-04", "interval" => "1d"}

  setup do
    for slug <- ~w(bitcoin ethereum santiment),
        do: insert(:random_erc20_project, slug: slug, name: slug, ticker: String.upcase(slug))

    expire_caches()
    on_exit(&expire_caches/0)
    Mimic.stub(Metric, :available_slugs, fn _ -> {:ok, ~w(bitcoin ethereum santiment)} end)

    user = insert(:user, email: "team@santiment.net")
    %{user: user, auth: authorization(user)}
  end

  defp expire_caches() do
    Sanbase.Metric.Catalog.Directory.expire_cache!()
    Sanbase.MCP2.Catalog.MetricIndex.expire_cache!()
    Sanbase.MCP2.Catalog.AssetIndex.expire_cache!()
    Sanbase.Cache.clear_all()
  end

  defp fetch(auth, series, arguments \\ %{}) do
    arguments = @window |> Map.merge(arguments) |> Map.put("series", List.wrap(series))
    call_tool("fetch_metrics", arguments, auth)
  end

  defp series(metric, selector), do: %{"metric" => metric, "selector" => selector}
  defp price(asset \\ "bitcoin"), do: series("price_usd", %{"asset" => asset})

  # Values for every bucket from `from`, and the arguments are sent to the test
  defp stub_values(values) do
    test = self()

    Mimic.stub(Metric, :timeseries_data, fn metric, selector, from, to, interval, opts ->
      send(test, {:fetched, metric, selector, {from, to, interval}, opts})
      {:ok, rows(values, from, interval)}
    end)
  end

  defp rows(values, from, interval) do
    start = Sanbase.MCP2.Query.Interval.bucket_start(from, interval)

    for {value, index} <- Enum.with_index(values),
        do: %{datetime: Sanbase.MCP2.Query.Interval.shift(start, index, interval), value: value}
  end

  defp section(text, name) do
    [_, rest] = String.split(text, "## #{name}\n", parts: 2)
    rest |> String.split("\n## ") |> hd() |> String.split("\n")
  end

  # The columns of a series row by name
  defp inventory(text, id) do
    [columns | rows] = text |> section("series") |> Enum.map(&parse_csv/1)
    columns |> Enum.zip(Enum.find(rows, &(hd(&1) == id))) |> Map.new()
  end

  # Splits on the commas outside of quotes
  defp parse_csv(line) do
    line
    |> String.split(~r/,(?=(?:[^"]*"[^"]*")*[^"]*$)/)
    |> Enum.map(&String.trim(&1, "\""))
  end

  describe "values" do
    test "inventory, summary and data", %{auth: auth} do
      stub_values([100.0, 80.0, 120.0])

      assert {:ok, text} = fetch(auth, price())

      assert text =~
               "# fetch_metrics · [2026-05-01T00:00Z, 2026-05-04T00:00Z) UTC · interval 1d · 1 series · 3 points\n"

      assert %{
               "metric" => "price_usd",
               "selector" => "asset=bitcoin",
               "agg" => "last",
               "status" => "observed",
               "observed_from" => "2026-05-01",
               "observed_to" => "2026-05-03",
               "points" => "3",
               "incomplete_from" => ""
             } = inventory(text, "s1")

      assert section(text, "summary") == [
               "id,first,last,last_at,min,max,mean,median,stddev,z_score,percentile,change,change_unit",
               "s1,100,120,2026-05-03,80,120,100,100,16.3299,1.22474,100,20,pct"
             ]

      assert section(text, "data") == [
               "time,s1",
               "2026-05-01,100",
               "2026-05-02,80",
               "2026-05-03,120"
             ]
    end

    test "several assets of one metric are one query", %{auth: auth} do
      test = self()

      Mimic.expect(Metric, :timeseries_data_per_slug, 1, fn "price_usd", selector, _, _, _, _ ->
        send(test, selector)

        {:ok,
         [
           %{
             datetime: ~U[2026-05-01 00:00:00Z],
             data: [%{slug: "bitcoin", value: 1}, %{slug: "ethereum", value: 2}]
           },
           %{datetime: ~U[2026-05-02 00:00:00Z], data: [%{slug: "ethereum", value: 0}]}
         ]}
      end)

      series = series("price_usd", %{"assets" => ["ethereum", "BITCOIN"]})
      assert {:ok, text} = fetch(auth, series)

      assert_receive %{slug: ["ethereum", "bitcoin"]}
      # A missing value is empty and an observed zero is 0
      assert section(text, "data") == ["time,s1,s2", "2026-05-01,2,1", "2026-05-02,0,"]
    end

    test "the end of the window is not included for daily and intraday metrics", %{auth: auth} do
      # One bucket too many, as some of the backends return
      stub_values([1, 2, 3, 4])

      assert {:ok, text} =
               fetch(auth, [price(), series("daily_active_addresses", %{"asset" => "bitcoin"})])

      assert %{"points" => "3"} = inventory(text, "s1")
      assert %{"points" => "3"} = inventory(text, "s2")

      # The queries of daily metrics include the day of `to`
      assert_received {:fetched, "price_usd", _, {_, ~U[2026-05-04 00:00:00Z], _}, _}

      assert_received {:fetched, "daily_active_addresses", _, {_, ~U[2026-05-03 23:59:59Z], _}, _}
    end

    test "a part of a bucket is returned and is not in the summary", %{auth: auth} do
      stub_values([5, 10, 20, 1])
      window = %{"from" => "2026-05-01T12:00:00Z", "to" => "2026-05-04T06:00:00Z"}

      assert {:ok, text} =
               fetch(
                 auth,
                 [price(), series("daily_active_addresses", %{"asset" => "bitcoin"})],
                 window
               )

      assert %{"points" => "4", "incomplete_from" => "2026-05-04"} = inventory(text, "s1")

      assert [_, "s1,10,20,2026-05-03," <> _, "s2,5,20,2026-05-03," <> _] =
               section(text, "summary")

      # The first day of a daily metric is whole
      assert text =~ "the first bucket of s1 starts before from"
      assert text =~ "values from incomplete_from on are not final and are not in the summary"
    end

    test "the last social values are preliminary", %{auth: auth} do
      stub_values(List.duplicate(7, 9))
      window = %{"from" => "utc_now-8h", "to" => "utc_now", "interval" => "1h"}

      assert {:ok, text} =
               fetch(auth, series("social_volume_total", %{"text" => "etf approval"}), window)

      cutoff = DateTime.add(DateTime.utc_now(), -2, :hour)

      assert inventory(text, "s1")["incomplete_from"] ==
               Calendar.strftime(cutoff, "%Y-%m-%dT%H:00Z")

      assert text =~ "social data of the last 2 hours is still arriving"
      assert_received {:fetched, "social_volume_total", %{text: "etf approval"}, _, _}
    end

    test "only the summary", %{auth: auth} do
      stub_values([0, 5, 6])
      assert {:ok, text} = fetch(auth, price(), %{"include" => ["summary"]})
      assert text =~ "## summary"
      refute text =~ "## data"
      assert text =~ "change of s1 is undefined: the first value is not above zero"
    end

    test "own ids name the columns", %{auth: auth} do
      stub_values([1, 2, 3])
      volume = series("volume_usd", %{"asset" => "bitcoin"})
      assert {:ok, text} = fetch(auth, [Map.put(price(), "id", "btc"), volume])
      assert "time,btc,s2" in section(text, "data")

      assert {:error, text} = fetch(auth, [Map.put(price(), "id", "s2"), price("santiment")])
      assert text =~ "the series ids must be unique, repeated: s2"
    end
  end

  test "names with capital letters, in any case", %{auth: auth} do
    stub_values([1, 2, 3])
    metric = "holders_distribution_100k_to_1M"
    Mimic.stub(Metric, :available_group_slugs, fn _ -> {:ok, []} end)
    Mimic.stub(Metric, :available_non_crypto_asset_slugs, fn _ -> {:ok, []} end)

    for name <- [metric, String.downcase(metric), " HOLDERS_distribution_100K_to_1m "] do
      assert {:ok, text} = fetch(auth, series(name, %{"asset" => "bitcoin"}))
      assert text =~ metric

      assert {:ok, text} = call_tool("describe_metrics", %{"metrics" => [name]}, auth)
      assert text =~ "## #{metric} "

      assert {:ok, _} = call_tool("search_assets", %{"has_metric" => name}, auth)
      assert {:ok, text} = call_tool("search_metrics", %{"query" => name, "limit" => 1}, auth)
      assert text =~ "- **#{metric}**"
    end
  end

  describe "series that cannot be served" do
    test "the known assets of a metric do not have all the non-crypto ones", %{auth: auth} do
      insert(:non_crypto_asset, slug: "s-and-p-500", name: "S&P 500")
      expire_caches()
      Mimic.stub(Metric, :available_non_crypto_asset_slugs, fn _ -> {:ok, ["gold"]} end)

      stub_values([7100, 7200, 7300])
      assert {:ok, text} = fetch(auth, price("s-and-p-500"))
      assert inventory(text, "s1")["status"] == "observed"
    end

    test "one failed series does not take the others away", %{auth: auth} do
      Mimic.stub(Metric, :available_slugs, fn _ -> {:ok, ["bitcoin"]} end)

      Mimic.stub(Metric, :timeseries_data, fn
        "price_usd", _, from, _, interval, _ -> {:ok, rows([1, 2, 3], from, interval)}
        "mvrv_usd", _, _, _, _, _ -> {:error, "secret backend message"}
        "nvt", _, _, _, _, _ -> raise "secret exception"
        _, _, _, _, _, _ -> {:ok, []}
      end)

      assert {:ok, text} =
               fetch(auth, [
                 price(),
                 series("mvrv_usd", %{"asset" => "bitcoin"}),
                 series("nvt", %{"asset" => "bitcoin"}),
                 series("daily_active_addresses", %{"asset" => "bitcoin"}),
                 series("network_growth", %{"asset" => "santiment"})
               ])

      statuses = for id <- ~w(s1 s2 s3 s4 s5), do: inventory(text, id)["status"]
      assert statuses == ~w(observed failed_retryable failed_retryable no_data unsupported)
      assert "time,s1" in section(text, "data")
      refute text =~ "secret"
    end

    test "an error only when no series is served", %{auth: auth} do
      Mimic.stub(Metric, :timeseries_data, fn _, _, _, _, _, _ -> {:error, "timeout"} end)
      assert {:error, "[transient] upstream_error: " <> text} = fetch(auth, price())
      assert text =~ "- s1 price_usd asset=bitcoin: the backend failed"

      Mimic.stub(Metric, :timeseries_data, fn _, _, _, _, _, _ -> {:ok, []} end)
      assert {:ok, text} = fetch(auth, price())
      assert inventory(text, "s1")["status"] == "no_data"
    end

    test "an interval that is too small names the valid one and the intraday metric", %{
      auth: auth
    } do
      stub_values([1, 2, 3])
      mvrv = series("mvrv_usd", %{"asset" => "bitcoin"})

      assert {:ok, text} = fetch(auth, [price(), mvrv], %{"interval" => "1h"})

      assert %{"status" => "interval_too_small", "reason" => reason} = inventory(text, "s2")
      assert reason == "the smallest interval is 1d, or use mvrv_usd_intraday"

      assert {:error, text} = fetch(auth, mvrv, %{"interval" => "1h"})
      assert text =~ "[permanent] interval_too_small: no series has values every 1h."

      assert text =~
               ~s(to="2026-05-04T00:00:00Z", interval="1d"\))

      assert text =~ ~s("metric":"mvrv_usd_intraday")
    end

    test "a calendar interval works only where the backend has it", %{auth: auth} do
      stub_values([1])
      text_series = series("social_volume_total", %{"text" => "btc"})
      arguments = %{"interval" => "toStartOfMonth"}

      assert {:ok, text} = fetch(auth, [price(), text_series], arguments)
      assert %{"status" => "observed", "observed_from" => "2026-05-01"} = inventory(text, "s1")
      assert %{"status" => "invalid_argument"} = inventory(text, "s2")
    end

    test "unique addresses are not summed over days", %{auth: auth} do
      insert_metric_page("daily-active-addresses", """
      ## Definition

      The number of unique addresses that were active.
      """)

      stub_values([1, 2, 3])

      daa =
        "daily_active_addresses"
        |> series(%{"asset" => "bitcoin"})
        |> Map.put("aggregation", "sum")

      assert {:ok, _} = fetch(auth, daa)

      assert {:error, text} = fetch(auth, daa, %{"interval" => "7d", "from" => "2026-04-01"})
      assert text =~ "invalid_argument"
      assert text =~ "repeatedly, use another aggregation"
    end
  end

  describe "labels" do
    test "a selector that matches several labels is refused", %{auth: auth} do
      stub_values([1, 2, 3])
      pairs = [{"binance", "BTC-USDT"}, {"bybit", "BTC-USDT"}]
      asset = %{"asset" => "bitcoin"}

      Sanbase.Mock.prepare_mock2(&LabelOverlap.pairs/3, {:ok, pairs})
      |> Sanbase.Mock.run_with_mocks(fn ->
        assert {:error, text} = fetch(auth, series("funding_rates_aggregated_by_exchange", asset))
        assert text =~ "several owner/label pairs match: binance/BTC-USDT, bybit/BTC-USDT"
        assert text =~ "Set owner and label to choose one"

        both = Map.merge(asset, %{"owner" => "binance", "label" => "BTC-USDT"})
        assert {:ok, _} = fetch(auth, series("funding_rates_aggregated_by_exchange", both))

        assert_received {:fetched, "funding_rates_aggregated_by_exchange", %{slug: "bitcoin"}, _,
                         opts}

        assert Enum.sort(opts[:additional_filters]) ==
                 [label: "BTC-USDT", owner: "binance"]
      end)
    end

    test "one label is served", %{auth: auth} do
      stub_values([1, 2, 3])
      selector = %{"asset" => "ethereum", "owner" => "binance"}

      Sanbase.Mock.prepare_mock2(&LabelOverlap.pairs/3, {:ok, []})
      |> Sanbase.Mock.run_with_mocks(fn ->
        assert {:ok, text} = fetch(auth, series("exchange_inflow_per_exchange", selector))
        assert inventory(text, "s1")["selector"] == "asset=ethereum;owner=binance"
      end)
    end

    test "the overlap query looks for several labels at the same time" do
      entry = %{metric: "funding_rates_aggregated_by_exchange"}

      series = %Sanbase.MCP2.Query.Series{
        id: "s1",
        metric: "funding_rates_aggregated_by_exchange",
        entry: entry,
        selector: %{},
        query: %{slug: "bitcoin"},
        aggregation: :avg,
        filters: [owner: "Binance"]
      }

      test = self()

      Sanbase.Mock.prepare_mock(Sanbase.ClickhouseRepo, :query, fn sql, args, _opts ->
        send(test, {:query, sql, args})
        {:ok, %{rows: [["binance", "B"], ["binance", "A"]]}}
      end)
      |> Sanbase.Mock.run_with_mocks(fn ->
        assert LabelOverlap.pairs(series, ~U[2026-05-01 00:00:00Z], ~U[2026-05-02 00:00:00Z]) ==
                 {:ok, [{"binance", "A"}, {"binance", "B"}]}
      end)

      assert_received {:query, sql, args}
      assert sql =~ "FROM intraday_label_based_metrics"
      assert sql =~ "lower(owner) ="
      refute sql =~ "lower(label) ="
      assert %{"owner" => "binance", "slug" => "bitcoin"} = args
    end
  end

  describe "budget" do
    test "nothing is fetched and the suggested calls fit", %{auth: auth} do
      Mimic.reject(&Metric.timeseries_data/6)
      window = %{"from" => "2026-05-01", "to" => "2026-05-15", "interval" => "1h"}
      nine = Enum.map(1..9, fn _ -> price() end)

      assert {:error, text} = fetch(auth, nine, Map.put(window, "max_points", 3000))

      assert text =~
               "[permanent] over_budget: requested 3,024 points (9 series × 336 buckets) > max_points 3,000."

      assert text =~ ~s(1. interval="4h" → 756 points)
      assert text =~ "2. keep 1h, shorter window → 2,997 points"

      assert text =~
               ~s(from="2026-05-01T03:00:00Z", to="2026-05-15T00:00:00Z", interval="1h", max_points=3000\))
    end

    test "a request under the ceiling can raise max_points", %{auth: auth} do
      window = %{"from" => "2026-01-01", "to" => "2026-03-01", "interval" => "1h"}
      assert {:error, text} = fetch(auth, price(), window)
      assert text =~ "1,416 points (1 series × 1,416 buckets) > max_points 1,000"
      assert text =~ "1. raise max_points → 1,416 points"
      assert text =~ "max_points=1416)"
    end

    test "when no interval fits, the summary does", %{auth: auth} do
      window = %{
        "from" => "2010-01-01",
        "to" => "2026-01-01",
        "interval" => "1d",
        "max_points" => 100
      }

      assert {:error, text} = fetch(auth, price(), window)
      assert text =~ "1. keep 1d, shorter window → 100 points"
      assert text =~ "2. only the summary of the whole window"
      assert text =~ "For more data use the Santiment API"

      stub_values([1, 2, 3])
      assert {:ok, _} = fetch(auth, price(), Map.put(window, "include", ["summary"]))

      assert {:error, text} =
               fetch(
                 auth,
                 price(),
                 %{window | "interval" => "5m"} |> Map.put("include", ["summary"])
               )

      assert text =~ "a summary can have at most 10,000"
    end

    test "max_points has bounds", %{auth: auth} do
      for max <- [99, 3001] do
        assert {:error, text} = fetch(auth, price(), %{"max_points" => max})
        assert text =~ "max_points must be between 100 and 3000"
      end
    end
  end

  describe "selectors" do
    test "market segments select the assets in any of them", %{auth: auth} do
      for {slug, name} <- [{"bitcoin", "Layer 1"}, {"santiment", "Data"}] do
        Sanbase.Repo.insert!(%Sanbase.Project.ProjectMarketSegment{
          project_id: Sanbase.Project.by_slug(slug).id,
          market_segment_id: insert(:market_segment, name: name).id
        })
      end

      expire_caches()
      Mimic.stub(Metric, :timeseries_data_per_slug, fn _, _, _, _, _, _ -> {:ok, []} end)

      assert {:ok, text} =
               fetch(auth, series("price_usd", %{"market_segments" => ["layer 1", "Data"]}))

      selectors = for id <- ~w(s1 s2), do: inventory(text, id)["selector"]
      assert Enum.sort(selectors) == ["asset=bitcoin", "asset=santiment"]
    end

    test "a watchlist and an ecosystem become one series per asset", %{auth: auth, user: user} do
      Mimic.stub(Metric, :timeseries_data_per_slug, fn _, _, _, _, _, _ -> {:ok, []} end)
      project = Sanbase.Project.by_slug("bitcoin")
      other = Sanbase.Project.by_slug("santiment")

      {:ok, watchlist} =
        Sanbase.UserList.create_user_list(user, %{name: "mine", is_public: false})

      {:ok, _} =
        Sanbase.UserList.update_user_list(user, %{
          id: watchlist.id,
          list_items: [%{project_id: project.id}, %{project_id: other.id}]
        })

      selector = %{"watchlist" => to_string(watchlist.id)}
      assert {:ok, text} = fetch(auth, series("price_usd", selector))
      selectors = for id <- ~w(s1 s2), do: inventory(text, id)["selector"]
      assert Enum.sort(selectors) == ["asset=bitcoin", "asset=santiment"]

      stranger = authorization(insert(:user, email: "other@santiment.net"))
      assert {:error, text} = fetch(stranger, series("price_usd", selector))
      assert text =~ "unknown_selector_value"
    end

    test "mistakes in the arguments are errors that say what to change", %{auth: auth} do
      for {series, expected} <- [
            {series("price_usdd", %{"asset" => "bitcoin"}), "Did you mean: price_usd"},
            {series("price_usd", %{"slug" => "bitcoin"}), "Did you mean: asset"},
            {series("price_usd", %{"asset" => "bitcoinn"}), "unknown_asset: series[1]:"},
            {series("price_usd", %{}), "selector is empty"},
            {series("price_usd", %{"owner" => "binance", "asset" => "bitcoin"}),
             "price_usd does not accept owner"},
            {series("price_usd", %{"assets" => ["bitcoin"], "asset" => "bitcoin"}),
             "use only one of asset, assets"},
            {series("exchange_inflow_per_exchange", %{"asset" => "bitcoin"}),
             "selector_required: series[1]: exchange_inflow_per_exchange needs"},
            {series("price_usd", %{"market_segments" => ["Nope"]}),
             "is not a known market segment"},
            {series("price_usd", %{"asset" => 5}), "series.selector.asset: "},
            {Map.put(price(), "aggregation", "any"), "series.aggregation: "}
          ] do
        assert {:error, text} = fetch(auth, series)
        assert text =~ expected
      end
    end

    test "the window and the interval have no defaults", %{auth: auth} do
      for name <- ~w(from to interval) do
        arguments = @window |> Map.delete(name) |> Map.put("series", [price()])
        assert {:error, text} = call_tool("fetch_metrics", arguments, auth)
        assert text =~ name
      end

      assert {:error, text} = fetch(auth, price(), %{"interval" => "1w"})
      assert text =~ "Use 7d, or toMonday"
    end
  end
end

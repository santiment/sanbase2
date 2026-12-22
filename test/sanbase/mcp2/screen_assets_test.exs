defmodule Sanbase.MCP2.ScreenAssetsTest do
  @moduledoc "`screen_assets` called through the whole HTTP stack of `/mcp2`."
  use SanbaseWeb.ConnCase, async: false

  import Sanbase.Factory
  import Sanbase.MCP2.TestHelpers

  alias Sanbase.Metric

  doctest Sanbase.MCP2.Query.Measure

  @moduletag capture_log: true
  @window %{"from" => "2026-05-08", "to" => "2026-05-15"}
  @current ~U[2026-05-08 00:00:00Z]
  @previous ~U[2026-05-01 00:00:00Z]
  @slugs ~w(bitcoin ethereum santiment tether)

  setup do
    projects =
      Map.new(@slugs, fn slug ->
        {slug,
         insert(:random_erc20_project,
           slug: slug,
           name: slug,
           ticker: String.upcase(slug),
           coinmarketcap_id: slug
         )}
      end)

    expire_caches()
    on_exit(&expire_caches/0)

    user = insert(:user, email: "team@santiment.net")
    %{user: user, auth: authorization(user), projects: projects}
  end

  defp expire_caches() do
    Sanbase.Metric.Catalog.Directory.expire_cache!()
    Sanbase.MCP2.Catalog.MetricIndex.expire_cache!()
    Sanbase.MCP2.Catalog.AssetIndex.expire_cache!()
    Sanbase.Cache.clear_all()
  end

  defp screen(auth, arguments \\ %{}),
    do: call_tool("screen_assets", Map.merge(@window, arguments), auth)

  # `%{metric => %{slug => value}}`, or `%{slug => {previous, current}}`. Requests are sent
  # to the test.
  defp stub_values(by_metric) do
    test = self()

    Mimic.stub(Metric, :aggregated_timeseries_data, fn metric, %{slug: slugs}, from, to, opts ->
      send(test, {:fetched, metric, slugs, {from, to}, opts})

      case Map.fetch!(by_metric, metric) do
        :error -> {:error, "timeout"}
        values when is_list(slugs) -> {:ok, Map.new(slugs, &{&1, pick(values[&1], from)})}
        values -> {:ok, %{value: pick(values[slugs], from)}}
      end
    end)
  end

  defp pick({previous, current}, from),
    do: if(DateTime.compare(from, @current) == :lt, do: previous, else: current)

  defp pick(value, _from), do: value

  defp data(text) do
    [_, rest] = String.split(text, "## data\n", parts: 2)

    [_population | rows] =
      rest |> String.split("\n## notes") |> hd() |> String.split("\n", trim: true)

    rows |> Enum.drop(1) |> Enum.map(&String.split(&1, ","))
  end

  defp slugs(text), do: text |> data() |> Enum.map(&hd/1)

  defp price_change(extra),
    do: Map.merge(%{"metric" => "price_usd", "measure" => "change"}, extra)

  @caps %{"bitcoin" => 900.0, "ethereum" => 300.0, "tether" => 200.0, "santiment" => 1.0}

  describe "ranking" do
    test "by market cap when nothing else is asked for", %{auth: auth} do
      stub_values(%{"marketcap_usd" => @caps})

      assert {:ok, text} = screen(auth)
      assert text =~ "ranked by c1 (marketcap_usd, level, last), highest first · 4 of 4"
      assert text =~ "population: all crypto assets · eligible 4 · matched 4 · ranked 4"
      assert hd(data(text)) == ["bitcoin", "bitcoin", "BITCOIN", "900"]
      assert slugs(text) == ~w(bitcoin ethereum tether santiment)
    end

    test "pages do not overlap when values are equal", %{auth: auth} do
      stub_values(%{"marketcap_usd" => Map.new(@slugs, &{&1, 5.0})})

      assert {:ok, first} = screen(auth, %{"limit" => 2})
      assert first =~ "next_offset: 2"
      assert {:ok, second} = screen(auth, %{"limit" => 2, "offset" => 2})
      refute second =~ "next_offset"
      assert slugs(first) ++ slugs(second) == Enum.sort(@slugs)

      assert {:ok, past} = screen(auth, %{"offset" => 10})
      assert past =~ "offset 10 is past the end, there are 4 assets"
    end

    test "assets without a value are counted, not ranked", %{auth: auth} do
      stub_values(%{"marketcap_usd" => %{@caps | "ethereum" => nil}})

      assert {:ok, text} =
               screen(auth, %{"sort_by" => %{"metric" => "marketcap_usd", "direction" => "asc"}})

      assert slugs(text) == ~w(santiment tether bitcoin)
      assert text =~ "1 matching assets have no value of c1 and are not ranked"
    end

    test "by change, against the window of the same length before", %{auth: auth} do
      stub_values(%{
        "price_usd" => %{
          "bitcoin" => {100, 110},
          "ethereum" => {100, 50},
          "santiment" => {0, 5},
          "tether" => {1, 1}
        }
      })

      assert {:ok, text} = screen(auth, %{"sort_by" => price_change(%{})})

      assert for([slug, _, _, value] <- data(text), do: {slug, value}) ==
               [{"bitcoin", "10"}, {"tether", "0"}, {"ethereum", "-50"}]

      assert text =~ "[2026-05-08, 2026-05-15) vs [2026-05-01, 2026-05-08)"
      assert text =~ "empty when the value before was zero or negative"

      assert_received {:fetched, "price_usd", _, {@current, ~U[2026-05-15 00:00:00Z]}, opts}
      assert opts[:aggregation] == :last
      assert_received {:fetched, "price_usd", _, {@previous, @current}, _}
    end

    test "daily metrics use complete days only", %{auth: auth} do
      stub_values(%{"daily_active_addresses" => @caps})

      assert {:ok, _} =
               screen(auth, %{
                 "from" => "2026-05-08T10:00:00Z",
                 "to" => "2026-05-15T10:00:00Z",
                 "sort_by" => %{"metric" => "daily_active_addresses"}
               })

      # The query includes the day of `to`
      assert_received {:fetched, _, _, {@current, ~U[2026-05-14 23:59:59Z]}, _}
    end
  end

  describe "filters" do
    setup do
      stub_values(%{
        "marketcap_usd" => @caps,
        "price_usd" => %{
          "bitcoin" => {100, 110},
          "ethereum" => {100, 50},
          "santiment" => {100, 95},
          "tether" => {1, 1}
        }
      })

      :ok
    end

    test "operators, with integers and floats as thresholds", %{auth: auth} do
      for {filter, expected} <- [
            {%{"operator" => "greater_than", "threshold" => 0}, ~w(bitcoin)},
            {%{"operator" => "less_than", "threshold" => -5.5}, ~w(ethereum)},
            {%{"operator" => "between", "threshold" => -5, "threshold_max" => 0},
             ~w(tether santiment)},
            {%{"operator" => "outside", "threshold" => -5, "threshold_max" => 0},
             ~w(bitcoin ethereum)}
          ] do
        assert {:ok, text} = screen(auth, %{"filters" => [price_change(filter)]})
        assert slugs(text) == expected
      end
    end

    test "all have to match, or any", %{auth: auth} do
      filters = [
        price_change(%{"operator" => "less_than", "threshold" => 0}),
        %{"metric" => "marketcap_usd", "operator" => "greater_than", "threshold" => 250}
      ]

      assert {:ok, text} = screen(auth, %{"filters" => filters})
      assert slugs(text) == ~w(ethereum)
      assert text =~ "sort; filter > 250"
      assert text =~ "eligible 4 · matched 1 · ranked 1"

      assert {:ok, text} = screen(auth, %{"filters" => filters, "filters_combinator" => "or"})
      assert slugs(text) == ~w(bitcoin ethereum santiment)
    end

    test "nothing matches", %{auth: auth} do
      filter = price_change(%{"operator" => "greater_than", "threshold" => 1000})
      assert {:ok, text} = screen(auth, %{"filters" => [filter]})
      assert text =~ "matched 0 · ranked 0"
      assert data(text) == []
    end
  end

  describe "metrics fetched asset by asset" do
    @social "community_messages_count_telegram"

    test "see only what the other filters left, and assets the metric does not have are empty",
         %{auth: auth} do
      Mimic.stub(Metric, :available_slugs, fn _ -> {:ok, ~w(bitcoin ethereum)} end)

      stub_values(%{
        "marketcap_usd" => @caps,
        @social => %{"bitcoin" => 5, "ethereum" => 50, "tether" => 0}
      })

      assert {:ok, text} =
               screen(auth, %{
                 "filters" => [
                   %{
                     "metric" => "marketcap_usd",
                     "operator" => "greater_than",
                     "threshold" => 100
                   }
                 ],
                 "sort_by" => %{"metric" => @social}
               })

      assert slugs(text) == ~w(ethereum bitcoin)
      assert text =~ "1 matching assets have no value of c1"
      refute_received {:fetched, @social, "santiment", _, _}
      refute_received {:fetched, @social, "tether", _, _}
    end

    test "are refused for many assets", %{auth: auth} do
      for index <- 1..50, do: insert(:random_erc20_project, slug: "asset-#{index}")
      expire_caches()

      assert {:error, text} = screen(auth, %{"sort_by" => %{"metric" => @social}})
      assert text =~ "[permanent] over_budget"
      assert text =~ "at most 50 assets, 54 are left"
    end
  end

  describe "backend failures" do
    test "of what decides the answer are an error", %{auth: auth} do
      stub_values(%{"marketcap_usd" => :error})
      assert {:error, text} = screen(auth)
      assert text =~ "[transient] upstream_error: could not load marketcap_usd for 4 assets"
    end

    test "of an extra column leave it empty", %{auth: auth} do
      stub_values(%{"marketcap_usd" => @caps, "price_usd" => :error})
      assert {:ok, text} = screen(auth, %{"columns" => [%{"metric" => "price_usd"}]})
      assert slugs(text) == ~w(bitcoin ethereum tether santiment)
      assert text =~ "c2 could not be loaded, retry later"
    end

    test "are not cached", %{auth: auth} do
      stub_values(%{"marketcap_usd" => :error})
      assert {:error, _} = screen(auth)
      stub_values(%{"marketcap_usd" => @caps})
      assert {:ok, _} = screen(auth)
      assert_received {:fetched, _, _, _, _}
    end
  end

  test "extra columns are fetched only for the returned assets", %{auth: auth} do
    stub_values(%{"marketcap_usd" => @caps, "price_usd" => @caps})
    assert {:ok, _} = screen(auth, %{"limit" => 1, "columns" => [%{"metric" => "price_usd"}]})
    assert_received {:fetched, "price_usd", ["bitcoin"], _, _}
  end

  test "dev activity counts for every asset of a shared organization", %{
    auth: auth,
    projects: projects
  } do
    for {slug, organization} <- [
          {"bitcoin", "Shared"},
          {"ethereum", "shared"},
          {"ethereum", "own"}
        ] do
      insert(:github_organization, project_id: projects[slug].id, organization: organization)
    end

    values = %{"shared" => 10, "own" => 5}
    test = self()

    Mimic.stub(Metric, :aggregated_timeseries_data, fn "dev_activity", selector, _, _, _ ->
      send(test, {:organizations, selector.organizations})
      # The query fills the organizations without activity with zeros
      {:ok, Map.new(selector.organizations, &{&1, Map.get(values, &1, 0)})}
    end)

    arguments = %{
      "universe" => %{"assets" => ~w(bitcoin ethereum tether)},
      "sort_by" => %{"metric" => "dev_activity"}
    }

    assert {:ok, text} = screen(auth, arguments)
    assert_received {:organizations, organizations}
    assert Enum.count(organizations, &(&1 in ["own", "shared"])) == 2
    assert [["ethereum", _, _, "15"], ["bitcoin", _, _, "10"] | _] = data(text)

    # A part of the organizations that was not loaded is not an answer
    Sanbase.Cache.clear_all()
    Mimic.stub(Metric, :aggregated_timeseries_data, fn _, _, _, _, _ -> {:ok, %{"own" => 5}} end)
    assert {:error, text} = screen(auth, arguments)
    assert text =~ "[transient] upstream_error"
  end

  describe "universe" do
    setup do
      stub_values(%{
        "marketcap_usd" => Map.merge(@caps, %{"o-tether" => 200.0, "ck-usdt" => 200.0})
      })

      :ok
    end

    test "assets by any name, conditions are combined", %{auth: auth, projects: projects} do
      segment = insert(:market_segment, name: "Stablecoin")

      Sanbase.Repo.insert!(%Sanbase.Project.ProjectMarketSegment{
        project_id: projects["tether"].id,
        market_segment_id: segment.id
      })

      expire_caches()

      assert {:ok, text} = screen(auth, %{"universe" => %{"assets" => ["TETHER", "bitcoin"]}})
      assert slugs(text) == ~w(bitcoin tether)

      universe = %{"assets" => ["tether", "bitcoin"], "market_segments" => ["stablecoin"]}
      assert {:ok, text} = screen(auth, %{"universe" => universe})
      assert slugs(text) == ~w(tether)

      universe = %{"assets" => ["bitcoin"], "market_segments" => ["stablecoin"]}
      assert {:error, text} = screen(auth, %{"universe" => universe})
      assert text =~ "no assets match"
    end

    test "copies on other chains only when asked for", %{auth: auth} do
      insert(:random_erc20_project, slug: "o-tether", multichain_project_group_key: "tether")
      insert(:random_erc20_project, slug: "ck-usdt", coinmarketcap_id: "tether")
      expire_caches()

      assert {:ok, text} = screen(auth)
      assert slugs(text) == ~w(bitcoin ethereum tether santiment)
      assert text =~ "2 copies of tokens on other chains are left out"

      assert {:ok, text} = screen(auth, %{"universe" => %{"assets" => ["o-tether", "tether"]}})
      assert Enum.sort(slugs(text)) == ~w(o-tether tether)
    end

    test "watchlist", %{auth: auth, user: user, projects: projects} do
      {:ok, watchlist} = Sanbase.UserList.create_user_list(user, %{name: "Mine"})

      {:ok, _} =
        Sanbase.UserList.update_user_list(user, %{
          id: watchlist.id,
          list_items: [%{project_id: projects["ethereum"].id}]
        })

      assert {:ok, text} = screen(auth, %{"universe" => %{"watchlist" => "#{watchlist.id}"}})
      assert slugs(text) == ~w(ethereum)

      other = insert(:user, email: "other@santiment.net")

      {:error, _} =
        screen(authorization(other), %{"universe" => %{"watchlist" => "#{watchlist.id}"}})
    end

    test "assets traded on any of the exchanges, case is ignored", %{
      auth: auth,
      projects: projects
    } do
      for {slug, exchange} <- [
            {"bitcoin", "Binance"},
            {"tether", "Kraken"},
            {"ethereum", "Other"}
          ] do
        insert(:source_slug_mapping,
          source: "cryptocompare",
          slug: String.upcase(slug),
          project_id: projects[slug].id
        )

        Sanbase.Repo.insert!(%Sanbase.Market{
          base_asset: String.upcase(slug),
          quote_asset: "USD",
          exchange: exchange,
          source: "cryptocompare"
        })
      end

      universe = %{"exchanges" => ["binance", "Kraken"]}
      assert {:ok, text} = screen(auth, %{"universe" => universe})
      assert slugs(text) == ~w(bitcoin tether)
    end

    test "minimal volume", %{auth: auth} do
      for {slug, volume} <- [{"bitcoin", 100}, {"ethereum", 10}] do
        insert(:latest_cmc_data, coinmarketcap_id: slug, volume_usd: volume, rank: 1)
      end

      assert {:ok, text} = screen(auth, %{"min_volume_usd" => 50})
      assert slugs(text) == ~w(bitcoin)
      assert text =~ "24h volume of at least 50 USD now"
    end
  end

  test "invalid arguments", %{auth: auth} do
    filter = %{"metric" => "price_usd", "operator" => "between", "threshold" => 1}
    column = %{"metric" => "price_usd"}

    for {arguments, message} <- [
          {%{"limit" => 101}, "limit must be between 1 and 100"},
          {%{"offset" => -1}, "offset must be at least 0"},
          {%{"filters" => List.duplicate(filter, 6)}, "at most 5 filters"},
          {%{"columns" => List.duplicate(column, 9)}, "at most 8 columns"},
          {%{"filters" => [filter]}, "filters[1]: between needs threshold_max"},
          {%{"filters" => [Map.put(filter, "threshold_max", 0)]}, "must not be below threshold"},
          {%{"filters" => [%{filter | "operator" => "less_than"} |> Map.put("threshold_max", 3)]},
           "only with between and outside"},
          {%{"sort_by" => %{"metric" => "price_us"}}, "Did you mean: price_usd"},
          {%{"sort_by" => %{"metric" => "twitter_followers"}}, "cannot be used in a screen"},
          {%{"sort_by" => %{"metric" => "funding_rates_aggregated_by_exchange"}},
           "cannot be used in a screen"},
          {%{"sort_by" => %{"metric" => "daily_active_addresses", "aggregation" => "sum"}},
           "would count the same ones repeatedly"},
          {%{
             "from" => "2026-05-08T01:00:00Z",
             "to" => "2026-05-08T09:00:00Z",
             "sort_by" => %{"metric" => "daily_active_addresses"}
           }, "no complete day"},
          {%{"universe" => %{"segments" => ["DeFi"]}}, "has no argument \"segments\""},
          {%{"universe" => %{"exchanges" => ["Nope"]}}, "no assets are known to trade on Nope"}
        ] do
      assert {:error, text} = screen(auth, arguments)
      assert text =~ message
    end
  end
end

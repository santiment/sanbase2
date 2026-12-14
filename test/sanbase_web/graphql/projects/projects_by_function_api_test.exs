defmodule SanbaseWeb.Graphql.ProjectsByFunctionApiTest do
  use SanbaseWeb.ConnCase, async: true

  alias Sanbase.Clickhouse.MetricAdapter

  import SanbaseWeb.Graphql.TestHelpers
  import Sanbase.Factory

  setup do
    infr_eth = committed_infrastructure("ETH")

    # Unique slugs and market segment names: other async tests insert the same
    # ones, and inserts into a unique index wait on each other.
    #
    # xrp and xrp2 tie on rank and are ordered by slug, so their bases differ in a
    # letter before the suffix: with "xrp-71106" and "xrp2-71170", a collation that
    # ignores "-" (glibc's en_US.UTF-8) compares the suffix digits and puts xrp2 first.
    bases = %{xrp: "xrp-a", xrp2: "xrp-b"}

    s =
      Map.new(~w(tether dai ethereum bitcoin xrp xrp2 maker santiment)a, fn key ->
        {key, unique_str(Map.get(bases, key, Atom.to_string(key)))}
      end)

    stablecoin = insert(:market_segment, %{name: unique_str("stablecoin")})
    coin = insert(:market_segment, %{name: unique_str("coin")})
    mineable = insert(:market_segment, %{name: unique_str("mineable")})

    p1 =
      insert(:project, %{
        ticker: "TUSD",
        slug: s.tether,
        coinmarketcap_id: s.tether,
        market_segments: [stablecoin]
      })

    insert(:latest_cmc_data, %{coinmarketcap_id: s.tether, rank: 4, volume_usd: 3_000_000_000})

    insert(:random_erc20_project, %{
      ticker: "DAI",
      slug: s.dai,
      coinmarketcap_id: s.dai,
      market_segments: [stablecoin],
      infrastructure: infr_eth
    })

    insert(:latest_cmc_data, %{coinmarketcap_id: s.dai, rank: 40, volume_usd: 15_000_000})

    p2 =
      insert(:project, %{
        ticker: "ETH",
        slug: s.ethereum,
        coinmarketcap_id: s.ethereum,
        market_segments: [mineable]
      })

    insert(:latest_cmc_data, %{coinmarketcap_id: s.ethereum, rank: 2, volume_usd: 3_000_000_000})

    p3 =
      insert(:project, %{
        ticker: "BTC",
        slug: s.bitcoin,
        coinmarketcap_id: s.bitcoin,
        market_segments: [mineable]
      })

    insert(:latest_cmc_data, %{coinmarketcap_id: s.bitcoin, rank: 1, volume_usd: 15_000_000_000})

    p4 =
      insert(:project, %{
        ticker: "XRP",
        slug: s.xrp,
        coinmarketcap_id: s.xrp,
        market_segments: [mineable]
      })

    insert(:latest_cmc_data, %{coinmarketcap_id: s.xrp, rank: 3, volume_usd: 1_000_000_000})

    insert(:project, %{
      ticker: "ANOTHER_XRP",
      slug: s.xrp2,
      coinmarketcap_id: s.xrp,
      market_segments: [mineable]
    })

    insert(:random_erc20_project, %{
      ticker: "MKR",
      slug: s.maker,
      coinmarketcap_id: s.maker,
      market_segments: [coin],
      infrastructure: infr_eth
    })

    insert(:latest_cmc_data, %{coinmarketcap_id: s.maker, rank: 20, volume_usd: 150_000_000})

    insert(:random_erc20_project, %{
      ticker: "SAN",
      slug: s.santiment,
      coinmarketcap_id: s.santiment,
      market_segments: [coin],
      infrastructure: infr_eth
    })

    insert(:latest_cmc_data, %{coinmarketcap_id: s.santiment, rank: 95, volume_usd: 100_000})

    conn = build_conn()

    {:ok, conn: conn, p1: p1, p2: p2, p3: p3, p4: p4, slugs: s, stablecoin: stablecoin.name}
  end

  test "wrong metric name in order_by returns an error", context do
    %{conn: conn, p1: p1} = context

    function = %{
      "name" => "selector",
      "args" => %{
        "pagination" => %{"page" => 1, "pageSize" => 2},
        "orderBy" => %{
          "metric" => "aily_active_addresses",
          "from" => "#{Timex.shift(Timex.now(), days: -7)}",
          "to" => "#{Timex.now()}",
          "aggregation" => "#{:last}",
          "direction" => :asc
        }
      }
    }

    Mimic.stub(MetricAdapter, :slugs_by_filter, fn _, _, _, _, _, _ -> {:ok, [p1.slug]} end)
    Mimic.stub(MetricAdapter, :slugs_order, fn _, _, _, _, _ -> {:ok, [p1.slug]} end)

    error_msg =
      execute_query(conn, query(function))
      |> get_in(["errors", Access.at(0), "message"])

    assert error_msg =~
             "The metric 'aily_active_addresses' is not supported, is deprecated or is mistyped"

    assert error_msg =~ "Did you mean the timeseries metric 'daily_active_addresses'?"
  end

  describe "malformed order_by returns an error" do
    test "with an invalid dynamic datetime", %{conn: conn} do
      error_msg =
        order_by_error(conn, %{"dynamicFrom" => "1x", "dynamicTo" => "now"}, fn order_by ->
          Map.drop(order_by, ["from", "to"])
        end)

      assert error_msg =~ "Invalid selector"
      assert error_msg =~ "not a valid interval"
    end

    test "with an unknown direction", %{conn: conn} do
      error_msg = order_by_error(conn, %{"direction" => "not_a_known_direction_atom"})
      assert error_msg =~ "Invalid selector"
    end

    test "without from and to", %{conn: conn} do
      error_msg =
        order_by_error(conn, %{"from" => nil, "to" => nil}, fn order_by ->
          Map.drop(order_by, ["from", "to"])
        end)

      assert error_msg =~ "It needs metric, from, to and direction"
    end

    defp order_by_error(conn, overrides, transform \\ & &1) do
      order_by =
        %{
          "metric" => "daily_active_addresses",
          "from" => "#{Timex.shift(Timex.now(), days: -7)}",
          "to" => "#{Timex.now()}",
          "direction" => "asc"
        }
        |> Map.merge(overrides)
        |> transform.()

      function = %{"name" => "selector", "args" => %{"orderBy" => order_by}}

      execute_query(conn, query(function))
      |> get_in(["errors", Access.at(0), "message"])
    end
  end

  test "wrong metric name in filters returns an error", context do
    %{conn: conn, p1: p1} = context

    function = %{
      "name" => "selector",
      "args" => %{
        "filters" => [
          %{
            "metric" => "rice_usd",
            "from" => "#{Timex.shift(Timex.now(), days: -7)}",
            "to" => "#{Timex.now()}",
            "aggregation" => "#{:last}",
            "operator" => "#{:greater_than_or_equal_to}",
            "threshold" => 10
          }
        ]
      }
    }

    Mimic.stub(MetricAdapter, :slugs_by_filter, fn _, _, _, _, _, _ -> {:ok, [p1.slug]} end)
    Mimic.stub(MetricAdapter, :slugs_order, fn _, _, _, _, _ -> {:ok, [p1.slug]} end)

    error_msg =
      execute_query(conn, query(function))
      |> get_in(["errors", Access.at(0), "message"])

    assert error_msg =~ "The metric 'rice_usd' is not supported, is deprecated or is mistyped"
    assert error_msg =~ "Did you mean the timeseries metric 'price_usd'?"
  end

  test "projects by function for selector", context do
    %{conn: conn, p1: p1, p2: p2, p3: p3, p4: p4} = context

    function = %{
      "name" => "selector",
      "args" => %{
        "pagination" => %{"page" => 1, "pageSize" => 2},
        "orderBy" => %{
          "metric" => "daily_active_addresses",
          "from" => "#{Timex.shift(Timex.now(), days: -7)}",
          "to" => "#{Timex.now()}",
          "aggregation" => "#{:last}",
          "direction" => :asc
        },
        "filters" => [
          %{
            "metric" => "daily_active_addresses",
            "from" => "#{Timex.shift(Timex.now(), days: -7)}",
            "to" => "#{Timex.now()}",
            "aggregation" => "#{:last}",
            "operator" => "#{:greater_than_or_equal_to}",
            "threshold" => 10
          }
        ]
      }
    }

    Mimic.stub(MetricAdapter, :slugs_by_filter, fn _, _, _, _, _, _ ->
      {:ok, [p1.slug, p2.slug, p3.slug, p4.slug]}
    end)

    Mimic.stub(MetricAdapter, :slugs_order, fn _, _, _, _, _ ->
      {:ok, [p1.slug, p2.slug, p3.slug, p4.slug]}
    end)

    result =
      execute_query(conn, query(function))
      |> get_in(["data", "allProjectsByFunction"])

    projects = result["projects"]
    stats = result["stats"]

    assert stats == %{"projectsCount" => 4}
    assert length(projects) == 2
    slugs = Enum.map(projects, & &1["slug"])

    assert slugs == [p1.slug, p2.slug]
  end

  test "projects by function for selector with filersCombinator OR", context do
    %{conn: conn, p1: p1, p2: p2, p3: p3, p4: p4} = context

    function = %{
      "name" => "selector",
      "args" => %{
        "filtersCombinator" => :or,
        "filters" => [
          %{
            "metric" => "daily_active_addresses",
            "from" => "#{Timex.shift(Timex.now(), days: -7)}",
            "to" => "#{Timex.now()}",
            "aggregation" => "#{:last}",
            "operator" => "#{:greater_than_or_equal_to}",
            "threshold" => 100
          },
          %{
            "metric" => "nvt",
            "from" => "#{Timex.shift(Timex.now(), days: -7)}",
            "to" => "#{Timex.now()}",
            "aggregation" => "#{:last}",
            "operator" => "#{:greater_than}",
            "threshold" => 10
          }
        ]
      }
    }

    Mimic.stub(MetricAdapter, :slugs_by_filter, fn
      "daily_active_addresses", _, _, _, _, _ -> {:ok, [p1.slug, p2.slug, p3.slug]}
      "nvt", _, _, _, _, _ -> {:ok, [p2.slug, p3.slug, p4.slug]}
    end)

    result =
      execute_query(conn, query(function))
      |> get_in(["data", "allProjectsByFunction"])

    projects = result["projects"]
    stats = result["stats"]

    assert stats == %{"projectsCount" => 4}
    assert length(projects) == 4

    slugs = Enum.map(projects, & &1["slug"]) |> Enum.sort()
    assert slugs == [p1.slug, p2.slug, p3.slug, p4.slug] |> Enum.sort()
  end

  test "empty filter returns all projects", context do
    function = %{"name" => "selector", "args" => %{"filters" => []}}

    result =
      execute_query(context.conn, query(function))
      |> get_in(["data", "allProjectsByFunction", "projects"])

    projects_count = Sanbase.Project.List.projects_count()
    assert length(result) == projects_count
  end

  test "pagination works with empty filter", context do
    function = %{
      "name" => "selector",
      "args" => %{
        "filters" => [],
        "pagination" => %{"page" => 1, "page_size" => 5}
      }
    }

    result =
      execute_query(context.conn, query(function))
      |> get_in(["data", "allProjectsByFunction", "projects"])

    assert length(result) == 5
  end

  test "erc20 filter returns all erc20 projects", context do
    function = %{"name" => "selector", "args" => %{"filters" => [%{"name" => "erc20"}]}}

    result =
      execute_query(context.conn, query(function))
      |> get_in(["data", "allProjectsByFunction", "projects"])

    projects_count = Sanbase.Project.List.erc20_projects_count()
    assert length(result) == projects_count
  end

  test "pagination works with erc20 filter ", context do
    function = %{
      "name" => "selector",
      "args" => %{
        "filters" => [%{"name" => "erc20"}],
        "pagination" => %{"page" => 1, "page_size" => 3}
      }
    }

    result =
      execute_query(context.conn, query(function))
      |> get_in(["data", "allProjectsByFunction", "projects"])

    assert length(result) == 3
  end

  test "projects by function for market segments", %{conn: conn, slugs: s, stablecoin: stablecoin} do
    function = %{"name" => "market_segment", "args" => %{"market_segment" => stablecoin}}

    result = execute_query(conn, query(function))
    projects = result["data"]["allProjectsByFunction"]["projects"]
    slugs = Enum.map(projects, & &1["slug"]) |> Enum.sort()

    assert slugs == [s.dai, s.tether]
  end

  test "projects by function for top erc20 projects", %{conn: conn, slugs: s} do
    function = %{"name" => "top_erc20_projects", "args" => %{"size" => 2}}
    result = execute_query(conn, query(function))
    projects = result["data"]["allProjectsByFunction"]["projects"]

    assert projects == [
             %{"slug" => s.maker},
             %{"slug" => s.dai}
           ]
  end

  test "projects by function for top all projects - size argument", %{conn: conn, slugs: s} do
    function = %{"name" => "top_all_projects", "args" => %{"size" => 3}}
    result = execute_query(conn, query(function, ["rank"]))
    projects = result["data"]["allProjectsByFunction"]["projects"]

    assert length(projects) == 3

    assert [
             %{"slug" => s.bitcoin, "rank" => 1},
             %{"slug" => s.ethereum, "rank" => 2},
             %{"slug" => s.xrp, "rank" => 3}
           ] == projects
  end

  test "projects by function for top all projects - rank_up_to argument", %{conn: conn, slugs: s} do
    function = %{"name" => "top_all_projects", "args" => %{"rank_up_to" => 3}}
    result = execute_query(conn, query(function, ["rank"]))
    projects = result["data"]["allProjectsByFunction"]["projects"]

    # xrp and another-xrp have the same rank. So with rank_up_to=3 we return 4 projects,
    # thus testing that it behaves differently compared to size=3
    assert length(projects) == 4

    assert [
             %{"slug" => s.bitcoin, "rank" => 1},
             %{"slug" => s.ethereum, "rank" => 2},
             %{"slug" => s.xrp, "rank" => 3},
             %{"slug" => s.xrp2, "rank" => 3}
           ] == projects
  end

  test "projects by function for min volume", %{conn: conn, slugs: s} do
    function = %{"name" => "min_volume", "args" => %{"min_volume" => 1_000_000_000}}
    result = execute_query(conn, query(function, [:volume_usd]))
    projects = result["data"]["allProjectsByFunction"]["projects"]

    slugs = projects |> Enum.map(& &1["slug"])
    volumes = projects |> Enum.map(& &1["volumeUsd"])

    assert slugs == [s.bitcoin, s.ethereum, s.xrp, s.xrp2, s.tether]
    assert Enum.all?(volumes, &Kernel.>=(&1, 1_000_000_000))
  end

  test "projects by function for slug list", %{conn: conn, slugs: s} do
    function = %{"name" => "slugs", "args" => %{"slugs" => [s.bitcoin, s.santiment]}}
    result = execute_query(conn, query(function))
    projects = result["data"]["allProjectsByFunction"]["projects"]

    assert %{"slug" => s.bitcoin} in projects
    assert %{"slug" => s.santiment} in projects
  end

  defp query(function, additional_fields \\ []) when is_map(function) do
    function = function |> Jason.encode!()

    ~s| {
      allProjectsByFunction(
        function: '#{function}'
        ) {
         projects{
           slug
           #{additional_fields |> Enum.join(" ")}
         }
         stats{
           projectsCount
         }
      }
    } | |> String.replace(~r|\"|, ~S|\\"|) |> String.replace(~r|'|, ~S|"|)
  end
end

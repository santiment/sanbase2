defmodule Sanbase.MCP2.SearchAssetsTest do
  @moduledoc "`search_assets` called through the whole HTTP stack of `/mcp2`."
  use SanbaseWeb.ConnCase, async: false

  import Sanbase.Factory
  import Sanbase.MCP2.TestHelpers

  alias Sanbase.Clickhouse.ExchangeAddress
  alias Sanbase.MCP2.Catalog.AssetIndex
  alias Sanbase.MCP2.Catalog.MetricIndex
  alias Sanbase.Metric
  alias Sanbase.Metric.Catalog.Directory

  @moduletag capture_log: true

  setup do
    expire_caches()
    on_exit(&expire_caches/0)

    eth = Sanbase.Repo.get_by!(Sanbase.Model.Infrastructure, code: "ETH")
    defi = insert(:market_segment, name: "DeFi")
    layer1 = insert(:market_segment, name: "Layer 1")
    ecosystem = insert(:ecosystem, ecosystem: "ethereum")

    project("ethereum", "Ethereum", "ETH", 2, %{
      infrastructure: eth,
      market_segments: [layer1]
    })
    |> add_ecosystem(ecosystem)

    project("ethereum-classic", "Ethereum Classic", "ETC", 31, %{market_segments: [layer1]})

    project("ether-fi", "ether.fi", "ETHFI", 112, %{
      infrastructure: eth,
      market_segments: [defi],
      contract_addresses: [build(:contract_address, address: "0xFe0c")]
    })
    |> add_ecosystem(ecosystem)

    project("tether", "Tether", "USDT", 3, %{infrastructure: eth, market_segments: []})
    project("hidden-eth", "Hidden", "HETH", 4, %{is_hidden: true})

    user = insert(:user, email: "team@santiment.net")
    %{user: user, auth: authorization(user)}
  end

  defp expire_caches() do
    Directory.expire_cache!()
    MetricIndex.expire_cache!()
    AssetIndex.expire_cache!()
    Sanbase.Cache.clear_all()
  end

  defp project(slug, name, ticker, rank, attrs) do
    insert(:latest_cmc_data, coinmarketcap_id: slug, rank: rank)

    insert(
      :random_project,
      Map.merge(%{slug: slug, name: name, ticker: ticker, contract_addresses: []}, attrs)
    )
  end

  defp add_ecosystem(project, ecosystem),
    do: {:ok, _} = Sanbase.ProjectEcosystemMapping.create(project.id, ecosystem.id)

  defp search_assets(auth, arguments), do: call_tool("search_assets", arguments, auth)

  defp slugs(text) do
    text
    |> String.split("\n## notes")
    |> hd()
    |> String.split("\n")
    |> Enum.drop(2)
    |> Enum.map(&(&1 |> String.split(",") |> hd()))
  end

  describe "search" do
    test "exact, then prefix, then contained", %{auth: auth} do
      {:ok, text} = search_assets(auth, %{"query" => "eth"})

      assert text == """
             # search_assets · query="eth" · 4 of 4 · relevance, then market-cap rank
             slug,name,ticker,type,rank,matched
             ethereum,Ethereum,ETH,crypto,2,ticker exact
             ethereum-classic,Ethereum Classic,ETC,crypto,31,name prefix
             ether-fi,ether.fi,ETHFI,crypto,112,ticker prefix
             tether,Tether,USDT,crypto,3,name contains
             ## notes
             - "eth" as an asset argument of the other tools is ethereum.\
             """
    end

    test "the asset that the other tools take is first", %{auth: auth} do
      project("gold-token", "Gold Token", "GOLD", 900, %{})
      AssetIndex.expire_cache!()

      {:ok, text} = search_assets(auth, %{"query" => "gold"})
      assert ["gold", "gold-token"] = slugs(text)
    end

    test "by contract and by a misspelled name", %{auth: auth} do
      {:ok, text} = search_assets(auth, %{"query" => "0xfe0c"})
      assert text =~ "ether-fi,ether.fi,ETHFI,crypto,112,contract exact"

      {:ok, text} = search_assets(auth, %{"query" => "etherium"})
      assert text =~ "ethereum,Ethereum,ETH,crypto,2,name similar"
    end

    test "sort by rank and pages", %{auth: auth} do
      {:ok, text} =
        search_assets(auth, %{"query" => "eth", "sort" => "rank", "limit" => 2, "offset" => 1})

      assert slugs(text) == ["tether", "ethereum-classic"]
      assert text =~ "2 of 4 · market-cap rank"
      assert text =~ "- next_offset: 3"

      {:ok, text} = search_assets(auth, %{"query" => "eth", "offset" => 10})
      assert text =~ "offset 10 is past the last row"
    end

    test "nothing is found", %{auth: auth} do
      {:ok, text} = search_assets(auth, %{"query" => "zzzz"})
      assert text == "# search_assets · query=\"zzzz\" · 0 of 0\nno assets match"
    end
  end

  describe "filters" do
    test "names are matched without case, a list means any of them", %{auth: auth} do
      {:ok, text} = search_assets(auth, %{"market_segments" => ["defi", "layer 1"]})
      assert slugs(text) == ["ethereum", "ethereum-classic", "ether-fi"]
      assert text =~ "slug,name,ticker,type,rank\n"

      {:ok, text} =
        search_assets(auth, %{"ecosystems" => ["ethereum"], "infrastructure" => "eth"})

      assert slugs(text) == ["ethereum", "ether-fi"]
    end

    test "unknown names get suggestions", %{auth: auth} do
      assert {:error, "[permanent] unknown_segment" <> rest} =
               search_assets(auth, %{"market_segments" => ["Layer1"]})

      assert rest =~ "Did you mean: Layer 1?"

      assert {:error, "[permanent] unknown_infrastructure" <> rest} =
               search_assets(auth, %{"infrastructure" => "zzz"})

      assert rest =~ "ETH"
    end

    test "types", %{auth: auth} do
      {:ok, _} =
        Sanbase.NonCryptoAsset.create(%{
          slug: "nvidia",
          name: "NVIDIA",
          ticker: "NVDA",
          asset_type: :stock
        })

      AssetIndex.expire_cache!()

      {:ok, text} = search_assets(auth, %{"asset_type" => "non_crypto", "query" => "nvda"})
      assert text =~ "nvidia,NVIDIA,NVDA,non_crypto (stock),,ticker exact"

      {:ok, text} = search_assets(auth, %{"asset_type" => "group"})
      assert "total_market" in slugs(text)
    end

    test "assets with data for a metric", %{auth: auth} do
      Mimic.stub(Metric, :available_slugs, fn "mvrv_usd" -> {:ok, ["ethereum", "tether"]} end)
      Mimic.stub(Metric, :available_group_slugs, fn _ -> {:ok, []} end)
      Mimic.stub(Metric, :available_non_crypto_asset_slugs, fn _ -> {:ok, []} end)

      {:ok, text} = search_assets(auth, %{"has_metric" => "mvrv_usd"})
      assert slugs(text) == ["ethereum", "tether"]

      assert {:error, "[permanent] unknown_metric" <> rest} =
               search_assets(auth, %{"has_metric" => "mvrv_us"})

      assert rest =~ "mvrv_usd"

      Mimic.stub(Metric, :available_slugs, fn _ -> {:error, "down"} end)

      assert {:error, "[transient] upstream_error" <> _} =
               search_assets(auth, %{"has_metric" => "mvrv_usd"})
    end

    test "wrong arguments", %{auth: auth} do
      for arguments <- [
            %{"limit" => 101},
            %{"offset" => -1},
            %{"query" => String.duplicate("a", 101)},
            %{"list_kind" => "segments", "infrastructure" => "ETH"}
          ] do
        assert {:error, "[permanent] invalid_argument" <> _} = search_assets(auth, arguments)
      end
    end
  end

  describe "lists" do
    test "segments and ecosystems count the visible assets", %{auth: auth} do
      {:ok, text} = search_assets(auth, %{"list_kind" => "segments", "query" => "layer"})

      assert text ==
               "# search_assets · segments · query=\"layer\" · 1 of 1\nsegment,assets\nLayer 1,2"

      {:ok, text} = search_assets(auth, %{"list_kind" => "ecosystems"})
      assert text =~ "ethereum,2"
    end

    test "exchanges with their chains", %{auth: auth} do
      Sanbase.Mock.prepare_mock(ExchangeAddress, :exchange_names, fn
        "ethereum" -> {:ok, ["binance", "uniswap"]}
        "bitcoin" -> {:ok, ["binance"]}
        _ -> {:ok, []}
      end)
      |> Sanbase.Mock.run_with_mocks(fn ->
        {:ok, text} = search_assets(auth, %{"list_kind" => "exchanges"})
        assert text =~ "exchange,chains\nbinance,bitcoin ethereum\nuniswap,ethereum"
      end)
    end

    test "own watchlists and the public ones, never the private ones of others", context do
      %{auth: auth, user: user} = context
      own = insert(:watchlist, user: user, name: "Mine", is_public: false)
      public = insert(:watchlist, name: "Shared", is_public: true)
      insert(:watchlist, name: "Secret", is_public: false)
      insert(:watchlist, name: "Removed", is_public: true, is_deleted: true)
      insert(:watchlist, name: "Moderated", is_public: true, is_hidden: true)

      rule = %Sanbase.WatchlistFunction{name: "top_all_projects", args: %{"size" => 5}}
      insert(:watchlist, user: user, name: "Rule", function: rule)

      Sanbase.Repo.insert!(%Sanbase.UserList.ListItem{
        user_list_id: own.id,
        project_id: Sanbase.Project.id_by_slug("ethereum")
      })

      {:ok, text} = search_assets(auth, %{"list_kind" => "watchlists"})

      assert text =~ "Mine,#{own.id},,you,private,1"
      assert text =~ "Shared,#{public.id},,other,public,0"
      assert text =~ ~r/Rule,\d+,,you,private,dynamic/
      for name <- ["Secret", "Removed", "Moderated"], do: refute(text =~ name)
    end
  end

  describe "overview" do
    test "no arguments give counts, also when the exchanges cannot be loaded", context do
      insert(:watchlist, user: context.user, name: "Mine")

      Sanbase.Mock.prepare_mock2(&ExchangeAddress.exchange_names/1, {:error, "down"})
      |> Sanbase.Mock.run_with_mocks(fn ->
        {:ok, text} = search_assets(context.auth, %{})

        assert text =~ "assets: crypto 4 · non_crypto"
        assert text =~ "segments (2): Layer 1 (2), DeFi (1)"
        assert text =~ "infrastructure (1): ETH (3)"
        assert text =~ "exchanges: could not be loaded"
        assert text =~ "your watchlists (1): Mine (id "
      end)
    end
  end
end

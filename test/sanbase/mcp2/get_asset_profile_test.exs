defmodule Sanbase.MCP2.GetAssetProfileTest do
  @moduledoc "`get_asset_profile` called through the whole HTTP stack of `/mcp2`."
  use SanbaseWeb.ConnCase, async: false

  import Sanbase.Factory
  import Sanbase.MCP2.TestHelpers

  alias Sanbase.Clickhouse.Exchanges
  alias Sanbase.Clickhouse.TopHolders
  alias Sanbase.MCP2.Catalog.AssetIndex
  alias Sanbase.MCP2.Catalog.MetricIndex
  alias Sanbase.Metric
  alias Sanbase.Metric.Catalog.Directory
  alias Sanbase.SocialData.TrendingWords

  @moduletag capture_log: true

  setup do
    expire_caches()
    on_exit(&expire_caches/0)

    insert(:latest_cmc_data,
      coinmarketcap_id: "arbitrum",
      rank: 48,
      price_usd: Decimal.new("0.6123456789"),
      market_cap_usd: Decimal.new(3_100_000_000),
      volume_usd: Decimal.new(212_400_000),
      percent_change_24h: Decimal.new("-2.06"),
      percent_change_7d: Decimal.new("4.81"),
      update_time: ~N[2026-11-24 10:05:00]
    )

    ecosystem = insert(:ecosystem, ecosystem: "arbitrum")

    insert(:random_project,
      slug: "arbitrum",
      name: "Arbitrum",
      ticker: "ARB",
      description: "Short text",
      long_description: "Arbitrum is a\nLayer 2 network.",
      infrastructure: Sanbase.Repo.get_by!(Sanbase.Model.Infrastructure, code: "ETH"),
      market_segments: [insert(:market_segment, name: "Layer 2")],
      website_link: "https://arbitrum.io",
      twitter_link: "https://twitter.com/arbitrum",
      discord_link: nil,
      email: "secret@arbitrum.io",
      contract_addresses: [build(:contract_address, address: "0x912C", label: nil)],
      github_organizations: [build(:github_organization), build(:github_organization)]
    )
    |> then(&({:ok, _} = Sanbase.ProjectEcosystemMapping.create(&1.id, ecosystem.id)))

    {:ok, _} =
      Sanbase.NonCryptoAsset.create(%{
        slug: "nvidia",
        name: "NVIDIA",
        ticker: "NVDA",
        asset_type: :stock
      })

    %{auth: authorization(insert(:user, email: "team@santiment.net"))}
  end

  defp expire_caches() do
    Directory.expire_cache!()
    MetricIndex.expire_cache!()
    AssetIndex.expire_cache!()
    Sanbase.Cache.clear_all()
  end

  defp profile(auth, arguments), do: call_tool("get_asset_profile", arguments, auth)

  test "the default sections", %{auth: auth} do
    {:ok, text} = profile(auth, %{"assets" => ["ARB"]})

    assert text == """
           # get_asset_profile · 1 asset
           ## arbitrum — Arbitrum (ARB) · crypto · rank 48
           identity: Arbitrum is a Layer 2 network.
           classification: infrastructure ETH · segments: Layer 2 · ecosystems: arbitrum
           market (as of 2026-11-24T10:05Z): price $0.612346 · market cap $3.1B · volume 24h $212.4M · 24h -2.1% · 7d +4.8%
           ## notes
           - resolved: ARB -> arbitrum (ticker)
           - More sections: include=["links", "contracts", "dev", "data", "whales", "trending"]\
           """
  end

  test "non-crypto assets and groups have no market snapshot", %{auth: auth} do
    {:ok, text} = profile(auth, %{"assets" => ["nvidia", "total_market"]})

    assert text =~ "# get_asset_profile · 2 assets"
    assert text =~ "## nvidia — NVIDIA (NVDA) · non_crypto (stock)\nidentity: no description"
    assert text =~ "market: not available for non_crypto assets"
    assert text =~ "## total_market — total_market · group"

    all = ~w(links contracts dev data whales trending)
    Mimic.stub(Metric, :available_metrics_for_selector, fn _, _ -> {:ok, []} end)

    {:ok, text} =
      profile(auth, %{
        "assets" => ["nvidia", "total_market"],
        "include" => all,
        "from" => "utc_now-1d",
        "to" => "utc_now"
      })

    assert text =~ "links: none"
    assert text =~ "whales: not available for group assets"
  end

  test "a snapshot that is no longer updated is not shown", %{auth: auth} do
    insert(:latest_cmc_data, coinmarketcap_id: "dead", update_time: ~N[2024-01-01 00:00:00])
    insert(:random_project, slug: "dead")
    insert(:random_project, slug: "never")

    {:ok, text} = profile(auth, %{"assets" => ["dead", "never"], "include" => ["market"]})
    assert text =~ "market: no recent snapshot, the last one is from 2024-01-01T00:00Z"
    assert text =~ "market: no snapshot\n"
  end

  test "links and contracts, without the email", %{auth: auth} do
    {:ok, text} =
      profile(auth, %{"assets" => ["arbitrum"], "include" => ["contracts", "links"]})

    assert text =~ "links: website https://arbitrum.io · twitter https://twitter.com/arbitrum"
    assert text =~ "contracts:\n- 0x912C (18 decimals)"
    refute text =~ "secret@"
    refute text =~ "identity:"
  end

  describe "dev" do
    test "the window is required", %{auth: auth} do
      assert {:error, "[permanent] invalid_argument: from is required" <> _} =
               profile(auth, %{"assets" => ["arbitrum"], "include" => ["dev"]})
    end

    test "activity and contributors over the window", %{auth: auth} do
      insert(:random_project, slug: "no-github", github_organizations: [])

      Mimic.stub(Metric, :aggregated_timeseries_data, fn metric, %{slug: slugs}, from, to ->
        assert slugs == ["arbitrum", "no-github"]
        assert {from, to} == {~U[2026-10-01 00:00:00Z], ~U[2026-11-01 00:00:00Z]}
        {:ok, %{"arbitrum" => if(metric == "dev_activity", do: 1234.0, else: 56)}}
      end)

      {:ok, text} =
        profile(auth, %{
          "assets" => ["arbitrum", "no-github"],
          "include" => ["dev"],
          "from" => "2026-10-01",
          "to" => "2026-11-01"
        })

      assert text =~
               "dev (2026-10-01 to 2026-11-01): 1234 events (dev_activity version 1.0) · " <>
                 "56 contributors (dev_activity_contributors_count) · " <>
                 "summed over 2 GitHub organizations"

      assert text =~ "no data, no GitHub organization is tracked"
    end
  end

  test "data counts the metrics by category", %{auth: auth} do
    Mimic.stub(Metric, :available_metrics_for_selector, fn %{slug: "arbitrum"}, _opts ->
      {:nocache, {:ok, ["price_usd", "mvrv_usd", "not_in_the_catalog"]}}
    end)

    {:ok, text} = profile(auth, %{"assets" => ["arbitrum"], "include" => ["data"]})
    assert text =~ ~r/data \(as of .*, some sources did not answer\): 2 metrics · /

    assert {:error, "[permanent] invalid_argument" <> _} =
             profile(auth, %{"assets" => ["a", "b", "c", "d"], "include" => ["data"]})
  end

  describe "whales" do
    test "holders and exchanges, each with its time", %{auth: auth} do
      holders = [
        %{
          datetime: ~U[2026-11-23 00:00:00Z],
          in_exchanges: 12.12,
          outside_exchanges: 33.06,
          in_top_holders_total: 45.17
        }
      ]

      exchanges = [
        %{
          owner: "binance",
          balance: 7_198_178.4,
          balance_change1d: -10.0,
          balance_change7d: 2_000_000.0,
          balance_change30d: nil,
          datetime: ~U[2026-11-24 10:00:00Z]
        }
      ]

      Mimic.stub(TopHolders, :percent_of_total_supply, fn _, 10, _, _, "1d" -> {:ok, holders} end)

      Sanbase.Mock.prepare_mock2(&Exchanges.recent_top_exchanges/4, {:ok, exchanges})
      |> Sanbase.Mock.run_with_mocks(fn ->
        {:ok, text} = profile(auth, %{"assets" => ["arbitrum"], "include" => ["whales"]})

        assert text =~
                 "whales, top 10 holders (as of 2026-11-23): 45.2% of the supply, " <>
                   "12.1% on exchanges and 33.1% outside"

        assert text =~ "exchange,balance,change_1d,change_7d,change_30d,last_observed"
        assert text =~ "binance,7.2M,-10,+2M,,2026-11-24T10:00Z"
        assert text =~ "whales is a snapshot"
      end)
    end

    test "a failed query takes away only its own lines", %{auth: auth} do
      Mimic.stub(TopHolders, :percent_of_total_supply, fn _, 10, _, _, "1d" ->
        {:error, "down"}
      end)

      Sanbase.Mock.prepare_mock2(&Exchanges.recent_top_exchanges/4, {:ok, []})
      |> Sanbase.Mock.run_with_mocks(fn ->
        {:ok, text} =
          profile(auth, %{"assets" => ["arbitrum"], "include" => ["identity", "whales"]})

        assert text =~ "identity: Arbitrum"
        assert text =~ "whales, top holders: could not be loaded, retry later"
        assert text =~ "whales, exchanges: no balances observed in the last 90 days"
        refute text =~ "down"
      end)
    end
  end

  test "trending has a position and a time", %{auth: auth} do
    words = [
      %{word: "btc", slug: "bitcoin", score: 5},
      %{word: "arb", slug: "arbitrum", score: 9}
    ]

    trending = %{~U[2026-11-24 09:00:00Z] => [], ~U[2026-11-24 10:00:00Z] => words}
    arguments = %{"assets" => ["arbitrum"], "include" => ["trending"]}

    Mimic.stub(TrendingWords, :get_trending_words, fn _, _, "1h", 10, :all -> {:ok, trending} end)

    {:ok, text} = profile(auth, arguments)
    assert text =~ "trending (as of 2026-11-24T10:00Z): position 1 of the top 10 words"
  end

  test "wrong arguments", %{auth: auth} do
    assert {:error, "[permanent] invalid_argument" <> _} = profile(auth, %{"assets" => []})

    assert {:error, "[permanent] invalid_argument" <> _} =
             profile(auth, %{"assets" => ["arbitrum"], "include" => ["price"]})

    assert {:error, "[permanent] unknown_asset" <> _} = profile(auth, %{"assets" => ["zzzzz"]})
  end
end

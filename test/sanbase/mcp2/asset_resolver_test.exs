defmodule Sanbase.MCP2.AssetResolverTest do
  use Sanbase.DataCase, async: false

  import Sanbase.Factory

  alias Sanbase.MCP2.AssetResolver
  alias Sanbase.MCP2.Catalog.AssetIndex
  alias Sanbase.MCP2.Error

  setup do
    AssetIndex.expire_cache!()
    on_exit(&AssetIndex.expire_cache!/0)
  end

  defp project(slug, name, ticker, rank, attrs \\ %{}) do
    if rank, do: insert(:latest_cmc_data, coinmarketcap_id: slug, rank: rank)
    insert(:random_project, Map.merge(%{slug: slug, name: name, ticker: ticker}, attrs))
  end

  test "a slug needs no explanation, in any case" do
    project("bitcoin", "Bitcoin", "BTC", 1)

    for input <- ["bitcoin", " bitcoin ", "Bitcoin", "BITCOIN"],
        do: assert(AssetResolver.resolve(input) == {:ok, "bitcoin", nil})
  end

  test "a unique ticker, name or contract is resolved with a note" do
    project("chainlink", "ChainLink Token", "LINK", 15, %{
      contract_addresses: [build(:contract_address, address: "0xAbC123")]
    })

    assert AssetResolver.resolve("link") ==
             {:ok, "chainlink", "resolved: link -> chainlink (ticker)"}

    assert AssetResolver.resolve("chainlink token") ==
             {:ok, "chainlink", "resolved: chainlink token -> chainlink (name)"}

    assert AssetResolver.resolve("0xabc123") ==
             {:ok, "chainlink", "resolved: 0xabc123 -> chainlink (contract)"}
  end

  test "the copies on other chains do not compete with the main asset" do
    project("tether", "Tether", "USDT", 3)
    project("arb-tether", "Tether", "USDT", 3, %{multichain_project_group_key: "tether"})

    assert AssetResolver.resolve("USDT") ==
             {:ok, "tether", "resolved: USDT -> tether (ticker)"}

    assert AssetResolver.resolve("arb-tether") == {:ok, "arb-tether", nil}
  end

  test "the ticker of a far bigger asset wins over the slug of a small one" do
    project("solana", "Solana", "SOL", 5)
    project("sol", "Sol Token", "SOLT", 900)

    for input <- ["SOL", "sol"] do
      assert AssetResolver.resolve(input) ==
               {:ok, "solana", "resolved: #{input} -> solana (ticker, also matches sol)"}
    end
  end

  test "a slug stays when the other asset is not far bigger" do
    project("optimism", "Optimism", "OP", 100)
    project("op", "Op Token", "OPT", 900)

    assert AssetResolver.resolve("op") == {:ok, "op", nil}
    assert {:error, %Error{code: :ambiguous_asset}} = AssetResolver.resolve("OP")
  end

  test "close candidates are listed by rank and none is picked" do
    project("small-dup", "Small", "DUP", 200)
    project("big-dup", "Big", "DUP", 50)
    project("unranked-dup", "Unranked", "DUP", nil)

    assert {:error, %Error{code: :ambiguous_asset, hints: hints}} = AssetResolver.resolve("DUP")

    assert hints == [
             "Use one of the slugs:",
             "- big-dup (Big, DUP, rank 50)",
             "- small-dup (Small, DUP, rank 200)",
             "- unranked-dup (Unranked, DUP, no rank)"
           ]
  end

  test "a token does not take the ticker or the slug of a stock" do
    insert_stock("tesla", "TSLA")
    insert_stock("amd", "AMDX")
    project("tesla-token", "Tesla Token", "TSLA", 10)
    project("amd-token", "Amd Token", "AMD", 10)

    assert {:error, %Error{code: :ambiguous_asset}} = AssetResolver.resolve("TSLA")
    assert AssetResolver.resolve("amd") == {:ok, "amd", nil}
  end

  test "the group and legacy slugs are assets" do
    assert AssetResolver.resolve("total_market") == {:ok, "total_market", nil}
    assert AssetResolver.resolve("TOTAL_MARKET") == {:ok, "TOTAL_MARKET", nil}
    assert AssetResolver.resolve("s-and-p-500") == {:ok, "s-and-p-500", nil}
  end

  test "hidden assets are unknown, similar ones are suggested" do
    project("ethereum", "Ethereum", "ETH", 2)
    project("secret-coin", "Secret", "SCRT", 3, %{is_hidden: true})

    assert {:error, %Error{code: :unknown_asset}} = AssetResolver.resolve("secret-coin")

    assert {:error, %Error{code: :unknown_asset, hints: [hint]}} =
             AssetResolver.resolve("etherium")

    assert hint =~ "ethereum"
  end

  test "a rank from an old snapshot is not used" do
    project("alive", "Alive", "LIVE", 100)

    insert(:latest_cmc_data,
      coinmarketcap_id: "dead",
      rank: 1,
      update_time: DateTime.add(DateTime.utc_now(), -30, :day)
    )

    insert(:random_project, slug: "dead", name: "Dead", ticker: "LIVE")

    assert AssetIndex.get("dead").rank == nil
    assert {:ok, "alive", _note} = AssetResolver.resolve("LIVE")
  end

  test "several assets at once: no duplicates, the first error stops" do
    project("bitcoin", "Bitcoin", "BTC", 1)
    project("ethereum", "Ethereum", "ETH", 2)

    assert AssetResolver.resolve_all(["BTC", "ethereum", "bitcoin"]) ==
             {:ok, ["bitcoin", "ethereum"], ["resolved: BTC -> bitcoin (ticker)"]}

    assert {:error, %Error{code: :unknown_asset}} = AssetResolver.resolve_all(["BTC", "zzzz"])
  end

  defp insert_stock(slug, ticker) do
    {:ok, _} =
      Sanbase.NonCryptoAsset.create(%{slug: slug, name: slug, ticker: ticker, asset_type: :stock})
  end
end

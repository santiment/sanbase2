defmodule Sanbase.MCP2.SearchMetricsTest do
  @moduledoc "`search_metrics` called through the whole HTTP stack of `/mcp2`."
  use SanbaseWeb.ConnCase, async: false

  import Sanbase.Factory
  import Sanbase.MCP2.TestHelpers

  alias Sanbase.MCP2.Catalog.MetricIndex
  alias Sanbase.Metric.Catalog.Directory
  alias Sanbase.Metric.Category.MetricCategory
  alias Sanbase.Metric.Category.MetricCategoryMapping
  alias Sanbase.Metric.Category.MetricGroup

  @moduletag capture_log: true

  setup do
    {:ok, market} = MetricCategory.create(%{name: "Market", display_order: 1})

    {:ok, prices} =
      MetricGroup.create(%{name: "Prices", category_id: market.id, display_order: 1})

    for {metric, group_id} <- [{"price_usd", prices.id}, {"marketcap_usd", nil}] do
      {:ok, _} =
        MetricCategoryMapping.create(%{
          module: "Sanbase.Price.MetricAdapter",
          metric: metric,
          category_id: market.id,
          group_id: group_id
        })
    end

    expire_caches()
    on_exit(&expire_caches/0)

    %{auth: authorization(insert(:user, email: "team@santiment.net"))}
  end

  defp expire_caches() do
    Directory.expire_cache!()
    MetricIndex.expire_cache!()
    Sanbase.MCP2.Catalog.AssetIndex.expire_cache!()
  end

  defp search(auth, arguments), do: call_tool("search_metrics", arguments, auth)

  test "free text finds the family and lists its variants", %{auth: auth} do
    {:ok, text} = search(auth, %{"query" => "exchange inflow"})

    assert text =~
             ~r/^# search_metrics · query="exchange inflow" · \d+ of \d+ families · ranked by/

    assert [first | _] = rows(text)
    assert first =~ "**exchange_inflow** (Exchange Inflow)"
    assert text =~ "differs from: exchange_inflow_usd (valued in USD)"
    assert text =~ "exchange_inflow_change_1d"
    assert text =~ "requires selector: owner|label"
  end

  test "the exact name of a variant is the first row, then its family", %{auth: auth} do
    {:ok, text} = search(auth, %{"query" => "mvrv_usd_365d"})

    assert ["- **mvrv_usd_365d**" <> _, "- **mvrv_usd**" <> _ | _] = rows(text)
  end

  test "collapse_variants=false lists every metric on its own", %{auth: auth} do
    {:ok, text} = search(auth, %{"query" => "exchange inflow", "collapse_variants" => false})

    assert text =~ "metrics · ranked by relevance"
    refute text =~ "variants:"
    assert Enum.any?(rows(text), &(&1 =~ "**exchange_inflow_change_1d**"))
  end

  test "without arguments returns the catalog map", %{auth: auth} do
    {:ok, text} = search(auth, %{})

    assert text =~ "# search_metrics · catalog map"
    assert text =~ "- **Market** (2): Other (1), Prices (1)"
    refute text =~ "**price_usd**"
  end

  test "filters by category without case, group and resolution", %{auth: auth} do
    {:ok, text} = search(auth, %{"categories" => ["market"]})
    assert ["- **marketcap_usd**" <> _, "- **price_usd**" <> _] = rows(text)

    {:ok, text} = search(auth, %{"groups" => ["Prices"]})
    assert ["- **price_usd**" <> _] = rows(text)

    {:ok, text} = search(auth, %{"categories" => ["Market"], "resolution" => "daily"})
    assert text =~ "0 results"
  end

  test "filters by selector type", %{auth: auth} do
    {:ok, text} =
      search(auth, %{"selector_type" => "holders_count", "collapse_variants" => false})

    entries = Map.new(MetricIndex.visible_entries("released"), &{&1.metric, &1})
    assert [_ | _] = metrics = names(text)
    assert Enum.all?(metrics, &(:holders_count in entries[&1].selectors))
  end

  test "pages with limit and offset without repeating rows", %{auth: auth} do
    {:ok, first} = search(auth, %{"query" => "exchange", "limit" => 3})
    assert first =~ "next_offset: 3"

    {:ok, second} = search(auth, %{"query" => "exchange", "limit" => 3, "offset" => 3})
    assert length(names(first)) == 3 and length(names(second)) == 3
    assert names(first) -- names(second) == names(first)

    {:ok, past_end} = search(auth, %{"query" => "exchange", "offset" => 5000})
    assert past_end =~ "offset 5000 is past the last row"
    refute past_end =~ "next_offset"
  end

  describe "asset" do
    setup do
      insert(:random_erc20_project, slug: "zcash")
      :ok
    end

    defp stub_asset_metrics(result),
      do: Mimic.stub(Sanbase.Metric, :available_metrics_for_selector, fn _, _ -> result end)

    test "keeps only the metrics the asset has", %{auth: auth} do
      stub_asset_metrics({:ok, ["price_usd", "exchange_inflow"]})
      {:ok, text} = search(auth, %{"query" => "exchange", "asset" => "zcash"})

      assert text =~ "asset=zcash"
      assert names(text) == ["exchange_inflow"]
    end

    test "zero results stay within the asset", %{auth: auth} do
      # No whale metric for the asset, but another one from the same (missing) group
      stub_asset_metrics({:ok, ["price_usd", "exchange_inflow"]})
      {:ok, text} = search(auth, %{"query" => "whale", "asset" => "zcash"})

      assert text =~ "no metrics matching \"whale\" have data for zcash"
      assert text =~ "closest with zcash data:\n- **exchange_inflow**"
      assert text =~ "zcash coverage: Market 1 · Uncategorized 1"
    end

    test "says when some metric sources did not answer", %{auth: auth} do
      stub_asset_metrics({:nocache, {:ok, ["price_usd"]}})
      {:ok, text} = search(auth, %{"query" => "price", "asset" => "zcash"})
      assert text =~ "metrics of zcash may be missing"
    end

    test "a failure to load the metrics is transient", %{auth: auth} do
      stub_asset_metrics({:error, "internal reason"})
      {:error, text} = search(auth, %{"asset" => "zcash"})
      assert text =~ "[transient] upstream_error: Could not load the metrics of zcash."
      refute text =~ "internal reason"
    end

    test "an unknown asset is an error", %{auth: auth} do
      {:error, text} = search(auth, %{"asset" => "no-such-asset"})
      assert text =~ "[permanent] unknown_asset: \"no-such-asset\" is not an asset."
    end
  end

  test "alpha metrics are shown only to users with alpha access", %{auth: auth} do
    Mimic.stub(Sanbase.Metric, :alpha_metrics, fn -> MapSet.new(["network_growth"]) end)
    alpha = Enum.find(MetricIndex.visible_entries("alpha"), &(&1.metric == "network_growth"))

    {:ok, text} = search(auth, %{"query" => alpha.metric, "collapse_variants" => false})
    refute alpha.metric in names(text)

    user = insert(:user, email: "alpha@santiment.net", metric_access_level: "alpha")
    {:ok, text} = search(authorization(user), %{"query" => alpha.metric})
    assert hd(names(text)) == alpha.metric
    # The status is internal, the output must not name it
    refute text =~ "status"
  end

  describe "wrong arguments are tool errors that say how to fix them" do
    test "unknown category", %{auth: auth} do
      {:error, text} = search(auth, %{"categories" => ["Markt"]})

      assert text ==
               "[permanent] unknown_category: \"Markt\" is not a category.\nDid you mean: Market?"
    end

    test "limit out of range", %{auth: auth} do
      {:error, text} = search(auth, %{"query" => "price", "limit" => 500})
      assert text == "[permanent] invalid_argument: limit must be between 1 and 50, got 500."
    end

    test "wrong type and wrong enum value", %{auth: auth} do
      assert {:error, "[permanent] invalid_argument: " <> _} = search(auth, %{"limit" => "many"})

      assert {:error, "[permanent] invalid_argument: " <> _} =
               search(auth, %{"resolution" => "weekly"})
    end

    test "an argument that does not exist", %{auth: auth} do
      {:error, text} = search(auth, %{"query" => "price", "category" => "Market"})

      assert text =~ "[permanent] invalid_argument: search_metrics has no argument \"category\"."
      assert text =~ "Did you mean: categories"
    end
  end
end

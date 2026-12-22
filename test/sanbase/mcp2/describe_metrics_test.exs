defmodule Sanbase.MCP2.DescribeMetricsTest do
  @moduledoc "`describe_metrics` called through the whole HTTP stack of `/mcp2`."
  use SanbaseWeb.ConnCase, async: false

  import Sanbase.Factory
  import Sanbase.MCP2.TestHelpers

  alias Sanbase.Clickhouse.Exchanges
  alias Sanbase.MCP2.Catalog.MetricIndex
  alias Sanbase.Metric
  alias Sanbase.Metric.Catalog.Directory

  @moduletag capture_log: true
  @per_exchange "exchange_inflow_per_exchange"

  setup do
    insert(:random_erc20_project, slug: "santiment")
    expire_caches()
    on_exit(&expire_caches/0)

    %{auth: authorization(insert(:user, email: "team@santiment.net"))}
  end

  defp expire_caches() do
    Directory.expire_cache!()
    MetricIndex.expire_cache!()
    Sanbase.MCP2.Catalog.AssetIndex.expire_cache!()
  end

  defp describe_metrics(auth, arguments), do: call_tool("describe_metrics", arguments, auth)

  defp stub_asset_data(values) do
    Mimic.stub(Metric, :first_datetime, fn _, _, _ -> {:ok, ~U[2020-05-01 00:00:00Z]} end)

    Mimic.stub(Metric, :last_datetime_computed_at, fn _, _, _ ->
      {:ok, ~U[2026-11-24 10:15:00Z]}
    end)

    Mimic.stub(Metric, :timeseries_data, fn _, _, _, to, _, _ ->
      count = length(values)

      {:ok,
       for(
         {value, index} <- Enum.with_index(values),
         do: %{datetime: DateTime.add(to, index - count, :day), value: value}
       )}
    end)
  end

  describe "descriptions" do
    test "text, unit and how to query the metric", %{auth: auth} do
      insert_metric_page("mvrv", """
      ## Definition

      Market value divided by realized value.

      ## Usage Guide

      High values mean profit.

      ## SanAPI

      `mvrv_usd`
      """)

      {:ok, text} = describe_metrics(auth, %{"metrics" => ["mvrv_usd"]})

      assert text =~ "# describe_metrics · 1 metric\n## mvrv_usd — "
      assert text =~ "definition: Market value divided by realized value."
      assert text =~ "interpretation: High values mean profit."
      assert text =~ "description_source: academy · https://academy.santiment.net/metrics/mvrv/"
      assert text =~ "unit: ratio"
      assert text =~ "additive over time: no"
      assert text =~ "min_interval: 1d"
      assert text =~ ~r/selectors: asset/
      assert text =~ "variants: mvrv_usd_"
      refute text =~ "benchmarks"
      refute text =~ "availability"
    end

    test "a deduplicated count cannot be summed", %{auth: auth} do
      {:ok, text} = describe_metrics(auth, %{"metrics" => ["daily_active_addresses"]})
      assert text =~ "additive over time: no, it counts unique addresses"
    end

    test "unknown names do not fail the known ones", %{auth: auth} do
      {:ok, text} = describe_metrics(auth, %{"metrics" => ["mvrv_usd", "mvrv_us"]})
      assert text =~ "## mvrv_usd — "
      assert text =~ ~r/## not_found\n- mvrv_us\. Did you mean: mvrv_usd/
    end

    test "only unknown names are an error", %{auth: auth} do
      assert {:error, "[permanent] unknown_metric: \"mvrv_us\" not found." <> hint} =
               describe_metrics(auth, %{"metrics" => ["mvrv_us"]})

      assert hint =~ "mvrv_usd"
    end

    test "an alpha metric is unknown to a user without the access level", %{auth: auth} do
      Mimic.stub(Metric, :alpha_metrics, fn -> MapSet.new(["network_growth"]) end)

      assert {:error, "[permanent] unknown_metric" <> _} =
               describe_metrics(auth, %{"metrics" => ["network_growth"], "asset" => "santiment"})
    end

    test "1 to 5 metrics", %{auth: auth} do
      assert {:error, text} = describe_metrics(auth, %{"metrics" => []})
      assert text =~ "1-5 names, got 0"

      metrics = ~w(a b c d e f)
      assert {:error, text} = describe_metrics(auth, %{"metrics" => metrics})
      assert text =~ "1-5 names, got 6"
    end
  end

  describe "asset data" do
    test "availability and the distribution of the daily values", %{auth: auth} do
      stub_asset_data(Enum.to_list(1..100))

      {:ok, text} = describe_metrics(auth, %{"metrics" => ["mvrv_usd"], "asset" => "santiment"})

      assert text =~ "# describe_metrics · 1 metric · asset=santiment"

      assert text =~
               "availability (santiment): yes · first 2020-05-01 · last computed 2026-11-24T10:15Z"

      assert text =~ "horizon,days,min,p10,p25,median,mean,p75,p90,max,stddev\n"
      assert text =~ "\n90d,90,11,19.9,33.25,55.5,55.5,77.75,91.1,100,25.98\n"
      assert text =~ "\nall_time,100,1,10.9,25.75,50.5,50.5,75.25,90.1,100,28.87"
    end

    test "does not give away when an extreme was or what the last value is", %{auth: auth} do
      stub_asset_data(List.duplicate(1, 50) ++ [777_123])

      {:ok, text} = describe_metrics(auth, %{"metrics" => ["mvrv_usd"], "asset" => "santiment"})

      assert text =~ "777100"
      refute text =~ "777123"
      refute text =~ ~r/latest|z_score|percentile/
    end

    test "include_benchmarks=false runs no data query", %{auth: auth} do
      stub_asset_data([])
      Mimic.reject(Metric, :timeseries_data, 6)

      arguments = %{
        "metrics" => ["mvrv_usd"],
        "asset" => "santiment",
        "include_benchmarks" => false
      }

      {:ok, text} = describe_metrics(auth, arguments)
      assert text =~ "availability (santiment): yes"
      refute text =~ "benchmarks"
    end

    test "no data for the asset", %{auth: auth} do
      stub_asset_data([])
      Mimic.stub(Metric, :first_datetime, fn _, _, _ -> {:ok, ~U[1970-01-01 00:00:00Z]} end)

      {:ok, text} = describe_metrics(auth, %{"metrics" => ["mvrv_usd"], "asset" => "santiment"})
      assert text =~ "availability (santiment): no data"
      refute text =~ "benchmarks"
    end

    test "a failed query takes away only its own line", %{auth: auth} do
      stub_asset_data([])
      Mimic.stub(Metric, :timeseries_data, fn _, _, _, _, _, _ -> {:error, "secret detail"} end)

      {:ok, text} = describe_metrics(auth, %{"metrics" => ["mvrv_usd"], "asset" => "santiment"})
      assert text =~ "definition: "
      assert text =~ "availability (santiment): yes"
      assert text =~ "benchmarks: unavailable"
      refute text =~ "secret detail"
    end

    test "a metric that needs another selector has no benchmarks", %{auth: auth} do
      {:ok, text} =
        describe_metrics(auth, %{"metrics" => [@per_exchange], "asset" => "santiment"})

      assert text =~ "benchmarks: n/a (requires selector: owner|label)"

      assert text =~
               "(required: asset, owner|label). List the values with complete_selector: owner"
    end

    test "an unknown asset", %{auth: auth} do
      assert {:error, "[permanent] unknown_asset: \"nope\"" <> _} =
               describe_metrics(auth, %{"metrics" => ["mvrv_usd"], "asset" => "nope"})
    end
  end

  describe "selector completion" do
    setup do
      # Exchanges is not a Mimic module, so its database call is replaced
      Sanbase.Mock.prepare_mock(Exchanges, :owners_by_slug_and_metric, fn _metric, _slug ->
        {:ok, ["kraken", "binance", "bitfinex", nil, "Binance_US", "binance"]}
      end)
      |> Sanbase.Mock.prepare_mock(
        Exchanges,
        :labels_by_slug_metric_and_owner,
        fn _metric, _slug, owner -> {:ok, ["deposit_of_#{owner}"]} end
      )
      |> then(&%{mocks: &1})
    end

    defp complete(%{auth: auth, mocks: mocks}, completion, arguments \\ %{}) do
      arguments =
        Map.merge(%{"metrics" => [@per_exchange], "complete_selector" => completion}, arguments)

      Sanbase.Mock.run_with_mocks(mocks, fn -> describe_metrics(auth, arguments) end)
    end

    test "values are sorted, unique and filtered by the prefix", context do
      {:ok, text} =
        complete(context, %{"field" => "owner", "prefix" => "BI"}, %{"asset" => "santiment"})

      assert text ==
               "# describe_metrics · #{@per_exchange} · asset=santiment · completing owner · " <>
                 "prefix \"BI\" · 3 of 3\nowner\nBinance_US\nbinance\nbitfinex\n## notes\n" <>
                 ~s(- in series of fetch_metrics: {"metric":"#{@per_exchange}",) <>
                 ~s("selector":{"asset":"santiment","owner":"Binance_US"}})
    end

    test "paging", context do
      {:ok, text} = complete(context, %{"field" => "owner"}, %{"limit" => 1, "offset" => 1})
      assert text =~ "1 of 4\nowner\nbinance\n## notes\n- next_offset: 2"
    end

    test "the labels of one owner", context do
      {:ok, text} = complete(context, %{"field" => "label", "owner" => "binance"})
      assert text =~ "owner=binance · completing label · 1 of 1\nlabel\ndeposit_of_binance"
    end

    test "a prefix without matches says so", context do
      {:ok, text} = complete(context, %{"field" => "owner", "prefix" => "zzz"})
      assert text =~ "None of the 4 values starts with the prefix."
    end

    test "label_fqn values that come as rows", %{auth: auth} do
      Mimic.stub(Metric, :available_label_fqns, fn "morpho_vaults_total_supplied_usd" ->
        {:ok, [["b/vault:v1"], ["a/vault:v1"]]}
      end)

      {:ok, text} =
        describe_metrics(auth, %{
          "metrics" => ["morpho_vaults_total_supplied_usd"],
          "complete_selector" => %{"field" => "label_fqn"}
        })

      assert text =~ "completing label_fqn · 2 of 2\nlabel_fqn\na/vault:v1\nb/vault:v1"
    end

    test "invalid requests", context do
      assert {:error, text} = complete(context, %{"field" => "label_fqn"})
      assert text =~ "Fields that can be completed: owner, label."

      assert {:error, text} = complete(context, %{"field" => "owner", "owner" => "binance"})
      assert text =~ "owner narrows only the values of label"

      assert {:error, text} = complete(context, %{"field" => "owner", "prefx" => "b"})
      assert text =~ "complete_selector has no argument \"prefx\"."
      assert text =~ "Did you mean: prefix?"

      assert {:error, text} = complete(context, %{"field" => "owner"}, %{"limit" => 101})
      assert text =~ "limit must be between 1 and 100"

      assert {:error, text} =
               complete(context, %{"field" => "owner"}, %{"metrics" => ["price_usd", "mvrv_usd"]})

      assert text =~ "exactly one metric"
    end
  end
end

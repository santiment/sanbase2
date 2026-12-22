defmodule Sanbase.MCP2.CatalogTest do
  # The metric index is cached in a `:persistent_term` shared by all tests
  use Sanbase.DataCase, async: false

  alias Sanbase.MCP2.Catalog.MetricFamily
  alias Sanbase.MCP2.Catalog.MetricIndex
  alias Sanbase.MCP2.Catalog.MetricSearch
  alias Sanbase.Metric.Catalog.Directory

  doctest Sanbase.MCP2.Catalog.MetricFamily
  doctest Sanbase.MCP2.Error
  doctest Sanbase.MCP2.Response

  setup do
    expire_caches()
    on_exit(&expire_caches/0)
  end

  defp expire_caches() do
    Directory.expire_cache!()
    MetricIndex.expire_cache!()
  end

  describe "MetricFamily" do
    test "every metric of the catalog has a family with a representative from that family" do
      MetricIndex.visible_entries("alpha")
      |> Enum.group_by(& &1.family, & &1.metric)
      |> Enum.each(fn {family, metrics} ->
        assert MetricFamily.representative(family, metrics) in metrics
      end)
    end

    test "the total stands for a family without a base metric" do
      metrics = ["social_volume_4chan", "social_volume_total", "social_volume_twitter"]
      assert MetricFamily.representative("social_volume", metrics) == "social_volume_total"
    end
  end

  describe "MetricIndex" do
    test "has only visible timeseries metrics" do
      metrics = MetricIndex.visible_entries("alpha") |> MapSet.new(& &1.metric)

      assert "price_usd" in metrics
      assert MapSet.subset?(metrics, Sanbase.Metric.Helper.timeseries_metrics_mapset())
      assert MapSet.size(Sanbase.Metric.hidden_metrics()) > 0
      assert MapSet.disjoint?(metrics, Sanbase.Metric.hidden_metrics())
    end

    test "alpha and beta metrics need the access level" do
      # All metrics in the test registry are released
      Mimic.stub(Sanbase.Metric, :alpha_metrics, fn -> MapSet.new(["network_growth"]) end)
      Mimic.stub(Sanbase.Metric, :beta_metrics, fn -> MapSet.new(["daily_active_addresses"]) end)
      names = fn level -> MetricIndex.visible_entries(level) |> MapSet.new(& &1.metric) end
      alpha = MapSet.intersection(Sanbase.Metric.alpha_metrics(), names.("alpha"))
      beta = MapSet.intersection(Sanbase.Metric.beta_metrics(), names.("alpha"))

      assert MapSet.size(alpha) == 1 and MapSet.size(beta) == 1
      assert MapSet.disjoint?(names.("released"), MapSet.union(alpha, beta))
      assert MapSet.disjoint?(names.("beta"), alpha)
      assert MapSet.subset?(beta, names.("beta"))
      # An unknown access level gets the least
      assert names.(nil) == names.("released")
    end
  end

  describe "MetricSearch" do
    # Query => a family that must be among the first 5
    @expected %{
      "exchange inflow" => "exchange_inflow",
      "exchange outflows in usd" => "exchange_outflow_usd",
      "how many active addresses are there" => "daily_active_addresses",
      "price" => "price_usd",
      "market cap" => "marketcap_usd",
      "mvrv" => "mvrv_usd",
      "social volume" => "social_volume",
      "development activity" => "dev_activity",
      "network growth" => "network_growth",
      "whale transactions" => "whale_transaction_count_usd",
      "dormant circulation" => "dormant_circulation",
      "funding rate" => "usdt_binance_funding_rate"
    }

    for {query, family} <- @expected do
      test "finds #{family} for \"#{query}\"" do
        entries = MetricIndex.visible_entries("released") |> Enum.reject(& &1.deprecated?)
        ranked = MetricSearch.rank(entries, unquote(query))

        families =
          ranked |> MetricSearch.collapse(entries) |> Enum.take(5) |> Enum.map(& &1.entry.family)

        assert unquote(family) in families
      end
    end

    test "every metric is the first result for its own name" do
      entries = MetricIndex.visible_entries("released")

      for %{metric: metric} <- Enum.take_every(entries, 25) do
        assert [{%{metric: ^metric}, _} | _] = MetricSearch.rank(entries, metric)
      end
    end

    test "words that no metric has are ignored and reported" do
      entries = MetricIndex.visible_entries("released")

      assert [{%{metric: "mvrv_usd"}, _} | _] = MetricSearch.rank(entries, "zzzqqq mvrv usd")
      assert MetricSearch.unmatched_words(entries, "zzzqqq mvrv usd") == ["zzzqqq"]
    end

    test "a query without known words matches nothing" do
      assert [] = MetricSearch.rank(MetricIndex.visible_entries("released"), "zzzqqq")
      assert [] = MetricSearch.rank(MetricIndex.visible_entries("released"), "of the")
    end
  end
end

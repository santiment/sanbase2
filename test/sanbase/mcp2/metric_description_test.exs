defmodule Sanbase.MCP2.MetricDescriptionTest do
  # The metric index is cached in a `:persistent_term` shared by all tests
  use Sanbase.DataCase, async: false

  import Sanbase.MCP2.TestHelpers

  alias Sanbase.MCP2.Catalog.MetricDescription
  alias Sanbase.MCP2.Catalog.MetricIndex
  alias Sanbase.MCP2.Catalog.MetricOverrides
  alias Sanbase.MCP2.Catalog.MetricSearch
  alias Sanbase.Metric.Catalog.Directory

  doctest Sanbase.MCP2.Number

  setup do
    expire_caches()
    on_exit(&expire_caches/0)
  end

  defp expire_caches() do
    Directory.expire_cache!()
    MetricIndex.expire_cache!()
  end

  defp metric(name, fields \\ []) do
    Map.merge(
      %{
        metric: name,
        name: name,
        status: "released",
        category: nil,
        min_interval: "1d",
        docs: []
      },
      Map.new(fields)
    )
  end

  defp describe_all(metrics), do: MetricDescription.build(metrics)

  describe "the source of the text" do
    test "the page that names the metric" do
      insert_metric_page("mvrv", """
      ## Definition

      Market value divided by realized value.

      ## SanAPI

      Available as `mvrv_usd`.
      """)

      assert %{
               source: "academy",
               definition: "Market value divided by realized value.",
               docs_url: "https://academy.santiment.net/metrics/mvrv/"
             } = describe_all([metric("mvrv_usd")])["mvrv_usd"]
    end

    test "the page the registry links to, when no page names the metric" do
      insert_metric_page("nvt", "## Definition\n\nNetwork value to transactions.")
      docs = ["https://academy.santiment.net/metrics/nvt#sanapi"]

      assert %{source: "academy", definition: "Network value to transactions."} =
               describe_all([metric("nvt_new", docs: docs)])["nvt_new"]
    end

    test "its own entry on a shared page is preferred to the text of the page" do
      insert_metric_page("flows", """
      ## Definition

      Three metrics.

      - `exchange_inflow` - Coins that go in.
      - `exchange_outflow` - Coins that go out.
      """)

      descriptions = describe_all([metric("exchange_inflow"), metric("exchange_outflow")])

      assert descriptions["exchange_inflow"].definition == "Coins that go in."
      assert descriptions["exchange_outflow"].definition == "Coins that go out."
    end

    test "a deprecated page is the last choice" do
      insert_metric_page("deprecated-metrics", "## Definition\n\nOld.\n\n## API\n\n- fees_usd")
      insert_metric_page("fees", "## Definition\n\nNew.\n\n## API\n\n- fees_usd\n- fees")

      assert describe_all([metric("fees_usd")])["fees_usd"].definition == "New."
    end

    test "family rules are applied one on top of the other" do
      insert_metric_page("mvrv", "## Definition\n\nA ratio.\n\n## SanAPI\n\n`mvrv_usd`")

      %{"mvrv_usd_365d_change_7d" => description} =
        describe_all(Enum.map(~w(mvrv_usd mvrv_usd_365d mvrv_usd_365d_change_7d), &metric/1))

      assert description.source == "templated"
      assert description.summary =~ "Relative change of mvrv_usd_365d over the last 7d"
      assert description.definition =~ "moved in the last 365d"
      assert description.definition =~ "A ratio."
      assert description.unit == "fraction (0.05 = +5%)"
    end

    test "the change of a metric that crosses zero comes with a warning" do
      metrics =
        ~w(exchange_balance exchange_balance_change_7d exchange_inflow exchange_inflow_change_7d)

      descriptions = describe_all(Enum.map(metrics, &metric/1))

      assert descriptions["exchange_balance_change_7d"].definition =~ "misleading sign"
      refute descriptions["exchange_inflow_change_7d"].definition =~ "misleading sign"
    end

    test "registry metadata when there is nothing else" do
      assert %{source: "metadata_fallback", definition: definition, docs_url: nil} =
               describe_all([
                 metric("stack_liveliness", name: "Liveliness", category: "On-chain")
               ])[
                 "stack_liveliness"
               ]

      assert definition ==
               "Liveliness. A metric of the On-chain category. The smallest interval is 1d."
    end

    test "a released metric does not name an unreleased base" do
      base = metric("exchange_inflow", status: "alpha")

      assert %{source: "metadata_fallback"} =
               describe_all([base, metric("exchange_inflow_usd")])["exchange_inflow_usd"]

      assert %{source: "templated"} =
               describe_all([base, metric("exchange_inflow_usd", status: "alpha")])[
                 "exchange_inflow_usd"
               ]
    end
  end

  test "the USD metric of a page about both currencies has its own unit" do
    insert_metric_page(
      "fees",
      "## Measuring Unit\n\nAmount in tokens/USD\n\n## API\n\n- fees_usd\n- fees"
    )

    descriptions = describe_all([metric("fees"), metric("fees_usd")])

    assert descriptions["fees"].unit == "Amount in tokens/USD"
    assert descriptions["fees_usd"].unit == "USD"
  end

  test "every metric of the catalog has a summary, a definition and a source" do
    for entry <- MetricIndex.visible_entries("alpha") do
      description = entry.description
      assert description.summary not in [nil, ""], entry.metric
      assert description.definition not in [nil, ""], entry.metric
      assert description.source in ~w(override academy templated metadata_fallback)
      refute description.definition =~ "{base}"
      refute description.definition =~ ~r/\\\d/
    end
  end

  test "every family rule and every override matches a metric of the catalog" do
    overrides = MetricOverrides.load()
    metrics = MetricIndex.visible_entries("alpha") |> MapSet.new(& &1.metric)

    for rule <- overrides.rules,
        do: assert(Enum.any?(metrics, &(&1 =~ rule.match)), "no metric for rule #{rule.id}")

    for {regex, words} <- overrides.keywords,
        do: assert(Enum.any?(metrics, &(&1 =~ regex)), "no metric for keywords #{words}")

    for {metric, _} <- overrides.metrics, do: assert(metric in metrics)
  end

  test "signed metrics change by a difference, deduplicated counts are marked" do
    overrides = MetricOverrides.load()

    assert MetricOverrides.change_mode(overrides, "exchange_balance") == :difference
    assert MetricOverrides.change_mode(overrides, "sentiment_weighted_total") == :difference
    assert MetricOverrides.change_mode(overrides, "price_usd") == :percent

    assert MetricOverrides.deduplicated_count(overrides, "daily_active_addresses") ==
             "unique addresses"

    assert MetricOverrides.deduplicated_count(overrides, "exchange_inflow") == nil
  end

  test "questions in plain words find the metric" do
    entries = MetricIndex.visible_entries("released")

    first = fn query, count ->
      entries
      |> MetricSearch.rank(query)
      |> MetricSearch.collapse(entries)
      |> Enum.take(count)
      |> Enum.map(& &1.entry.metric)
    end

    assert "exchange_inflow" in first.("selling pressure", 3)
    assert "exchange_balance" in first.("netflow", 3)
    assert "mvrv_usd" in first.("is bitcoin overvalued", 5)
    assert "sentiment_weighted_total" in first.("crowd mood", 10)
    assert "network_profit_loss" in first.("profit taking", 3)
  end
end

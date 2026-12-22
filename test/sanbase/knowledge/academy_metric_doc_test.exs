defmodule Sanbase.Knowledge.AcademyMetricDocTest do
  use ExUnit.Case, async: true

  alias Sanbase.Knowledge.AcademyMetricDoc

  @page """
  ---
  title: Exchange Inflow/Outflow
  description: Coins going in or out of exchanges
  ---
  import Notebox from '$components/Notebox.svelte'

  ## Definition

  There are separate metrics:

  - `exchange_inflow` - Coins moved from non-exchange to
    exchange wallets.
  - `exchange_outflow` and `exchange_out` - Coins moved out.

  ### Exchange Balance

  The [inflow](/metrics/inflow?q=(a)%20b) minus the **outflow**.

  ## How to read it

  Compare it with `price_usd`.

  ```graphql
  ## Not a heading
  ```

  ## Use Case

  Once the price went up.

  ## Measuring Unit

  Ratio

  The API returns `1.15` for 15%.

  ## SanAPI

  Available under the `exchange_balance` name.

  ```graphql
  { getMetric(metric: "exchange_inflow_usd") { metadata { metric } } }
  ```

  ## Full List of Metrics

  - exchange_inflow_change_1d
  """

  test "reads the sections of a page" do
    doc = AcademyMetricDoc.parse(@page)

    assert doc["summary"] == "Coins going in or out of exchanges"
    assert doc["definition"] =~ "There are separate metrics"
    assert doc["interpretation"] == "Compare it with price_usd."
    assert doc["unit"] == "Ratio"
    assert doc["unit_note"] == "The API returns 1.15 for 15%."
    assert doc["parse_warnings"] == []
  end

  test "finds the definition of each metric in lists and under headings" do
    assert AcademyMetricDoc.parse(@page)["metric_definitions"] == %{
             "exchange_inflow" => "Coins moved from non-exchange to exchange wallets.",
             "exchange_outflow" => "Coins moved out.",
             "exchange_out" => "Coins moved out.",
             "exchange_balance" => "The inflow minus the outflow."
           }
  end

  test "names only the metrics the page is about" do
    names = AcademyMetricDoc.parse(@page)["metric_names"]

    assert "exchange_inflow_usd" in names
    assert "exchange_inflow_change_1d" in names
    assert "exchange_balance" in names
    refute "price_usd" in names
  end

  test "units listed per metric are not the unit of the page" do
    doc =
      AcademyMetricDoc.parse("""
      ## Measuring Unit

      * `deposits` - Amount of addresses
      * `inflow` - Amount of coins
      """)

    assert doc["unit"] == nil

    assert doc["metric_units"] == %{
             "deposits" => "Amount of addresses",
             "inflow" => "Amount of coins"
           }
  end

  test "a list of units without metric names is kept as a note" do
    doc = AcademyMetricDoc.parse("## Measuring Unit\n\n- Amount in USD\n- APY in percentages\n")

    assert doc["unit"] == nil
    assert doc["unit_note"] == "Amount in USD; APY in percentages"
  end

  test "missing sections are reported and do not fail" do
    doc = AcademyMetricDoc.parse("")

    assert doc["definition"] == nil

    assert doc["parse_warnings"] == [
             "no description in the frontmatter",
             "no Definition or Description section",
             "no Measuring Unit section",
             "no metric names"
           ]
  end

  test "long texts are cut after a whole sentence" do
    assert AcademyMetricDoc.shorten("One two. Three four. Five", 21) == "One two. Three four."
    assert AcademyMetricDoc.shorten("One two three", 7) == "One two..."
    assert AcademyMetricDoc.shorten("") == nil
  end

  test "only the pages that describe metrics are parsed" do
    assert AcademyMetricDoc.metric_page?("src/content/docs/resources/metrics/mvrv/index.mdx")
    refute AcademyMetricDoc.metric_page?("src/content/docs/resources/metrics/details/access.mdx")
    refute AcademyMetricDoc.metric_page?("src/content/docs/resources/metrics/index.mdx")
    refute AcademyMetricDoc.metric_page?("src/content/docs/guides/mvrv.mdx")
  end
end

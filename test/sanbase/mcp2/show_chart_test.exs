defmodule Sanbase.MCP2.ShowChartTest do
  @moduledoc "`show_chart` called through the whole HTTP stack of `/mcp2`."
  use SanbaseWeb.ConnCase, async: false

  import Sanbase.Factory
  import Sanbase.MCP2.TestHelpers

  alias Sanbase.Metric

  @moduletag capture_log: true
  @window %{"from" => "2026-05-01", "to" => "2026-05-04", "interval" => "1d"}
  @days [~U[2026-05-01 00:00:00Z], ~U[2026-05-02 00:00:00Z], ~U[2026-05-03 00:00:00Z]]

  setup do
    for {slug, ticker} <- [{"bitcoin", "BTC"}, {"santiment", "SAN"}],
        do: insert(:random_erc20_project, slug: slug, name: slug, ticker: ticker)

    expire_caches()
    on_exit(&expire_caches/0)
    Mimic.stub(Metric, :available_slugs, fn _ -> {:ok, ~w(bitcoin santiment)} end)

    Mimic.stub(Metric, :timeseries_data, fn _metric, _selector, _from, _to, _interval, _opts ->
      {:ok, Enum.zip_with(@days, [100.0, 80.0, 120.0], &%{datetime: &1, value: &2})}
    end)

    %{auth: authorization(insert(:user, email: "team@santiment.net"))}
  end

  defp expire_caches() do
    Sanbase.Metric.Catalog.Directory.expire_cache!()
    Sanbase.MCP2.Catalog.MetricIndex.expire_cache!()
    Sanbase.MCP2.Catalog.AssetIndex.expire_cache!()
    Sanbase.Cache.clear_all()
  end

  defp series(metric, asset \\ "bitcoin"),
    do: %{"metric" => metric, "selector" => %{"asset" => asset}}

  defp chart(auth, series, arguments \\ %{}),
    do: call_tool("show_chart", arguments(series, arguments), auth)

  defp widget(auth, series) do
    params = %{"name" => "show_chart", "arguments" => arguments(series, %{})}
    rpc("tools/call", params, auth, "Claude-User")["result"]
  end

  defp arguments(series, arguments),
    do: @window |> Map.merge(arguments) |> Map.put("series", series)

  defp with_candles(result, fun) do
    Mimic.stub(Sanbase.Price, :timeseries_ohlc_data, fn _, _, _, _ -> result end)
    fun.()
  end

  defp candles() do
    {:ok,
     for day <- @days do
       %{
         datetime: day,
         open_price_usd: 90.0,
         high_price_usd: 130.0,
         low_price_usd: 70.0,
         close_price_usd: 120.0
       }
     end}
  end

  test "the summary is the one of fetch_metrics", %{auth: auth} do
    series = [series("price_usd"), series("social_volume_total")]
    assert {:ok, chart} = chart(auth, series)
    assert {:ok, metrics} = call_tool("fetch_metrics", arguments(series, %{}), auth)

    tables = fn text ->
      text |> String.split("## series") |> List.last() |> String.split("## data") |> hd()
    end

    assert String.trim(tables.(chart)) == String.trim(tables.(metrics))
    assert chart =~ "This client cannot show charts"
    refute chart =~ "## data"
  end

  test "what the widget gets", %{auth: auth} do
    with_candles(candles(), fn ->
      result = widget(auth, [series("price_ohlc"), series("social_volume_total")])
      assert [%{"text" => text}] = result["content"]
      assert text =~ "The chart is sent to the client"

      assert %{
               "slug" => "bitcoin",
               "interval" => "1d",
               "period_start" => "2026-05-01T00:00:00Z",
               "summary" => %{
                 "primary" => %{"label" => "BTC price_usd", "unit" => "usd", "current" => 120.0},
                 "overlay" => %{"label" => "BTC social_volume_total"}
               },
               "series" => [price, volume]
             } = result["structuredContent"]

      assert_in_delta result["structuredContent"]["summary"]["primary"]["change_pct"], 20, 0.001

      assert %{"style" => "candles", "name" => "price_usd", "data" => [candle | _]} = price

      assert candle == %{
               "time" => 1_777_593_600,
               "open" => 90.0,
               "high" => 130.0,
               "low" => 70.0,
               "close" => 120.0
             }

      assert %{"style" => "histogram", "data" => [%{"value" => 100.0} | _]} = volume
      assert price["color"] != volume["color"]
    end)
  end

  test "the price is a line when there are no candles", %{auth: auth} do
    for result <- [{:ok, []}, {:error, "timeout"}] do
      with_candles(result, fn ->
        result = widget(auth, [series("price_ohlc")])
        assert [%{"text" => text}] = result["content"]
        assert text =~ "no candles for s1, the price is a line"
        assert [%{"style" => "line", "data" => [_, _, _]}] = result["structuredContent"]["series"]
        assert result["structuredContent"]["summary"]["overlay"] == nil
      end)
    end
  end

  test "clients that declare the extension get the widget data", %{auth: auth} do
    params = %{"name" => "show_chart", "arguments" => arguments([series("price_usd")], %{})}
    capabilities = %{"extensions" => %{"io.modelcontextprotocol/ui" => %{}}}

    assert rpc("tools/call", params, auth, "other", capabilities)["result"]["structuredContent"]
    refute rpc("tools/call", params, auth, "other")["result"]["structuredContent"]

    refute rpc("tools/call", params, auth, "openai-mcp/1.0.0 (Codex)")["result"][
             "structuredContent"
           ]
  end

  test "the widget can be read, not by everyone", %{auth: auth} do
    %{"result" => %{"tools" => tools}} = rpc("tools/list", %{}, auth)
    stranger = authorization(insert(:user, email: "user@example.com"))

    for name <- ["show_chart", "get_social_trends"] do
      uri = Enum.find(tools, &(&1["name"] == name))["_meta"]["ui"]["resourceUri"]

      assert %{"result" => %{"contents" => [%{"text" => html, "mimeType" => type}]}} =
               rpc("resources/read", %{"uri" => uri}, auth)

      assert html =~ "<html"
      assert type == "text/html;profile=mcp-app"

      assert %{"error" => _} = rpc("resources/read", %{"uri" => uri}, stranger)
    end
  end

  test "limits and invalid arguments", %{auth: auth} do
    assert {:error, text} = chart(auth, List.duplicate(series("price_usd"), 7))
    assert text =~ "over_budget: a chart can have at most 6 series, got 7"

    assert {:error, text} =
             chart(auth, [series("price_usd")], %{"from" => "2020-01-01", "interval" => "5m"})

    assert text =~ "over_budget"
    assert text =~ "show_chart(series="
    refute text =~ "include="
    refute text =~ "raise max_points"

    assert {:error, text} = chart(auth, [series("price_usdd")])
    assert text =~ "Did you mean: price_usd"
  end
end

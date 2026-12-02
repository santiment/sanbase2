defmodule Sanbase.ExAudit.PatchTest do
  use ExUnit.Case, async: true

  alias Sanbase.ExAudit.Patch
  alias Sanbase.Metric.Registry.{Doc, Selector, Table}

  defp render(old, new) do
    %{patch: ExAudit.Diff.diff(old, new)}
    |> Patch.format_patch()
    |> Phoenix.HTML.safe_to_string()
  end

  defp text(html), do: html |> LazyHTML.from_fragment() |> LazyHTML.text()

  test "primitive changes are rendered as old → new" do
    assert text(render(%{plan: "free"}, %{plan: "max"})) =~ ~s|plan: "free" → "max"|
  end

  test "an added embed is shown by its value, as a link" do
    link = "https://academy.santiment.net/metrics/sentiment-energy"
    html = render(%{docs: []}, %{docs: [%Doc{link: link}]})

    assert text(html) =~ "docs: + [0] #{link}"
    refute html =~ "Sanbase.Metric.Registry.Doc"
    refute html =~ "added_to_list"

    assert [^link] =
             html |> LazyHTML.from_fragment() |> LazyHTML.query("a") |> LazyHTML.attribute("href")
  end

  test "removed and changed list elements" do
    html =
      render(
        %{tables: [%Table{name: "a"}, %Table{name: "b"}], selectors: [%Selector{type: "slug"}]},
        %{tables: [%Table{name: "c"}], selectors: []}
      )

    assert text(html) =~ "~ [0] name: \"a\" → \"c\""
    assert text(html) =~ "− [1] b"
    assert text(html) =~ "− [0] slug"
  end

  test "plain maps in lists keep their keys" do
    html =
      render(%{parameters: [%{"timebound" => "1y"}]}, %{
        parameters: [%{"timebound" => "1y"}, %{"timebound" => "2y"}]
      })

    assert text(html) =~ "+ [1] timebound: 2y"
  end

  test "nested map changes keep their grouping" do
    old = %{params: %{a: %{b: 1}, d: 3}}
    new = %{params: %{a: %{b: 10}, d: 30}}

    assert text(render(old, new)) =~ "a: {b: 1 → 10}"
    assert text(render(old, new)) =~ ~r/^params: \{.*\}$/
  end

  test "values are HTML escaped and non-http links are not linkified" do
    html = render(%{docs: []}, %{docs: [%Doc{link: "httpx<script>"}]})

    refute html =~ "<script>"
    assert html =~ "&lt;script&gt;"
    assert [] = html |> LazyHTML.from_fragment() |> LazyHTML.query("a") |> Enum.to_list()
  end
end

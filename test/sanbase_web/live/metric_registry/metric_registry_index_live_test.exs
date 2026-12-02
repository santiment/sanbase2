defmodule SanbaseWeb.MetricRegistryIndexLiveTest do
  use SanbaseWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Sanbase.Metric.Registry
  alias Sanbase.MetricRegistryHelpers

  @moduletag capture_log: true

  setup do
    conn = MetricRegistryHelpers.metric_registry_admin_conn()

    # Registry.create/1 puts new records in an unverified, not synced state
    metrics =
      for name <- ["zz_bulk_verify_a", "zz_bulk_verify_b", "zz_bulk_verify_c"] do
        MetricRegistryHelpers.create_registry_metric(name)
      end

    {:ok, conn: conn, metrics: metrics}
  end

  defp rendered_rows_count(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#metrics_registry > tr")
    |> Enum.count()
  end

  defp summary_count(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#{selector} .font-bold")
    |> LazyHTML.text()
    |> String.to_integer()
  end

  defp filter_by_name(view, name) do
    view
    |> element("#metric-registry-filters")
    |> render_change(%{"match_metric" => name, "sort_by" => "ID ↑"})
  end

  test "renders only the first page and loads more on demand", %{conn: conn} do
    total = length(Registry.all())
    assert total > 100

    {:ok, view, _html} = live(conn, "/admin/metric_registry")

    assert rendered_rows_count(view) == 100
    assert has_element?(view, "#metrics-count", "Showing #{total} metrics")
    assert has_element?(view, "#load-more-metrics")

    view |> element("#load-more-metrics") |> render_click()

    assert rendered_rows_count(view) == min(200, total)
  end

  test "filtering resets the rows to the matching metrics", %{conn: conn, metrics: metrics} do
    {:ok, view, _html} = live(conn, "/admin/metric_registry")

    filter_by_name(view, "zz_bulk_verify")

    assert rendered_rows_count(view) == 3
    refute has_element?(view, "#load-more-metrics")

    for m <- metrics do
      assert has_element?(view, "#metrics-#{m.id}")
    end
  end

  defp toggle_verified(view, metric, is_verified) do
    render_click(view, "update_status_is_verified", %{
      "metric_registry_id" => metric.id,
      "is_verified" => is_verified
    })
  end

  test "the dead render shows a loading text instead of 0 counters", %{conn: conn} do
    document =
      conn
      |> get("/admin/metric_registry")
      |> html_response(200)
      |> LazyHTML.from_document()

    assert document |> LazyHTML.query("#metric-registry-summary") |> Enum.empty?()
    assert document |> LazyHTML.query("#metrics-count") |> Enum.empty?()
    assert LazyHTML.text(document) =~ "Loading metrics..."
  end

  test "toggled metrics are saved only after confirmation", %{conn: conn, metrics: metrics} do
    {:ok, view, _html} = live(conn, "/admin/metric_registry")

    filter_by_name(view, "zz_bulk_verify")
    Enum.each(metrics, &toggle_verified(view, &1, true))

    # Nothing is written before the confirmation
    for m <- metrics, do: assert({:ok, %{is_verified: false}} = Registry.by_id(m.id))

    assert has_element?(view, "#show-verified-changes", "3")

    view |> element("#show-verified-changes") |> render_click()
    view |> element("#confirm-verified-changes") |> render_click()

    for m <- metrics, do: assert({:ok, %{is_verified: true}} = Registry.by_id(m.id))

    refute has_element?(view, "#verified_changes_modal")
  end

  test "toggling a metric twice stages no change", %{conn: conn, metrics: [m | _]} do
    {:ok, view, _html} = live(conn, "/admin/metric_registry")

    filter_by_name(view, "zz_bulk_verify")

    toggle_verified(view, m, true)
    assert has_element?(view, "#show-verified-changes", "1")

    toggle_verified(view, m, false)
    refute has_element?(view, "#show-verified-changes .badge")
  end

  describe "access column and plan filters" do
    test "shows the access and the min plans in one column", %{conn: conn, metrics: [m | _]} do
      {:ok, _} = Registry.update(m, %{sanbase_min_plan: "pro", sanapi_min_plan: "max"})
      {:ok, view, _html} = live(conn, "/admin/metric_registry")

      filter_by_name(view, "zz_bulk_verify")

      assert has_element?(view, "#metrics-#{m.id} [data-plan=sanbase]", "pro")
      assert has_element?(view, "#metrics-#{m.id} [data-plan=api]", "max")
    end

    test "filters by the Sanbase min plan", %{conn: conn, metrics: [m | rest]} do
      {:ok, _} = Registry.update(m, %{sanbase_min_plan: "max"})
      {:ok, view, _html} = live(conn, "/admin/metric_registry")

      view
      |> element("#metric-registry-filters")
      |> render_change(%{
        "match_metric" => "zz_bulk_verify",
        "sanbase_min_plan" => "max",
        "sort_by" => "ID ↑"
      })

      assert has_element?(view, "#metrics-#{m.id}")
      for other <- rest, do: refute(has_element?(view, "#metrics-#{other.id}"))
    end
  end

  describe "pending change requests" do
    test "are shown on the row and counted at the top", %{conn: conn, metrics: [m | _]} do
      {:ok, _} =
        Sanbase.Metric.Registry.ChangeSuggestion.create_change_suggestion(
          m,
          %{"sanbase_min_plan" => "max"},
          "notes",
          "someone@santiment.net"
        )

      {:ok, view, _html} = live(conn, "/admin/metric_registry")
      filter_by_name(view, "zz_bulk_verify")

      assert has_element?(view, "#metrics-#{m.id}", "1 pending change request")

      assert has_element?(
               view,
               "#summary-pending-change-requests",
               ~r/^\s*1\s+pending change request\s*$/
             )
    end
  end

  describe "summary counters and tri-state filters" do
    setup %{metrics: [m | _]} do
      # One of the 3 test metrics is verified but not synced - ready to sync
      {:ok, _} = Registry.update_is_verified(m, true)
      :ok
    end

    test "Ready to sync shows only the verified, not synced metrics", %{
      conn: conn,
      metrics: [m | rest]
    } do
      {:ok, view, _html} = live(conn, "/admin/metric_registry")

      view |> element("#summary-ready-to-sync") |> render_click()

      assert has_element?(view, "#metrics-#{m.id}")
      for other <- rest, do: refute(has_element?(view, "#metrics-#{other.id}"))
      assert has_element?(view, "#filter-verified[data-state=yes]")
      assert has_element?(view, "#filter-synced[data-state=no]")
    end

    test "Waiting for verification shows only the unverified metrics", %{
      conn: conn,
      metrics: [m | rest]
    } do
      {:ok, view, _html} = live(conn, "/admin/metric_registry")

      view |> element("#summary-unverified") |> render_click()

      refute has_element?(view, "#metrics-#{m.id}")
      for other <- rest, do: assert(has_element?(view, "#metrics-#{other.id}"))
    end

    test "a saved change removes rows that no longer match the filter", %{
      conn: conn,
      metrics: [m | _]
    } do
      {:ok, view, _html} = live(conn, "/admin/metric_registry")
      filter_by_name(view, "zz_bulk_verify")
      view |> element("#filter-verified") |> render_click()
      assert rendered_rows_count(view) == 1

      # Staged only - the row stays so the toggle can be reverted
      toggle_verified(view, m, false)
      assert has_element?(view, "#metrics-#{m.id}")

      view |> element("#show-verified-changes") |> render_click()
      view |> element("#confirm-verified-changes") |> render_click()

      refute has_element?(view, "#metrics-#{m.id}")
      assert rendered_rows_count(view) == 0
    end

    test "staged toggles do not change the filtered rows or the counters", %{
      conn: conn,
      metrics: [m | _]
    } do
      {:ok, view, _html} = live(conn, "/admin/metric_registry")
      filter_by_name(view, "zz_bulk_verify")
      view |> element("#filter-verified") |> render_click()
      unverified_count = summary_count(view, "#summary-unverified")

      toggle_verified(view, m, false)

      # Changing another filter keeps the staged row, so the toggle can be reverted
      view
      |> element("#metric-registry-filters")
      |> render_change(%{"match_metric" => "zz_bulk_verify_", "sort_by" => "ID ↑"})

      assert has_element?(view, "#metrics-#{m.id}")
      assert summary_count(view, "#summary-unverified") == unverified_count
    end

    test "a form change keeps the chip state", %{conn: conn, metrics: [m | _]} do
      {:ok, view, _html} = live(conn, "/admin/metric_registry")
      filter_by_name(view, "zz_bulk_verify")
      view |> element("#filter-verified") |> render_click()

      # The chips are not form inputs, so a form change (even one sent before the
      # chip click was rendered) cannot reset them
      filter_by_name(view, "zz_bulk_verify_")

      assert has_element?(view, "#filter-verified[data-state=yes]")
      assert has_element?(view, "#metrics-#{m.id}")
      assert rendered_rows_count(view) == 1
    end

    test "the counters match the lists they open", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/admin/metric_registry")

      for {counter, filter} <- [
            {"#summary-unverified", "verified=no"},
            {"#summary-ready-to-sync", "synced=no"}
          ] do
        count = summary_count(view, counter)
        view |> element(counter) |> render_click()

        assert has_element?(view, "#metrics-count", "Showing #{count} metrics"),
               "#{counter} (#{filter}) does not match the list it opens"
      end
    end

    test "a filter chip cycles any -> yes -> no -> any", %{conn: conn, metrics: [m | rest]} do
      {:ok, view, _html} = live(conn, "/admin/metric_registry")
      filter_by_name(view, "zz_bulk_verify")
      assert rendered_rows_count(view) == 3

      view |> element("#filter-verified") |> render_click()
      assert has_element?(view, "#filter-verified[data-state=yes]", "Verified")
      assert rendered_rows_count(view) == 1
      assert has_element?(view, "#metrics-#{m.id}")

      view |> element("#filter-verified") |> render_click()
      assert has_element?(view, "#filter-verified[data-state=no]", "Unverified")
      assert rendered_rows_count(view) == length(rest)
      refute has_element?(view, "#metrics-#{m.id}")

      view |> element("#filter-verified") |> render_click()
      assert has_element?(view, "#filter-verified[data-state=any]")
      assert rendered_rows_count(view) == 3
    end
  end
end

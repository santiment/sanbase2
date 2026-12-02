defmodule SanbaseWeb.MetricRegistryChangeSuggestionsLiveTest do
  use SanbaseWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Sanbase.Metric.Registry
  alias Sanbase.Metric.Registry.ChangeSuggestion

  @moduletag capture_log: true

  setup do
    conn = Sanbase.MetricRegistryHelpers.metric_registry_admin_conn()

    {:ok, metric} = Registry.by_name("price_usd_5m", "timeseries")

    {:ok, suggestion} =
      ChangeSuggestion.create_change_suggestion(
        metric,
        %{"sanbase_min_plan" => "max"},
        "Change the min plan",
        "someone@santiment.net"
      )

    {:ok, conn: conn, suggestion: suggestion}
  end

  test "the Approve & Verify button is hidden until the toggle is enabled", %{
    conn: conn,
    suggestion: suggestion
  } do
    {:ok, view, _html} = live(conn, "/admin/metric_registry/change_suggestions")

    button = "#change-request-#{suggestion.id}-approve-and-verify"

    assert has_element?(view, "#approve-and-verify-toggle")
    refute has_element?(view, button)

    view |> element("#approve-and-verify-toggle") |> render_click()
    assert has_element?(view, button)

    view |> element("#approve-and-verify-toggle") |> render_click()
    refute has_element?(view, button)
  end

  test "Approve & Verify applies the change and verifies the metric", %{
    conn: conn,
    suggestion: suggestion
  } do
    {:ok, view, _html} = live(conn, "/admin/metric_registry/change_suggestions")

    view |> element("#approve-and-verify-toggle") |> render_click()

    view
    |> element("#change-request-actions-#{suggestion.id}")
    |> render_submit(%{"action" => "approve_and_verify"})

    assert {:ok, %{status: "approved"}} = ChangeSuggestion.by_id(suggestion.id)

    assert {:ok, metric} = Registry.by_name("price_usd_5m", "timeseries")
    assert metric.sanbase_min_plan == "max"
    assert metric.is_verified == true
  end

  test "a request changed from another page is refreshed after a failed action", %{
    conn: conn,
    suggestion: suggestion
  } do
    {:ok, view, _html} = live(conn, "/admin/metric_registry/change_suggestions")
    view |> element("#approve-and-verify-toggle") |> render_click()

    # Approved from another page while this one is open
    {:ok, _} = ChangeSuggestion.update_status(suggestion.id, "approved")

    html =
      view
      |> element("#change-request-actions-#{suggestion.id}")
      |> render_submit(%{"action" => "approve_and_verify"})

    assert html =~ "Error approving and verifying the suggested changes"
    # The row is no longer listed under Pending Approval
    refute has_element?(view, "#change-request-actions-#{suggestion.id}")
  end

  test "the submitter filter shows the selected submitter", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/admin/metric_registry/change_suggestions")

    view
    |> element("#change-requests-filters")
    |> render_change(%{"only_submitted_by" => "someone@santiment.net"})

    assert has_element?(
             view,
             ~s|#change-requests-filters option[selected][value="someone@santiment.net"]|
           )
  end

  test "Approve & Verify is rejected while the toggle is off", %{
    conn: conn,
    suggestion: suggestion
  } do
    {:ok, view, _html} = live(conn, "/admin/metric_registry/change_suggestions")

    Process.flag(:trap_exit, true)

    catch_exit(
      view
      |> element("#change-request-actions-#{suggestion.id}")
      |> render_submit(%{"action" => "approve_and_verify"})
    )

    assert {:ok, %{status: "pending_approval"}} = ChangeSuggestion.by_id(suggestion.id)
  end

  test "Approve & Verify is not offered for new metrics", %{conn: conn} do
    {:ok, new_metric_suggestion} =
      ChangeSuggestion.create_change_suggestion(
        %Registry{id: nil},
        %{
          "metric" => "zz_new_metric_from_cr",
          "internal_metric" => "zz_new_metric_from_cr",
          "human_readable_name" => "New metric",
          "min_interval" => "1d",
          "default_aggregation" => "avg",
          "access" => "free",
          "data_type" => "timeseries",
          "tables" => [%{"name" => "daily_metrics_v2"}]
        },
        "New metric",
        "someone@santiment.net"
      )

    {:ok, view, _html} = live(conn, "/admin/metric_registry/change_suggestions")
    view |> element("#approve-and-verify-toggle") |> render_click()

    form = "#change-request-actions-#{new_metric_suggestion.id}"
    assert has_element?(view, "#change-request-#{new_metric_suggestion.id}-approve")
    refute has_element?(view, "#change-request-#{new_metric_suggestion.id}-approve-and-verify")

    # Rejected server side as well
    view |> element(form) |> render_submit(%{"action" => "approve_and_verify"})

    assert {:ok, %{status: "pending_approval"}} = ChangeSuggestion.by_id(new_metric_suggestion.id)
    assert {:error, _} = Registry.by_name("zz_new_metric_from_cr", "timeseries")
  end

  test "plain Approve leaves the metric unverified", %{conn: conn, suggestion: suggestion} do
    {:ok, view, _html} = live(conn, "/admin/metric_registry/change_suggestions")

    view
    |> element("#change-request-actions-#{suggestion.id}")
    |> render_submit(%{"action" => "approve"})

    assert {:ok, metric} = Registry.by_name("price_usd_5m", "timeseries")
    assert metric.sanbase_min_plan == "max"
    assert metric.is_verified == false
  end

  test "a submitter without the approver role can edit only their own requests", %{
    suggestion: others_suggestion
  } do
    {conn, user} =
      Sanbase.MetricRegistryHelpers.metric_registry_conn(:role_metric_registry_change_suggester)

    {:ok, metric} = Registry.by_name("volume_usd_5m", "timeseries")

    {:ok, own_suggestion} =
      ChangeSuggestion.create_change_suggestion(
        metric,
        %{"sanbase_min_plan" => "pro"},
        "My change",
        user.email
      )

    {:ok, view, _html} = live(conn, "/admin/metric_registry/change_suggestions")

    own = "#change-request-#{own_suggestion.id}"
    assert has_element?(view, "#{own}-edit")
    refute has_element?(view, "#{own}-approve")
    refute has_element?(view, "#{own}-decline")

    others = "#change-request-#{others_suggestion.id}"
    refute has_element?(view, "#{others}-edit")
    refute has_element?(view, "#{others}-approve")
  end

  test "the dead render shows a loading text instead of 0 counts", %{conn: conn} do
    document =
      conn
      |> get("/admin/metric_registry/change_suggestions")
      |> html_response(200)
      |> LazyHTML.from_document()

    assert document |> LazyHTML.query("#metric_registry_changes_suggestions") |> Enum.empty?()
    assert document |> LazyHTML.query("[role=tablist]") |> Enum.empty?()
    assert LazyHTML.text(document) =~ "Loading change requests..."
  end
end

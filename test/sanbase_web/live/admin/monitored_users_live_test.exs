defmodule SanbaseWeb.Admin.MonitoredUsersLiveTest do
  use SanbaseWeb.ConnCase, async: false

  @moduletag capture_log: true

  import Phoenix.LiveViewTest
  import Sanbase.Factory

  alias Sanbase.Accounts.Ban
  alias Sanbase.Accounts.User
  alias Sanbase.Accounts.UserRole
  alias Sanbase.Repo

  setup do
    suspect = insert(:user, email: "suspect#{System.unique_integer([:positive])}@example.com")
    %{suspect: suspect}
  end

  defp admin_conn(role_name) do
    admin = insert(:user, email: "admin#{System.unique_integer([:positive])}@santiment.net")
    {:ok, _} = UserRole.create(admin.id, role(role_name).id)
    {:ok, tokens} = SanbaseWeb.Guardian.get_jwt_tokens(admin)
    {Plug.Test.init_test_session(build_conn(), tokens), admin}
  end

  defp select_user(view, user) do
    view |> element("#monitored-user-search") |> render_keyup(%{"value" => user.email})
    view |> element("a[phx-value-id='#{user.id}']") |> render_click()
  end

  test "an editor adds a user with evidence and bans them", %{suspect: suspect} do
    {conn, _admin} = admin_conn(:admin_panel_editor)
    {:ok, view, _html} = live(conn, "/admin/monitored_users")

    select_user(view, suspect)

    view
    |> form("#add-monitored-user-form",
      add: %{"reason" => "SQL injection attempts", "evidence" => "sentry link"}
    )
    |> render_submit()

    [monitored_user] = Ban.list_monitored_users()
    row = "#monitored-user-#{monitored_user.id}"
    assert has_element?(view, row, "SQL injection attempts")

    view |> element("#ban-#{monitored_user.id}") |> render_click()

    assert Repo.get!(User, suspect.id).is_banned
    assert has_element?(view, "#unban-#{monitored_user.id}")
    refute has_element?(view, "#ban-#{monitored_user.id}")

    view |> element("#unban-#{monitored_user.id}") |> render_click()
    refute Repo.get!(User, suspect.id).is_banned
  end

  test "typing a new search drops the earlier pick", %{suspect: suspect} do
    {conn, _admin} = admin_conn(:admin_panel_editor)
    {:ok, view, _html} = live(conn, "/admin/monitored_users")

    select_user(view, suspect)
    assert has_element?(view, "#add-monitored-user-form")

    view |> element("#monitored-user-search") |> render_keyup(%{"value" => "someone else"})
    refute has_element?(view, "#add-monitored-user-form")
  end

  test "a user id is searched with the spaces around it trimmed", %{suspect: suspect} do
    {conn, _admin} = admin_conn(:admin_panel_editor)
    {:ok, view, _html} = live(conn, "/admin/monitored_users")

    view
    |> element("#monitored-user-search")
    |> render_keyup(%{"value" => " #{suspect.id} "})

    assert has_element?(view, "a[phx-value-id='#{suspect.id}']")
  end

  test "an id search lists that user first even when many newer emails contain the id",
       %{suspect: suspect} do
    for _ <- 1..8,
        do:
          insert(:user, email: "x#{suspect.id}y#{System.unique_integer([:positive])}@example.com")

    {conn, _admin} = admin_conn(:admin_panel_editor)
    {:ok, view, _html} = live(conn, "/admin/monitored_users")

    view |> element("#monitored-user-search") |> render_keyup(%{"value" => "#{suspect.id}"})

    assert has_element?(view, "li:first-child a[phx-value-id='#{suspect.id}']")
  end

  test "a viewer can read the list but cannot ban", %{suspect: suspect} do
    {:ok, monitored_user} = Ban.add(suspect, %{"reason" => "Probing"}, insert(:user))

    {conn, _admin} = admin_conn(:admin_panel_viewer)
    {:ok, view, _html} = live(conn, "/admin/monitored_users")

    assert has_element?(view, "#monitored-user-#{monitored_user.id}", "Probing")

    view |> element("#ban-#{monitored_user.id}") |> render_click()

    assert has_element?(view, "#flash-error", "Admin Panel Editor role")
    refute Repo.get!(User, suspect.id).is_banned
  end
end

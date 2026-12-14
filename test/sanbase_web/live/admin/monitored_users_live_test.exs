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

  test "an editor adds a user with evidence and bans them", %{suspect: suspect} do
    {conn, _admin} = admin_conn(:admin_panel_editor)
    {:ok, view, _html} = live(conn, "/admin/monitored_users")

    view |> element("#monitored-user-search") |> render_keyup(%{"value" => suspect.email})
    view |> element("a[phx-value-id='#{suspect.id}']") |> render_click()

    view
    |> form("#add-monitored-user-form",
      add: %{"reason" => "SQL injection attempts", "evidence" => "sentry link"}
    )
    |> render_submit()

    [monitored_user] = Ban.list_monitored_users()
    assert render(view) =~ "SQL injection attempts"

    view |> element("#ban-#{monitored_user.id}") |> render_click()

    assert Repo.get!(User, suspect.id).is_banned
    assert render(view) =~ "Banned"

    view |> element("#unban-#{monitored_user.id}") |> render_click()
    refute Repo.get!(User, suspect.id).is_banned
  end

  test "a viewer can read the list but cannot ban", %{suspect: suspect} do
    {:ok, monitored_user} = Ban.add(suspect, %{"reason" => "Probing"}, insert(:user))

    {conn, _admin} = admin_conn(:admin_panel_viewer)
    {:ok, view, html} = live(conn, "/admin/monitored_users")

    assert html =~ "Probing"

    html = view |> element("#ban-#{monitored_user.id}") |> render_click()

    assert html =~ "Admin Panel Editor role"
    refute Repo.get!(User, suspect.id).is_banned
  end
end

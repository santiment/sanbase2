defmodule SanbaseWeb.Admin.HyperliquidApiAccessLiveTest do
  use SanbaseWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Sanbase.Factory

  alias Sanbase.ClickhouseFake
  alias Sanbase.Hyperliquid.ApiAccess

  @path "/admin/hyperliquid_api_access"

  setup do
    %{
      editor: admin_with_role(:admin_panel_editor),
      user: insert(:user, email: "trader@example.com")
    }
  end

  test "an editor grants access by email and by id, and revokes it", context do
    %{editor: editor, user: user} = context
    other = insert(:user)

    with_usage([], fn ->
      {:ok, view, _html} = live(login(editor), @path)
      assert has_element?(view, "#no-allowed-users")

      grant(view, "TRADER@example.com", "asked on Discord")
      assert render(view) =~ "Access granted to trader@example.com"
      assert has_element?(view, "#allowed-user-#{user.id}", "asked on Discord")
      assert has_element?(view, "#allowed-user-#{user.id}", editor.email)

      grant(view, "#{other.id}")
      assert has_element?(view, "#allowed-user-#{other.id}")
      assert view |> element("#summary-allowed") |> render() =~ "2"
      assert ApiAccess.allowed?(other.id)

      view |> element("#revoke-#{user.id}") |> render_click()
      refute has_element?(view, "#allowed-user-#{user.id}")
      refute ApiAccess.allowed?(user.id)
    end)
  end

  test "granting twice or an unknown user shows an error", context do
    %{editor: editor, user: user} = context
    {:ok, _} = ApiAccess.grant(user.id, editor)

    with_usage([], fn ->
      {:ok, view, _html} = live(login(editor), @path)

      grant(view, "#{user.id}")
      assert render(view) =~ "already has access"

      grant(view, "nobody@example.com")
      assert render(view) =~ "No user with id or email"
    end)
  end

  test "the search suggests users and fills in the id", %{editor: editor, user: user} do
    with_usage([], fn ->
      {:ok, view, _html} = live(login(editor), @path)

      view |> form("#grant-form", %{"user" => "trader@"}) |> render_change()
      view |> element("#user-match-#{user.id}") |> render_click()

      assert view |> element("#grant-user") |> render() =~ ~s|value="#{user.id}"|
    end)
  end

  test "a viewer sees the page but cannot change the access", %{user: user} do
    viewer = admin_with_role(:admin_panel_viewer)
    {:ok, _} = ApiAccess.grant(user.id, viewer)

    with_usage([], fn ->
      {:ok, view, _html} = live(login(viewer), @path)

      grant(view, "#{insert(:user).id}")
      assert render(view) =~ "Admin Panel Editor role"

      view |> element("#revoke-#{user.id}") |> render_click()
      assert ApiAccess.allowed?(user.id)
    end)
  end

  test "shows the usage of the allowed users and of the others", context do
    %{editor: editor, user: user} = context
    former = insert(:user, email: "former@example.com")
    {:ok, _} = ApiAccess.grant(user.id, editor)

    rows = [
      [user.id, "getHyperliquidLiquidations", 3, 7, 42, 1_797_000_000],
      [former.id, "getHyperliquidLiquidationHeatmap", 0, 2, 5, 1_796_900_000]
    ]

    with_usage(rows, fn ->
      {:ok, view, _html} = live(login(editor), @path)
      _ = render_async(view)

      assert has_element?(view, "#allowed-user-#{user.id}", "42")
      assert has_element?(view, "#without-access-#{former.id}", "former@example.com")

      # Granting from the list moves the user to the allowed ones
      view |> element("#grant-#{former.id}") |> render_click()
      _ = render_async(view)

      assert has_element?(view, "#allowed-user-#{former.id}")
      refute has_element?(view, "#without-access-#{former.id}")
    end)
  end

  test "the page works when the usage cannot be loaded", %{editor: editor, user: user} do
    {:ok, _} = ApiAccess.grant(user.id, editor)

    ClickhouseFake.with_stub(fn _sql, _args, _opts -> {:error, "boom"} end, fn ->
      {:ok, view, _html} = live(login(editor), @path)
      _ = render_async(view)

      assert has_element?(view, "#usage-failed")
      assert has_element?(view, "#allowed-user-#{user.id}")
    end)
  end

  defp grant(view, user, note \\ "") do
    view |> form("#grant-form", %{"user" => user, "note" => note}) |> render_submit()
  end

  defp with_usage(rows, fun) do
    ClickhouseFake.with_stub(fn _sql, _args, _opts -> {:ok, %{rows: rows}} end, fun)
  end

  defp admin_with_role(role_name) do
    admin = insert(:user)
    {:ok, _} = Sanbase.Accounts.UserRole.create(admin.id, role(role_name).id)
    admin
  end

  defp login(admin) do
    {:ok, jwt_tokens} = SanbaseWeb.Guardian.get_jwt_tokens(admin)
    Plug.Test.init_test_session(build_conn(), jwt_tokens)
  end
end

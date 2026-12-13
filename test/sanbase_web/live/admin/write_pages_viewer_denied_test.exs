defmodule SanbaseWeb.Admin.WritePagesViewerDeniedTest do
  @moduledoc """
  The Admin Panel Viewer role is read-only.

  Pages that are nothing but a write form (mass notifications, new promo trials)
  redirect a Viewer away on mount. Pages that mix reading and writing stay open to
  a Viewer, but every write event is refused. Either way the error tells the
  Viewer the exact call that grants them the Editor role - or, for promo trials,
  the narrower Trial Granter role, which is enough there.
  """
  use SanbaseWeb.ConnCase, async: false

  @moduletag capture_log: true

  import Phoenix.LiveViewTest
  import Sanbase.Factory

  alias Sanbase.Accounts.Role
  alias Sanbase.Accounts.UserRole

  @form_paths [
    "/admin/notifications/broadcast",
    "/admin/notifications/manual/email",
    "/admin/notifications/manual/discord",
    "/admin/notifications/digest/metric_created"
  ]

  # {path, the events on it that write}. The guard halts before the handler runs,
  # so the events are pushed with empty params.
  @write_events [
    {"/admin/subscription_grants", ~w(apply_grant re_expand revoke)},
    {"/admin/bundle_subscriptions",
     ~w(create toggle_item set_item_quantity resync cancel_subscription reactivate_subscription delete_subscription)},
    {"/admin/bundle_offering",
     ~w(activate_bundle deactivate_bundle activate_business deactivate_business)},
    {"/admin/bundle_packages", ~w(publish)},
    {"/admin/scheduled_deprecations/new", ~w(save)},
    {"/admin/suggest_ecosystems_admin_live", ~w(update_status)},
    {"/admin/suggest_github_organizations_admin_live", ~w(update_status)},
    {"/admin/monitored_twitter_handle_live", ~w(update_status)},
    {"/admin/upload_image_live", ~w(save)}
  ]

  defp sign_in(role_factory) do
    user = insert(:user, email: "admin#{System.unique_integer([:positive])}@santiment.net")
    role = role(role_factory)
    {:ok, _} = UserRole.create(user.id, role.id)
    {:ok, jwt_tokens} = SanbaseWeb.Guardian.get_jwt_tokens(user)

    {user, Plug.Test.init_test_session(build_conn(), jwt_tokens)}
  end

  defp grant_editor_call(user),
    do: "Sanbase.Accounts.UserRole.create(#{user.id}, #{Role.admin_panel_editor_role_id()})"

  for path <- @form_paths do
    test "a viewer is redirected away from #{path} and told how to get the Editor role" do
      {user, conn} = sign_in(:role_admin_panel_viewer)

      assert {:error, {:redirect, %{to: "/admin", flash: flash}}} = live(conn, unquote(path))
      assert flash["error"] =~ "Admin Panel Editor role"
      assert flash["error"] =~ grant_editor_call(user)
    end

    test "an editor can mount #{path}" do
      {_user, conn} = sign_in(:role_admin_panel_editor)

      assert {:ok, _view, _html} = live(conn, unquote(path))
    end
  end

  @promo_trial_write_events ~w(edit_days save_days confirm_cancel_all confirm_cancel_subscription do_confirmed)

  defp grant_trial_granter_call(user),
    do: "Sanbase.Accounts.UserRole.create(#{user.id}, #{Role.trial_granter_role_id()})"

  describe "promo trials, which the Trial Granter role may also grant" do
    test "a viewer is redirected away from the new trial form and told how to get Trial Granter" do
      {user, conn} = sign_in(:role_admin_panel_viewer)

      assert {:error, {:redirect, %{to: "/admin", flash: flash}}} =
               live(conn, "/admin/promo_trials/new")

      assert flash["error"] =~ "You need the Trial Granter, Admin Panel Editor or"
      assert flash["error"] =~ grant_trial_granter_call(user)
    end

    test "a viewer can open the promo trials but its write events are refused" do
      {user, conn} = sign_in(:role_admin_panel_viewer)

      {:ok, view, _html} = live(conn, "/admin/promo_trials")

      for event <- @promo_trial_write_events do
        html = render_hook(view, event, %{})

        assert html =~ "You need the Trial Granter, Admin Panel Editor or", event
        assert html =~ grant_trial_granter_call(user), event
      end
    end

    test "editors, owners and viewers with the Trial Granter role can mount the new trial form" do
      for role <- [:role_admin_panel_editor, :role_admin_panel_owner] do
        {_user, conn} = sign_in(role)
        assert {:ok, _view, _html} = live(conn, "/admin/promo_trials/new")
      end

      {user, conn} = sign_in(:role_admin_panel_viewer)
      {:ok, _} = UserRole.create(user.id, role(:trial_granter).id)
      assert {:ok, _view, _html} = live(conn, "/admin/promo_trials/new")
    end

    test "the Trial Granter role alone does not open the admin panel" do
      {_user, conn} = sign_in(:trial_granter)

      assert get(conn, "/admin/promo_trials/new").status == 401
    end
  end

  for {path, events} <- @write_events do
    test "a viewer can open #{path} but its write events are refused" do
      {user, conn} = sign_in(:role_admin_panel_viewer)

      {:ok, view, _html} = live(conn, unquote(path))

      for event <- unquote(events) do
        html = render_hook(view, event, %{})

        assert html =~ "You need the Admin Panel Editor role to do this.", event
        assert html =~ grant_editor_call(user), event
      end
    end
  end
end

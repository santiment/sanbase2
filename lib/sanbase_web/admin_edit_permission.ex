defmodule SanbaseWeb.AdminEditPermission do
  @moduledoc ~s"""
  Edit gating for the admin panel.

  Admin Panel Viewer is read-only; Admin Panel Editor and Owner may write
  (`Sanbase.Admin.Permissions.can?(:edit, ...)`). Admin LiveViews that mix
  reading and writing keep the page open to a Viewer and name their write
  events, so a Viewer cannot reach a write even by pushing the event directly:

      on_mount {SanbaseWeb.AdminEditPermission, {:write_events, ~w(save delete)}}

  A module's `on_mount` runs after the router's `live_session` hooks, so the
  roles are already assigned when the guard is attached.

  Every denial says how to get the role: the message carries the exact
  `UserRole.create/2` call for the user's id, ready to copy and hand to a
  Backend Team member.
  """

  alias Sanbase.Accounts.Role
  alias Sanbase.Admin.Permissions

  @doc """
  Attaches a `handle_event` hook that halts the listed events, with an error
  flash, when the user cannot edit. Other events pass through untouched.
  """
  def on_mount({:write_events, events}, _params, _session, socket) when is_list(events) do
    socket =
      Phoenix.LiveView.attach_hook(socket, :require_edit, :handle_event, fn
        event, _params, socket ->
          if event in events and not can_edit?(socket),
            do: {:halt, put_denied_flash(socket)},
            else: {:cont, socket}
      end)

    {:cont, socket}
  end

  # Same, for the events that grant, extend or cancel promo trials: those also pass
  # for the Trial Granter role (see `Sanbase.Admin.Permissions.can_grant_trials?/1`).
  def on_mount({:trial_write_events, events}, _params, _session, socket)
      when is_list(events) do
    socket =
      Phoenix.LiveView.attach_hook(socket, :require_grant_trials, :handle_event, fn
        event, _params, socket ->
          if event in events and not can_grant_trials?(socket),
            do: {:halt, put_trial_denied_flash(socket)},
            else: {:cont, socket}
      end)

    {:cont, socket}
  end

  @doc "Whether the roles in the socket or assigns allow granting promo trials."
  def can_grant_trials?(%Phoenix.LiveView.Socket{assigns: assigns}),
    do: can_grant_trials?(assigns)

  def can_grant_trials?(assigns) when is_map(assigns),
    do: Permissions.can_grant_trials?(roles: Map.get(assigns, :current_user_role_names) || [])

  @doc "Puts the error flash that says which roles may grant trials and how to get one."
  def put_trial_denied_flash(%Phoenix.LiveView.Socket{} = socket) do
    Phoenix.LiveView.put_flash(
      socket,
      :error,
      trial_denied_message(socket.assigns[:current_user])
    )
  end

  @doc "The error shown when granting, extending or cancelling a promo trial is refused."
  def trial_denied_message(user) do
    "You need the Trial Granter, Admin Panel Editor or Admin Panel Owner role to do this. " <>
      "To get Trial Granter, ask a Backend Team member (ivan.i or tsvetozar.p) to run: " <>
      "Sanbase.Accounts.UserRole.create(#{user_id(user)}, #{Role.trial_granter_role_id()})"
  end

  @doc "Whether the roles in the socket or assigns allow writing."
  def can_edit?(%Phoenix.LiveView.Socket{assigns: assigns}), do: can_edit?(assigns)
  def can_edit?(%Plug.Conn{assigns: assigns}), do: can_edit?(assigns)

  def can_edit?(assigns) when is_map(assigns),
    do: Permissions.can?(:edit, roles: Map.get(assigns, :current_user_role_names) || [])

  @doc "Puts the error flash that says the Editor role is needed and how to get it."
  def put_denied_flash(%Phoenix.LiveView.Socket{} = socket) do
    Phoenix.LiveView.put_flash(socket, :error, denied_message(socket.assigns[:current_user]))
  end

  @doc "The error shown when a write needs the Editor role."
  def denied_message(user) do
    "You need the Admin Panel Editor role to do this. " <> how_to_get_role(user)
  end

  @doc "How to get the Editor role, with the call to run for this user."
  def how_to_get_role(user) do
    "To get it, ask a Backend Team member (ivan.i or tsvetozar.p) to run: " <>
      "Sanbase.Accounts.UserRole.create(#{user_id(user)}, #{Role.admin_panel_editor_role_id()})"
  end

  defp user_id(%{id: id}) when not is_nil(id), do: id
  defp user_id(_), do: "<your user id>"
end

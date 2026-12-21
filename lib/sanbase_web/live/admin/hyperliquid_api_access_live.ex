defmodule SanbaseWeb.Admin.HyperliquidApiAccessLive do
  @moduledoc ~s"""
  Manage who may use the Hyperliquid liquidation API, and see how much they use it.

  Access is granted per user: find the user by id or email and grant it. The usage comes
  from the API calls log, see `Sanbase.Hyperliquid.ApiAccess.Usage`.
  """
  use SanbaseWeb, :live_view

  # A Viewer may read this page; these events write, so they need the Editor role.
  on_mount {SanbaseWeb.AdminEditPermission, {:write_events, ~w(grant revoke)}}

  import Ecto.Query

  alias Sanbase.Accounts.User
  alias Sanbase.Hyperliquid.ApiAccess
  alias Sanbase.Hyperliquid.ApiAccess.Usage
  alias Sanbase.Repo

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(:page_title, "Hyperliquid API access")
      |> assign(:user_query, "")
      |> assign(:user_matches, [])
      |> assign(:note, "")
      |> assign(:usage, %{})
      |> assign(:usage_state, :loading)
      |> load_allowed_users()
      |> load_usage()

    {:ok, socket}
  end

  # ── Finding the user ────────────────────────────────────────────────────

  @impl true
  def handle_event("search_user", %{"user" => query} = params, socket) do
    {:noreply,
     socket
     |> assign(:user_query, query)
     |> assign(:note, Map.get(params, "note", socket.assigns.note))
     |> assign(:user_matches, search_users(query))}
  end

  def handle_event("select_user", %{"id" => id}, socket) do
    {:noreply, socket |> assign(:user_query, id) |> assign(:user_matches, [])}
  end

  # ── Writing ─────────────────────────────────────────────────────────────

  def handle_event("grant", %{"user" => id_or_email} = params, socket) do
    note = params |> Map.get("note", "") |> String.trim()

    with {:ok, user} <- ApiAccess.find_user(id_or_email),
         {:ok, _allowed_user} <- ApiAccess.grant(user.id, socket.assigns.current_user, note) do
      {:noreply,
       socket
       |> put_flash(:info, "Access granted to #{describe_user(user)}.")
       |> assign(:user_query, "")
       |> assign(:user_matches, [])
       |> assign(:note, "")
       |> load_allowed_users()}
    else
      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, put_flash(socket, :error, "Not granted: " <> changeset_message(changeset))}

      {:error, message} ->
        {:noreply, put_flash(socket, :error, message)}
    end
  end

  def handle_event("revoke", %{"user-id" => user_id}, socket) do
    case Integer.parse(user_id) do
      {user_id, ""} ->
        :ok = ApiAccess.revoke(user_id)

        {:noreply,
         socket
         |> put_flash(:info, "Access of user ##{user_id} revoked.")
         |> load_allowed_users()}

      _ ->
        {:noreply, put_flash(socket, :error, "Invalid user id.")}
    end
  end

  def handle_event("refresh_usage", _params, socket) do
    {:noreply, socket |> load_allowed_users() |> load_usage()}
  end

  # ── Usage ───────────────────────────────────────────────────────────────

  @impl true
  def handle_async(:usage, {:ok, {:ok, usage}}, socket) do
    {:noreply,
     socket
     |> assign(:usage, usage)
     |> assign(:usage_state, :loaded)
     |> assign(:users_without_access, users_without_access(usage, socket.assigns.allowed_users))}
  end

  def handle_async(:usage, _error_or_exit, socket) do
    {:noreply, assign(socket, :usage_state, :failed)}
  end

  # ── Data ────────────────────────────────────────────────────────────────

  defp load_allowed_users(socket) do
    allowed_users = ApiAccess.list()
    apikeys_count = allowed_users |> Enum.map(& &1.user_id) |> ApiAccess.apikeys_count()

    socket
    |> assign(:allowed_users, allowed_users)
    |> assign(:apikeys_count, apikeys_count)
    |> assign(
      :users_without_access,
      users_without_access(socket.assigns[:usage] || %{}, allowed_users)
    )
  end

  defp load_usage(socket) do
    socket
    |> assign(:usage_state, :loading)
    |> start_async(:usage, fn -> Usage.per_user() end)
  end

  # Users who called the API in the lookback window but are not in the allow list now:
  # their access was revoked, or they used it before access was granted per user.
  defp users_without_access(usage, allowed_users) do
    allowed_ids = MapSet.new(allowed_users, & &1.user_id)
    user_ids = usage |> Map.keys() |> Enum.reject(&MapSet.member?(allowed_ids, &1))
    users = ApiAccess.users_by_ids(user_ids)

    user_ids
    |> Enum.map(&%{user_id: &1, user: Map.get(users, &1), usage: Map.fetch!(usage, &1)})
    |> Enum.sort_by(& &1.usage.last_call_at, {:desc, DateTime})
  end

  defp search_users(query) when byte_size(query) < 2, do: []

  defp search_users(query) do
    query = String.trim(query)
    pattern = "%" <> query <> "%"

    base =
      from(u in User,
        where: ilike(u.email, ^pattern) or ilike(u.username, ^pattern),
        order_by: [desc: u.id],
        limit: 8,
        select: %{id: u.id, email: u.email, username: u.username}
      )

    case Integer.parse(query) do
      {id, ""} -> from(u in base, or_where: u.id == ^id)
      _ -> base
    end
    |> Repo.all()
  end

  defp changeset_message(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {message, _opts} -> message end)
    |> Enum.map_join("; ", fn {field, messages} -> "#{field} #{Enum.join(messages, ", ")}" end)
  end

  defp describe_user(%{id: id} = user) do
    case user do
      %{email: email} when is_binary(email) -> "#{email} (##{id})"
      %{username: username} when is_binary(username) -> "#{username} (##{id})"
      _ -> "user ##{id}"
    end
  end

  defp format_datetime(nil), do: "—"
  defp format_datetime(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M UTC")

  defp format_datetime(%NaiveDateTime{} = dt),
    do: Calendar.strftime(dt, "%Y-%m-%d %H:%M UTC")

  defp summary(assigns) do
    allowed_usage = Enum.map(assigns.allowed_users, &Map.get(assigns.usage, &1.user_id))

    %{
      allowed: length(assigns.allowed_users),
      active_7d: Enum.count(allowed_usage, &(&1 && &1.calls_7d > 0)),
      calls_7d: assigns.usage |> Map.values() |> Enum.map(& &1.calls_7d) |> Enum.sum(),
      without_access: length(assigns.users_without_access)
    }
  end

  # ── Render ──────────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign(:summary, summary(assigns))
      |> assign(:queries, ApiAccess.queries())
      |> assign(:lookback_days, Usage.lookback_days())

    ~H"""
    <div class="bg-base-200/40 min-h-full">
      <div class="max-w-6xl mx-auto px-6 py-8 space-y-6">
        <div>
          <h1 class="text-3xl font-bold">Hyperliquid API access</h1>
          <p class="text-sm text-base-content/60 mt-1">
            Only the users listed here can use the Hyperliquid liquidation API, with an API key or
            logged in to Sanbase. A grant or a revoke applies to their next request.
          </p>
        </div>

        <div role="alert" class="alert alert-info">
          <span class="text-sm">
            Controls these queries:
            <span :for={query <- @queries} class="badge badge-sm badge-ghost font-mono mr-1">
              {query}
            </span>
          </span>
        </div>

        <%!-- ── Summary ─────────────────────────────────────────────────── --%>
        <div
          id="summary"
          class="stats stats-vertical sm:stats-horizontal w-full bg-base-100 border border-base-300"
        >
          <div class="stat">
            <div class="stat-title">Users with access</div>
            <div id="summary-allowed" class="stat-value text-2xl">{@summary.allowed}</div>
          </div>
          <div class="stat">
            <div class="stat-title">Of them active, last 7 days</div>
            <div class="stat-value text-2xl">{usage_value(@usage_state, @summary.active_7d)}</div>
          </div>
          <div class="stat">
            <div class="stat-title">Calls, last 7 days</div>
            <div class="stat-value text-2xl">{usage_value(@usage_state, @summary.calls_7d)}</div>
          </div>
          <div class="stat">
            <div class="stat-title">Used it, no access now</div>
            <div class="stat-value text-2xl">
              {usage_value(@usage_state, @summary.without_access)}
            </div>
          </div>
        </div>

        <%!-- ── Grant ───────────────────────────────────────────────────── --%>
        <div class="card bg-base-100 border border-base-300 p-4 space-y-3">
          <h2 class="font-semibold">Grant access</h2>

          <form id="grant-form" phx-submit="grant" phx-change="search_user" class="space-y-3">
            <div class="flex flex-wrap items-end gap-2">
              <div class="relative">
                <label class="text-xs text-base-content/60 block mb-1" for="grant-user">
                  User id or email
                </label>
                <input
                  id="grant-user"
                  type="text"
                  name="user"
                  value={@user_query}
                  phx-debounce="250"
                  autocomplete="off"
                  placeholder="e.g. 12345 or name@example.com"
                  class="input input-sm w-80"
                />
                <ul
                  :if={@user_matches != []}
                  id="user-matches"
                  class="menu bg-base-100 border border-base-300 rounded-box absolute z-10 w-80 shadow-lg mt-1"
                >
                  <li :for={match <- @user_matches}>
                    <a
                      id={"user-match-#{match.id}"}
                      phx-click="select_user"
                      phx-value-id={match.id}
                    >
                      {match.email || match.username || "user ##{match.id}"}
                      <span class="text-xs text-base-content/50">#{match.id}</span>
                    </a>
                  </li>
                </ul>
              </div>

              <div class="grow">
                <label class="text-xs text-base-content/60 block mb-1" for="grant-note">
                  Note (optional: who asked, why)
                </label>
                <input
                  id="grant-note"
                  type="text"
                  name="note"
                  value={@note}
                  phx-debounce="250"
                  class="input input-sm w-full"
                />
              </div>

              <button id="grant-button" type="submit" class="btn btn-sm btn-primary">
                Grant access
              </button>
            </div>
          </form>
        </div>

        <%!-- ── Users with access ───────────────────────────────────────── --%>
        <div class="card bg-base-100 border border-base-300 p-4 space-y-3">
          <div class="flex items-center justify-between gap-2">
            <h2 class="font-semibold">Users with access</h2>
            <button id="refresh-usage" phx-click="refresh_usage" class="btn btn-xs btn-soft">
              Refresh usage
            </button>
          </div>

          <p :if={@usage_state == :failed} id="usage-failed" class="text-sm text-error">
            The usage could not be loaded from ClickHouse. The access list below is still correct.
          </p>

          <p :if={@allowed_users == []} id="no-allowed-users" class="text-sm text-base-content/60">
            Nobody has access yet.
          </p>

          <div :if={@allowed_users != []} class="overflow-x-auto">
            <table id="allowed-users" class="table table-sm">
              <thead>
                <tr>
                  <th>User</th>
                  <th>API keys</th>
                  <th>Granted</th>
                  <th class="text-right">Calls 24h</th>
                  <th class="text-right">7d</th>
                  <th class="text-right">{@lookback_days}d</th>
                  <th>Last call</th>
                  <th></th>
                </tr>
              </thead>
              <tbody>
                <tr :for={allowed <- @allowed_users} id={"allowed-user-#{allowed.user_id}"}>
                  <td>
                    <div class="font-medium">
                      {allowed.user.email || allowed.user.username || "—"}
                    </div>
                    <div class="text-xs text-base-content/50">#{allowed.user_id}</div>
                  </td>
                  <td>
                    <% keys = Map.get(@apikeys_count, allowed.user_id, 0) %>
                    <span :if={keys > 0}>{keys}</span>
                    <span
                      :if={keys == 0}
                      class="badge badge-sm badge-warning"
                      title="The user has to create an API key to call the API from code"
                    >
                      none
                    </span>
                  </td>
                  <td class="text-xs">
                    <div>{format_datetime(allowed.inserted_at)}</div>
                    <div class="text-base-content/50">
                      by {(allowed.granted_by &&
                             (allowed.granted_by.email || "##{allowed.granted_by.id}")) ||
                        "deleted user"}
                    </div>
                    <div :if={allowed.note not in [nil, ""]} class="text-base-content/70 italic">
                      {allowed.note}
                    </div>
                  </td>
                  <.usage_cells usage={Map.get(@usage, allowed.user_id)} state={@usage_state} />
                  <td class="text-right">
                    <button
                      id={"revoke-#{allowed.user_id}"}
                      phx-click="revoke"
                      phx-value-user-id={allowed.user_id}
                      data-confirm={"Revoke the access of #{allowed.user.email || "user ##{allowed.user_id}"}?"}
                      class="btn btn-xs btn-error btn-soft"
                    >
                      Revoke
                    </button>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </div>

        <%!-- ── Used it without access ──────────────────────────────────── --%>
        <div
          :if={@users_without_access != []}
          class="card bg-base-100 border border-base-300 p-4 space-y-3"
        >
          <h2 class="font-semibold">Used it in the last {@lookback_days} days, no access now</h2>
          <p class="text-sm text-base-content/60">
            Their access was revoked, or they used the API before access was granted per user.
            Their requests are refused now.
          </p>

          <div class="overflow-x-auto">
            <table id="users-without-access" class="table table-sm">
              <thead>
                <tr>
                  <th>User</th>
                  <th class="text-right">Calls 24h</th>
                  <th class="text-right">7d</th>
                  <th class="text-right">{@lookback_days}d</th>
                  <th>Last call</th>
                  <th></th>
                </tr>
              </thead>
              <tbody>
                <tr :for={row <- @users_without_access} id={"without-access-#{row.user_id}"}>
                  <td>
                    <div class="font-medium">
                      {(row.user && (row.user.email || row.user.username)) || "deleted user"}
                    </div>
                    <div class="text-xs text-base-content/50">#{row.user_id}</div>
                  </td>
                  <.usage_cells usage={row.usage} state={@usage_state} />
                  <td class="text-right">
                    <button
                      :if={row.user}
                      id={"grant-#{row.user_id}"}
                      phx-click="grant"
                      phx-value-user={row.user_id}
                      class="btn btn-xs btn-soft"
                    >
                      Grant
                    </button>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </div>

        <p class="text-xs text-base-content/50">
          Usage counts the successful calls of the last {@lookback_days} days from the API calls log.
          Refused requests are not logged, and neither are the calls of users whose activity
          traces are hidden.
        </p>
      </div>
    </div>
    """
  end

  attr :usage, :map, default: nil
  attr :state, :atom, required: true

  defp usage_cells(assigns) do
    ~H"""
    <%= cond do %>
      <% @state != :loaded -> %>
        <td colspan="4" class="text-xs text-base-content/40">
          {if @state == :loading, do: "loading…", else: "unavailable"}
        </td>
      <% is_nil(@usage) -> %>
        <td class="text-right text-base-content/40">0</td>
        <td class="text-right text-base-content/40">0</td>
        <td class="text-right text-base-content/40">0</td>
        <td class="text-xs text-base-content/40">never</td>
      <% true -> %>
        <td class="text-right font-mono">{@usage.calls_24h}</td>
        <td class="text-right font-mono">{@usage.calls_7d}</td>
        <td
          class="text-right font-mono"
          title={Enum.map_join(@usage.calls_30d_by_query, "\n", fn {q, c} -> "#{q}: #{c}" end)}
        >
          {@usage.calls_30d}
        </td>
        <td class="text-xs">{format_datetime(@usage.last_call_at)}</td>
    <% end %>
    """
  end

  defp usage_value(:loaded, value), do: value
  defp usage_value(:loading, _value), do: "…"
  defp usage_value(:failed, _value), do: "—"
end

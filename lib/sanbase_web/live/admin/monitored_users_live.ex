defmodule SanbaseWeb.Admin.MonitoredUsersLive do
  @moduledoc ~s"""
  Accounts the team keeps an eye on, with the evidence, and the button that bans
  them.

  A ban is total and cancels the user's live Stripe subscriptions immediately -
  see `Sanbase.Accounts.Ban`. Viewers can read the page; adding, editing,
  banning and unbanning need the Editor role.
  """

  use SanbaseWeb, :live_view

  on_mount {SanbaseWeb.AdminEditPermission, {:write_events, ~w(add save_notes ban unban remove)}}

  import Ecto.Query

  alias Sanbase.Accounts.Ban
  alias Sanbase.Accounts.User
  alias Sanbase.Repo

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Monitored users")
     |> assign(:user_query, "")
     |> assign(:user_matches, [])
     |> assign(:selected_user, nil)
     |> assign(:add_form, to_form(%{"reason" => "", "evidence" => ""}, as: :add))
     |> assign(:editing_id, nil)
     |> assign(:edit_form, nil)
     |> load()}
  end

  # ── Adding a user ───────────────────────────────────────────────────────

  @impl true
  def handle_event("search_user", %{"value" => query}, socket) do
    # New search text drops the earlier pick, so the form never adds a user the
    # input no longer shows
    {:noreply,
     socket
     |> assign(:user_query, query)
     |> assign(:selected_user, nil)
     |> assign(:user_matches, search_users(query))}
  end

  def handle_event("select_user", %{"id" => id}, socket) do
    with {user_id, ""} <- Integer.parse(id),
         {:ok, user} <- User.by_id(user_id) do
      {:noreply,
       socket
       |> assign(:selected_user, user)
       |> assign(:user_matches, [])
       |> assign(:user_query, user_label(user))}
    else
      _ -> {:noreply, put_flash(socket, :error, "Could not load that user.")}
    end
  end

  def handle_event("clear_user", _params, socket) do
    {:noreply,
     socket |> assign(:selected_user, nil) |> assign(:user_query, "") |> assign(:user_matches, [])}
  end

  def handle_event("add", %{"add" => params}, socket) do
    case socket.assigns.selected_user do
      %User{} = user ->
        case Ban.add(user, params, socket.assigns.current_user) do
          {:ok, _} ->
            {:noreply,
             socket
             |> put_flash(:info, "#{user_label(user)} is now monitored.")
             |> assign(:selected_user, nil)
             |> assign(:user_query, "")
             |> assign(:add_form, to_form(%{"reason" => "", "evidence" => ""}, as: :add))
             |> load()}

          {:error, %Ecto.Changeset{} = changeset} ->
            {:noreply,
             socket
             |> assign(:add_form, to_form(params, as: :add))
             |> put_flash(:error, changeset_message(changeset))}
        end

      nil ->
        {:noreply, put_flash(socket, :error, "Pick a user first.")}
    end
  end

  # ── Editing the notes ───────────────────────────────────────────────────

  def handle_event("edit", %{"id" => id}, socket) do
    with_monitored_user(socket, id, fn socket, monitored_user ->
      form =
        to_form(%{"reason" => monitored_user.reason, "evidence" => monitored_user.evidence || ""},
          as: :notes
        )

      {:noreply, socket |> assign(:editing_id, monitored_user.id) |> assign(:edit_form, form)}
    end)
  end

  def handle_event("cancel_edit", _params, socket) do
    {:noreply, socket |> assign(:editing_id, nil) |> assign(:edit_form, nil)}
  end

  def handle_event("save_notes", %{"notes" => params}, socket) do
    with_monitored_user(socket, socket.assigns.editing_id, fn socket, monitored_user ->
      case Ban.update_notes(monitored_user, params) do
        {:ok, _} ->
          {:noreply,
           socket
           |> put_flash(:info, "Saved.")
           |> assign(:editing_id, nil)
           |> assign(:edit_form, nil)
           |> load()}

        {:error, changeset} ->
          {:noreply, put_flash(socket, :error, changeset_message(changeset))}
      end
    end)
  end

  # ── Ban, unban, remove ──────────────────────────────────────────────────

  def handle_event("ban", %{"id" => id}, socket) do
    with_monitored_user(socket, id, fn socket, monitored_user ->
      case Ban.ban(monitored_user, socket.assigns.current_user) do
        {:ok, %{failed: []} = result} ->
          {:noreply,
           socket
           |> put_flash(:info, "Banned. " <> cancelled_text(result.cancelled))
           |> load()}

        {:ok, %{failed: failed} = result} ->
          {:noreply,
           socket
           |> put_flash(
             :error,
             "Banned, but #{length(failed)} subscription(s) could not be cancelled - " <>
               "cancel them in Stripe by hand. " <> cancelled_text(result.cancelled)
           )
           |> load()}

        {:error, message} ->
          {:noreply, socket |> put_flash(:error, to_string(message)) |> load()}
      end
    end)
  end

  def handle_event("unban", %{"id" => id}, socket) do
    with_monitored_user(socket, id, fn socket, monitored_user ->
      case Ban.unban(monitored_user) do
        {:ok, _} ->
          {:noreply,
           socket
           |> put_flash(:info, "Unbanned. Cancelled subscriptions were not restored.")
           |> load()}

        {:error, message} ->
          {:noreply, socket |> put_flash(:error, to_string(message)) |> load()}
      end
    end)
  end

  def handle_event("remove", %{"id" => id}, socket) do
    with_monitored_user(socket, id, fn socket, monitored_user ->
      case Ban.remove(monitored_user) do
        {:ok, _} -> {:noreply, socket |> put_flash(:info, "Removed from monitoring.") |> load()}
        {:error, message} -> {:noreply, put_flash(socket, :error, to_string(message))}
      end
    end)
  end

  # ── Data ────────────────────────────────────────────────────────────────

  # Read from the database rather than the rendered list: a second tab may have
  # banned or removed the user meanwhile.
  defp with_monitored_user(socket, id, fun) do
    with {id, ""} <- Integer.parse(to_string(id)),
         {:ok, monitored_user} <- Ban.get_monitored_user(id) do
      fun.(socket, monitored_user)
    else
      _ ->
        {:noreply,
         socket |> put_flash(:error, "That entry no longer exists - reloaded the list.") |> load()}
    end
  end

  defp load(socket) do
    monitored_users = Ban.list_monitored_users()
    user_ids = Enum.map(monitored_users, & &1.user_id)

    subscription_counts =
      from(s in Sanbase.Billing.Subscription,
        where: s.user_id in ^user_ids,
        where: s.status in [:active, :past_due, :trialing, :incomplete, :unpaid],
        group_by: s.user_id,
        select: {s.user_id, count(s.id)}
      )
      |> Repo.all()
      |> Map.new()

    socket
    |> assign(:monitored_users, monitored_users)
    |> assign(:subscription_counts, subscription_counts)
  end

  defp search_users(query) do
    query = String.trim(query)

    case Integer.parse(query) do
      {_id, ""} -> do_search_users(query)
      _ when byte_size(query) < 2 -> []
      _ -> do_search_users(query)
    end
  end

  # A numeric query is matched as an id first: the text matches are sorted newest
  # first and capped, so an old, low id would otherwise fall off the list.
  defp do_search_users(query) do
    pattern = "%" <> query <> "%"

    exact =
      case Integer.parse(query) do
        {id, ""} ->
          from(u in User,
            where: u.id == ^id,
            select: %{id: u.id, email: u.email, username: u.username}
          )
          |> Repo.all()

        _ ->
          []
      end

    exact_ids = Enum.map(exact, & &1.id)

    matches =
      from(u in User,
        where:
          (ilike(u.email, ^pattern) or ilike(u.username, ^pattern)) and u.id not in ^exact_ids,
        order_by: [desc: u.id],
        limit: ^(8 - length(exact)),
        select: %{id: u.id, email: u.email, username: u.username}
      )
      |> Repo.all()

    exact ++ matches
  end

  defp user_label(%{id: id} = user), do: user.email || user.username || "user ##{id}"
  defp user_label(_), do: "-"

  defp cancelled_text([]), do: "No live subscriptions to cancel."
  defp cancelled_text(ids), do: "Cancelled #{length(ids)} subscription(s)."

  defp changeset_message(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, _opts} -> msg end)
    |> Enum.map_join("; ", fn {field, messages} -> "#{field} #{Enum.join(messages, ", ")}" end)
  end

  defp format_dt(nil), do: "-"
  defp format_dt(%NaiveDateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M")
  defp format_dt(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M UTC")

  # ── Render ──────────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    ~H"""
    <div class="bg-base-200/40 min-h-full">
      <div class="max-w-6xl mx-auto px-6 py-8 space-y-6">
        <div>
          <h1 class="text-3xl font-bold">Monitored users</h1>
          <p class="text-sm text-base-content/60 mt-1">
            Accounts we keep an eye on, with the evidence. Banning is total.
          </p>
        </div>

        <div role="alert" class="alert alert-warning">
          <span class="text-sm">
            <strong>Ban</strong>
            blocks every request the user makes (website, API keys, MCP) and every new login,
            and <strong>cancels their live Stripe subscriptions immediately, with no refund</strong>.
            Unban restores access only; cancelled subscriptions stay cancelled.
          </span>
        </div>

        <%!-- ── Add a user ───────────────────────────────────────────── --%>
        <div id="add-monitored-user" class="card bg-base-100 border border-base-300 p-4 space-y-4">
          <h2 class="font-semibold">Monitor a user</h2>

          <div class="relative">
            <div class="flex gap-2">
              <input
                id="monitored-user-search"
                type="text"
                value={@user_query}
                phx-keyup="search_user"
                phx-debounce="250"
                placeholder="email, username or id"
                class="input input-sm w-96"
              />
              <button :if={@selected_user} phx-click="clear_user" class="btn btn-sm btn-soft">
                Clear
              </button>
            </div>

            <ul
              :if={@user_matches != []}
              class="menu bg-base-100 border border-base-300 rounded-box absolute z-10 w-96 shadow-lg"
            >
              <li :for={match <- @user_matches}>
                <a phx-click="select_user" phx-value-id={match.id}>
                  {user_label(match)}
                  <span class="text-xs text-base-content/50">#{match.id}</span>
                </a>
              </li>
            </ul>
          </div>

          <.form
            :if={@selected_user}
            for={@add_form}
            id="add-monitored-user-form"
            phx-submit="add"
            class="space-y-3"
          >
            <.input field={@add_form[:reason]} type="text" label="Reason" required />
            <.input
              field={@add_form[:evidence]}
              type="textarea"
              label="Evidence (Sentry links, request samples, notes)"
              rows="5"
            />
            <button type="submit" class="btn btn-sm btn-primary">Add to monitoring</button>
          </.form>
        </div>

        <%!-- ── The list ─────────────────────────────────────────────── --%>
        <div class="card bg-base-100 border border-base-300 p-4">
          <p :if={@monitored_users == []} class="text-sm text-base-content/60">
            No monitored users.
          </p>

          <div :if={@monitored_users != []} class="overflow-x-auto">
            <table id="monitored-users" class="table table-sm">
              <thead>
                <tr>
                  <th>User</th>
                  <th>Status</th>
                  <th>Reason and evidence</th>
                  <th>Live subs</th>
                  <th>Added</th>
                  <th></th>
                </tr>
              </thead>
              <tbody>
                <tr :for={m <- @monitored_users} id={"monitored-user-#{m.id}"} class="align-top">
                  <td>
                    <.link
                      href={"/admin/generic/#{m.user_id}?resource=users"}
                      class="link link-primary"
                    >
                      {user_label(m.user)}
                    </.link>
                    <div class="text-xs text-base-content/50">#{m.user_id}</div>
                  </td>
                  <td>
                    <span :if={m.status == "banned"} class="badge badge-sm badge-error">
                      Banned
                    </span>
                    <span :if={m.status == "watching"} class="badge badge-sm badge-warning">
                      Watching
                    </span>
                    <div :if={m.banned_at} class="text-xs text-base-content/60 mt-1">
                      {format_dt(m.banned_at)} by {user_label(m.banned_by)}
                    </div>
                  </td>
                  <td class="max-w-md">
                    <%= if @editing_id == m.id do %>
                      <.form
                        for={@edit_form}
                        id={"edit-notes-#{m.id}"}
                        phx-submit="save_notes"
                        class="space-y-2"
                      >
                        <.input field={@edit_form[:reason]} type="text" label="Reason" required />
                        <.input
                          field={@edit_form[:evidence]}
                          type="textarea"
                          label="Evidence"
                          rows="6"
                        />
                        <div class="flex gap-2">
                          <button type="submit" class="btn btn-xs btn-primary">Save</button>
                          <button type="button" phx-click="cancel_edit" class="btn btn-xs btn-soft">
                            Cancel
                          </button>
                        </div>
                      </.form>
                    <% else %>
                      <div class="font-medium">{m.reason}</div>
                      <details :if={m.evidence not in [nil, ""]} class="mt-1">
                        <summary class="text-xs cursor-pointer text-base-content/60">
                          Evidence
                        </summary>
                        <pre class="text-xs whitespace-pre-wrap break-words mt-1">{m.evidence}</pre>
                      </details>
                      <div :if={m.ban_summary} class="text-xs text-base-content/60 mt-1">
                        {m.ban_summary}
                      </div>
                    <% end %>
                  </td>
                  <td class="text-center">{Map.get(@subscription_counts, m.user_id, 0)}</td>
                  <td class="text-xs">
                    {format_dt(m.inserted_at)}
                    <div class="text-base-content/50">by {user_label(m.added_by)}</div>
                  </td>
                  <td>
                    <div class="flex flex-col gap-1 items-stretch">
                      <button
                        :if={@editing_id != m.id}
                        id={"edit-#{m.id}"}
                        phx-click="edit"
                        phx-value-id={m.id}
                        class="btn btn-xs btn-soft"
                      >
                        Edit
                      </button>
                      <button
                        :if={m.status == "watching"}
                        id={"ban-#{m.id}"}
                        phx-click="ban"
                        phx-value-id={m.id}
                        data-confirm={"Ban #{user_label(m.user)}? This blocks the account and cancels #{Map.get(@subscription_counts, m.user_id, 0)} live subscription(s) in Stripe immediately, with no refund."}
                        class="btn btn-xs btn-error"
                      >
                        Ban
                      </button>
                      <button
                        :if={m.status == "banned"}
                        id={"unban-#{m.id}"}
                        phx-click="unban"
                        phx-value-id={m.id}
                        data-confirm={"Unban #{user_label(m.user)}? Cancelled subscriptions are not restored."}
                        class="btn btn-xs btn-soft"
                      >
                        Unban
                      </button>
                      <button
                        :if={m.status == "watching"}
                        id={"remove-#{m.id}"}
                        phx-click="remove"
                        phx-value-id={m.id}
                        data-confirm={"Stop monitoring #{user_label(m.user)}? The evidence is deleted."}
                        class="btn btn-xs btn-ghost"
                      >
                        Remove
                      </button>
                    </div>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </div>
      </div>
    </div>
    """
  end
end

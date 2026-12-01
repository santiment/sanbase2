defmodule SanbaseWeb.MetricRegistryChangeSuggestionsLive do
  use SanbaseWeb, :live_view

  import SanbaseWeb.AdminLiveHelpers,
    only: [order_records_by_status: 1, put_changeset_error_flash: 3, update_row_by_id: 3]

  alias SanbaseWeb.AdminSharedComponents
  alias Sanbase.Metric.Registry.Permissions
  alias Sanbase.Metric.Registry.ChangeSuggestion

  @impl true
  def mount(_params, _session, socket) do
    # Load the rows only once the socket is connected. Otherwise all the change
    # requests are loaded and decoded twice - for the dead render and for the
    # connected one.
    rows = if connected?(socket), do: list_all_submissions(), else: []
    selected_tab = "pending_approval"
    roles = socket.assigns.current_user_role_names

    {:ok,
     socket
     |> assign(
       page_title: "Metric Registry | Change Requests",
       # The dead render has no rows, so it shows a loading text instead of 0 counts
       loaded?: connected?(socket),
       rows: rows,
       users:
         Enum.map(rows, & &1.submitted_by) |> Enum.uniq() |> Enum.reject(&is_nil/1) |> Enum.sort(),
       selected_tab: selected_tab,
       filters: %{},
       current_user_only: false,
       # Off by default - the Approve & Verify button is shown only after the
       # approver explicitly enables it for the current page visit.
       approve_and_verify_enabled: false,
       can_apply_change_suggestions?: Permissions.can?(:apply_change_suggestions, roles: roles),
       can_approve_and_verify?:
         Permissions.can?(:apply_change_suggestions, roles: roles) and
           Permissions.can?(:access_verified_status, roles: roles),
       form: to_form(%{})
     )}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <AdminSharedComponents.page_header
        title="Metric Registry Change Requests"
        current_user={@current_user}
        current_user_role_names={@current_user_role_names}
        trim_role_prefix="Metric Registry "
      />
      <AdminSharedComponents.nav_button
        text="Back to Metric Registry"
        href={~p"/admin/metric_registry"}
        icon="hero-home"
      />
      <div class="mt-4 flex flex-wrap items-end gap-x-6 gap-y-2">
        <.filters users={@users} filters={@filters} />
        <.approve_and_verify_toggle
          :if={@can_approve_and_verify?}
          enabled={@approve_and_verify_enabled}
        />
      </div>
      <div :if={!@loaded?} class="mt-6 text-sm text-base-content/60">
        Loading change requests...
      </div>
      <.tabs :if={@loaded?} rows={@rows} selected_tab={@selected_tab} filters={@filters} />
      <div :if={@loaded?} class="flex-1 py-2">
        <.table
          id="metric_registry_changes_suggestions"
          rows={visible_rows(@rows, @selected_tab, @filters)}
        >
          <:col :let={row} label="Request" col_class="w-64 max-w-64 align-top">
            <.request_metadata row={row} />
          </:col>
          <:col :let={row} label="Changes" col_class="align-top text-xs break-all min-w-64">
            <.formatted_changes is_new_metric={!row.metric_registry_id} changes={row.changes} />
          </:col>
          <:col :let={row} label="Notes" col_class="align-top text-xs break-words max-w-xs">
            {row.notes}
          </:col>
          <:action :let={row}>
            <.action_buttons
              form={@form}
              row={row}
              current_user={@current_user}
              current_user_role_names={@current_user_role_names}
              can_apply?={@can_apply_change_suggestions?}
              show_approve_and_verify={@can_approve_and_verify? and @approve_and_verify_enabled}
            />
          </:action>
        </.table>
      </div>
    </div>
    """
  end

  @impl true
  def handle_event("apply_filters", %{"only_submitted_by" => email}, socket) do
    {:noreply,
     assign(socket, filters: Map.put(socket.assigns.filters, :only_submitted_by, email))}
  end

  @impl true
  def handle_event("select_tab", %{"tab" => tab}, socket) do
    {:noreply, assign(socket, selected_tab: tab)}
  end

  @impl true
  def handle_event("toggle_approve_and_verify", _params, socket) do
    {:noreply,
     assign(socket, approve_and_verify_enabled: not socket.assigns.approve_and_verify_enabled)}
  end

  @impl true
  def handle_event(
        "take_action",
        %{
          "action" => "edit",
          "record_id" => record_id,
          "metric_registry_id" => metric_registry_id,
          "change_request_submitter_email" => submitted_by_email
        },
        socket
      ) do
    Permissions.raise_if_cannot(:edit_change_suggestion,
      roles: socket.assigns.current_user_role_names,
      user_email: socket.assigns.current_user.email,
      submitter_email: submitted_by_email
    )

    case metric_registry_id do
      none when none in [nil, ""] ->
        {:noreply,
         socket
         |> push_navigate(
           to: ~p"/admin/metric_registry/new?update_change_request_id=#{record_id}"
         )}

      _ ->
        {:noreply,
         socket
         |> push_navigate(
           to:
             ~p"/admin/metric_registry/edit/#{metric_registry_id}?update_change_request_id=#{record_id}"
         )}
    end
  end

  @impl true
  def handle_event("take_action", %{"action" => "undo", "record_id" => record_id}, socket) do
    Permissions.raise_if_cannot(:apply_change_suggestions,
      roles: socket.assigns.current_user_role_names
    )

    record_id = String.to_integer(record_id)

    case ChangeSuggestion.undo(record_id) do
      {:ok, record} ->
        rows =
          update_row_by_id(socket.assigns.rows, record_id, %{status: record.status})

        socket =
          socket
          |> assign(:rows, rows)
          |> put_flash(:info, "Successfully reverted the approved suggested changes!")

        {:noreply, socket}

      {:error, changeset} ->
        {:noreply,
         put_changeset_error_flash(socket, changeset, "Error reverting the suggested changes")}
    end
  end

  @impl true
  def handle_event(
        "take_action",
        %{"action" => action, "record_id" => record_id},
        socket
      )
      when action in ["approve", "decline", "approve_and_verify"] do
    {status, opts, done_text, doing_text} =
      case action do
        "approve" ->
          {"approved", [], "approved", "approving"}

        "decline" ->
          {"declined", [], "declined", "declining"}

        "approve_and_verify" ->
          {"approved", [verify: true], "approved and verified", "approving and verifying"}
      end

    Permissions.raise_if_cannot(:apply_change_suggestions,
      roles: socket.assigns.current_user_role_names
    )

    if action == "approve_and_verify" do
      if not socket.assigns.approve_and_verify_enabled do
        raise Permissions.Error, message: "Approve & Verify is not enabled"
      end

      Permissions.raise_if_cannot(:access_verified_status,
        roles: socket.assigns.current_user_role_names
      )
    end

    record_id = String.to_integer(record_id)

    case ChangeSuggestion.update_status(record_id, status, opts) do
      {:ok, _} ->
        rows = update_row_by_id(socket.assigns.rows, record_id, %{status: status})

        socket =
          socket
          |> assign(:rows, rows)
          |> put_flash(:info, "Successfully #{done_text} the suggested changes!")

        {:noreply, socket}

      {:error, changeset} ->
        # Reload the rows - the request might have been changed from another page,
        # e.g. it is no longer pending.
        {:noreply,
         socket
         |> assign(:rows, list_all_submissions())
         |> put_changeset_error_flash(changeset, "Error #{doing_text} the suggested changes")}
    end
  end

  defp visible_rows(rows, tab, filters) do
    rows
    |> Enum.filter(fn row -> row.status == tab end)
    |> maybe_apply_filter(:only_submitted_by, filters)
  end

  defp maybe_apply_filter(rows, :only_submitted_by, %{only_submitted_by: "all"}), do: rows

  defp maybe_apply_filter(rows, :only_submitted_by, %{only_submitted_by: email}) do
    Enum.filter(rows, fn row -> row.submitted_by == email end)
  end

  defp maybe_apply_filter(rows, _filter, _filters), do: rows

  defp formatted_changes(assigns) do
    ~H"""
    <div>
      <div :if={@is_new_metric and no_docs?(@changes)} class="font-bold text-error mb-1">
        MISSING DOCUMENTATION
      </div>
      <div>
        {Sanbase.ExAudit.Patch.format_patch(%{patch: @changes})}
      </div>
    </div>
    """
  end

  defp no_docs?(changes) do
    not Map.has_key?(changes, :docs)
  end

  attr :row, :map, required: true

  # Metric, status, dates and submitter stacked in one column, so the table fits
  # on one screen.
  defp request_metadata(assigns) do
    ~H"""
    <div class="flex flex-col gap-1 font-normal">
      <.link
        :if={@row.metric_registry_id}
        class="link link-primary font-semibold break-all"
        href={~p"/admin/metric_registry/show/#{@row.metric_registry_id}"}
        target="_blank"
      >
        {@row.metric_registry.metric}
      </.link>
      <div class="flex flex-wrap gap-1">
        <AdminSharedComponents.status_badge status={@row.status} class="badge-xs" />
        <span
          :if={!@row.metric_registry_id}
          class="badge badge-xs badge-success badge-soft whitespace-nowrap"
        >
          NEW METRIC
        </span>
      </div>
      <div class="text-xs text-base-content/70">
        <div class="text-nowrap">
          <span class="text-success font-semibold">Created</span>
          {Sanbase.Utils.DateTime.rough_duration_since(@row.inserted_at)} ago
        </div>
        <div :if={@row.inserted_at != @row.updated_at} class="text-nowrap">
          <span class="text-warning font-semibold">Updated</span>
          {Sanbase.Utils.DateTime.rough_duration_since(@row.updated_at)} ago
        </div>
        <div :if={@row.submitted_by} class="truncate" title={@row.submitted_by}>
          by {@row.submitted_by}
        </div>
      </div>
    </div>
    """
  end

  attr :enabled, :boolean, required: true

  defp approve_and_verify_toggle(assigns) do
    ~H"""
    <div class="flex items-center gap-3 pb-2">
      <label for="approve-and-verify-toggle" class="flex items-center gap-2 cursor-pointer shrink-0">
        <input
          id="approve-and-verify-toggle"
          type="checkbox"
          class="toggle toggle-sm toggle-success"
          checked={@enabled}
          phx-click="toggle_approve_and_verify"
        />
        <span class="text-sm font-semibold">Enable "Approve & Verify"</span>
      </label>
      <span class="text-xs text-base-content/60">
        Approves the change and marks the metric as verified in one step. Use only for changes that need no testing on stage (e.g. min plan or access changes). Not available for new metrics.
      </span>
    </div>
    """
  end

  defp filters(assigns) do
    ~H"""
    <div class="w-72">
      <form id="change-requests-filters" phx-change="apply_filters">
        <.input
          value={@filters[:only_submitted_by] || "all"}
          type="select"
          name="only_submitted_by"
          label="Filter by submitter"
          options={["all"] ++ @users}
        />
      </form>
    </div>
    """
  end

  defp tabs(assigns) do
    ~H"""
    <div role="tablist" class="tabs tabs-border mt-6">
      <.tab
        text="Pending Approval"
        tab="pending_approval"
        is_selected={@selected_tab == "pending_approval"}
        count={length(visible_rows(@rows, "pending_approval", @filters))}
      />
      <.tab
        text="Approved"
        tab="approved"
        is_selected={@selected_tab == "approved"}
        count={length(visible_rows(@rows, "approved", @filters))}
      />
      <.tab
        text="Declined"
        tab="declined"
        is_selected={@selected_tab == "declined"}
        count={length(visible_rows(@rows, "declined", @filters))}
      />
    </div>
    """
  end

  defp tab(assigns) do
    ~H"""
    <span
      role="tab"
      phx-click={JS.push("select_tab", value: %{tab: @tab})}
      class={["tab font-bold", if(@is_selected, do: "tab-active text-primary")]}
    >
      <span>
        {@text} ({@count})
      </span>
    </span>
    """
  end

  defp action_buttons(assigns) do
    ~H"""
    <.form
      for={@form}
      id={"change-request-actions-#{@row.id}"}
      phx-submit="take_action"
      class="flex flex-col gap-1 w-36 [&_button]:w-full"
    >
      <input type="hidden" name="record_id" value={@row.id} />
      <input type="hidden" name="metric_registry_id" value={@row.metric_registry_id} />
      <input type="hidden" name="change_request_submitter_email" value={@row.submitted_by} />

      <%!-- One button per row, same width, and only the buttons that apply to the
      current status - so nothing moves around between rows. Approving, declining
      and undoing need the approver permission. Submitters can edit their own
      pending requests without it. --%>
      <%= if @row.status == "pending_approval" do %>
        <AdminSharedComponents.approval_button
          :if={
            # Not offered for new metrics - they always need to be tested before verifying
            @show_approve_and_verify and not is_nil(@row.metric_registry_id)
          }
          name="action"
          id={"change-request-#{@row.id}-approve-and-verify"}
          value="approve_and_verify"
          text="Approve & Verify"
          disabled={false}
          variant="btn-success btn-outline"
        />
        <AdminSharedComponents.approval_button
          :if={@can_apply?}
          name="action"
          id={"change-request-#{@row.id}-approve"}
          value="approve"
          text="Approve"
          disabled={false}
          variant="btn-success"
        />
        <AdminSharedComponents.approval_button
          :if={@can_apply?}
          name="action"
          id={"change-request-#{@row.id}-decline"}
          value="decline"
          text="Decline"
          disabled={false}
          variant="btn-error"
        />
        <AdminSharedComponents.approval_button
          :if={
            Permissions.can?(:edit_change_suggestion,
              roles: @current_user_role_names,
              user_email: @current_user.email,
              submitter_email: @row.submitted_by
            )
          }
          name="action"
          disabled={false}
          id={"change-request-#{@row.id}-edit"}
          value="edit"
          text="Edit"
          variant="btn-secondary"
        />
      <% else %>
        <AdminSharedComponents.approval_button
          :if={@can_apply?}
          name="action"
          id={"change-request-#{@row.id}-undo"}
          value="undo"
          text={AdminSharedComponents.undo_text(@row.status)}
          disabled={
            # An approved new metric cannot be deleted by undoing the change here
            @row.status == "approved" and @row.metric_registry_id == nil
          }
          variant="btn-warning"
        />
      <% end %>
    </.form>
    """
  end

  defp list_all_submissions() do
    ChangeSuggestion.list_all_submissions()
    |> Enum.map(&Map.from_struct/1)
    |> Enum.map(
      &Map.update!(&1, :changes, fn encoded -> ChangeSuggestion.decode_changes(encoded) end)
    )
    |> order_records_by_status()
  end
end

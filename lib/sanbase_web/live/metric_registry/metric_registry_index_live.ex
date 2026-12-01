defmodule SanbaseWeb.MetricRegistryIndexLive do
  use SanbaseWeb, :live_view

  import SanbaseWeb.AvailableMetricsDescription
  import Sanbase.Utils.ErrorHandling, only: [changeset_errors_string: 1]

  alias Sanbase.Metric.Registry.Permissions
  alias Sanbase.Metric.Category.MetricCategoryMapping
  alias Sanbase.Metric.Registry.ChangeSuggestion
  alias SanbaseWeb.AvailableMetricsComponents
  alias SanbaseWeb.AdminSharedComponents
  alias SanbaseWeb.MetricRegistryComponents

  require Logger

  # Number of rows rendered at once. The rest are streamed in pages when the user
  # scrolls to the bottom of the table. Rendering all ~1k+ rows at once makes the
  # initial load and every filter change send and patch a multi-MB table.
  @page_size 100

  @impl true
  def mount(_params, _session, socket) do
    roles = socket.assigns.current_user_role_names

    socket =
      socket
      |> assign(
        page_title: "Metric Registry",
        show_verified_changes_modal: false,
        show_not_synced_diff: false,
        not_synced_metric_registry: nil,
        metrics: [],
        visible_metrics_ids: [],
        shown_count: 0,
        metric_ids_with_changes: MapSet.new(),
        pending_change_requests: %{},
        changed_metrics_ids: [],
        verified_metrics_updates_map: %{},
        filter: %{},
        sort_by: "ID ↑",
        category_mappings_by_metric_id: %{},
        can_edit?: Permissions.can?(:edit, roles: roles),
        can_access_verified_status?: Permissions.can?(:access_verified_status, roles: roles),
        can_access_sync_status?: Permissions.can?(:access_sync_status, roles: roles)
      )
      |> stream(:metrics, [])

    socket = if connected?(socket), do: load_metrics(socket), else: socket

    {:ok, socket}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.modal
      :if={@show_not_synced_diff}
      show
      id="not_synced_diff"
      max_modal_width="max-w-6xl"
      on_cancel={JS.push("hide_show_not_synced_diff")}
    >
      <.diff_since_last_sync metric_registry={@not_synced_metric_registry} />
    </.modal>

    <.modal
      :if={@show_verified_changes_modal}
      show
      id="verified_changes_modal"
      max_modal_width="max-w-6xl"
      on_cancel={JS.push("hide_show_verified_changes_modal")}
    >
      <.list_metrics_verified_status_changed
        changed_metrics_ids={@changed_metrics_ids}
        metrics={@metrics}
        category_mappings_by_metric_id={@category_mappings_by_metric_id}
      />
    </.modal>
    <div class="flex flex-col items-start justify-evenly">
      <AdminSharedComponents.page_header
        title="Metric Registry Index"
        current_user={@current_user}
        current_user_role_names={@current_user_role_names}
        trim_role_prefix="Metric Registry "
      />
      <div class="text-base-content/60 text-sm py-2">
        <div id="metrics-count">
          Showing {length(@visible_metrics_ids)} metrics
        </div>
      </div>
      <.summary
        metrics={@metrics}
        pending_change_requests={@pending_change_requests}
        show_verification_counts={@can_access_verified_status? and @can_access_sync_status?}
      />
      <.navigation current_user_role_names={@current_user_role_names} />
      <.filters
        filter={@filter}
        changed_metrics_ids={@changed_metrics_ids}
        can_access_verified_status?={@can_access_verified_status?}
        sort_by={@sort_by}
      />
      <AvailableMetricsComponents.table_with_popover_th
        id="metrics_registry"
        rows={@streams.metrics}
        row_item={fn {_dom_id, metric} -> metric end}
      >
        <:col :let={row} label="ID">
          {row.id}
        </:col>
        <:col :let={row} label="Metric Names" col_class="max-w-[420px]">
          <MetricRegistryComponents.metric_names
            metric={row.metric}
            internal_metric={row.internal_metric}
            human_readable_name={row.human_readable_name}
            status={row.status}
            category_mappings={Map.get(@category_mappings_by_metric_id, row.id, [])}
          />
          <.pending_change_requests_badge count={Map.get(@pending_change_requests, row.id, 0)} />
        </:col>
        <:col :let={row} label="Access">
          <.access_and_plans row={row} />
        </:col>
        <:col
          :let={row}
          label="Table"
          popover_target="popover-table"
          popover_target_text={get_popover_text(%{key: "Clickhouse Table"})}
        >
          <.tables_and_interval tables={row.tables} min_interval={row.min_interval} />
        </:col>
        <:col
          :let={row}
          :if={@can_access_verified_status?}
          label="Verified Status"
          popover_target="popover-verified-status"
          popover_target_text={get_popover_text(%{key: "Verified Status"})}
        >
          <.verified_toggle row={row} />
        </:col>

        <:col
          :let={row}
          :if={@can_access_sync_status?}
          label="Sync Status"
          popover_target="popover-sync-status"
          popover_target_text={get_popover_text(%{key: "Sync Status"})}
        >
          <.sync_status row={row} metric_ids_with_changes={@metric_ids_with_changes} />
        </:col>
        <:col :let={row} label="Dates">
          <AdminSharedComponents.dates_display
            inserted_at={row.inserted_at}
            updated_at={row.updated_at}
          />
        </:col>
        <:col
          :let={row}
          popover_target="popover-metric-details"
          popover_target_text={get_popover_text(%{key: "Metric Details"})}
        >
          <div class="flex flex-col gap-1.5">
            <.link
              navigate={~p"/admin/metric_registry/show/#{row.id}"}
              class="btn btn-sm btn-outline btn-primary"
            >
              Show
            </.link>
            <.link
              :if={@can_edit?}
              navigate={~p"/admin/metric_registry/edit/#{row.id}"}
              class="btn btn-sm btn-outline btn-success"
            >
              Edit
            </.link>
          </div>
        </:col>
      </AvailableMetricsComponents.table_with_popover_th>
      <div :if={@shown_count < length(@visible_metrics_ids)} class="w-full flex justify-center py-6">
        <button
          id="load-more-metrics"
          type="button"
          phx-click="load_more"
          phx-hook="InfiniteScroll"
          class="btn btn-sm btn-ghost"
        >
          Load more ({length(@visible_metrics_ids) - @shown_count} remaining)
        </button>
      </div>
    </div>
    """
  end

  @impl true
  def handle_event("apply_filters", params, socket) do
    visible_metrics_ids =
      apply_filters(socket.assigns.metrics, params)
      |> Enum.map(& &1.id)

    {:noreply,
     socket
     |> assign(filter: params, sort_by: Map.get(params, "sort_by", socket.assigns.sort_by))
     |> show_metrics(visible_metrics_ids)}
  end

  # The summary counters at the top apply a preset filter. Other filters are
  # cleared so the count on the counter matches the rows shown.
  def handle_event("quick_filter", %{"preset" => preset}, socket)
      when preset in ["unverified", "ready_to_sync"] do
    preset_filter =
      case preset do
        "unverified" -> %{"verified" => "no"}
        "ready_to_sync" -> %{"verified" => "yes", "synced" => "no"}
      end

    handle_event(
      "apply_filters",
      Map.put(preset_filter, "sort_by", socket.assigns.sort_by),
      socket
    )
  end

  def handle_event("cycle_filter", %{"name" => name}, socket)
      when name in ["deprecated", "verified", "synced", "has_docs"] do
    next = %{"" => "yes", "yes" => "no", "no" => ""}
    current = Map.get(socket.assigns.filter, name, "")
    filter = Map.put(socket.assigns.filter, name, Map.get(next, current, ""))

    handle_event("apply_filters", Map.put_new(filter, "sort_by", socket.assigns.sort_by), socket)
  end

  def handle_event("load_more", _params, socket) do
    %{visible_metrics_ids: ids, shown_count: shown_count, metrics: metrics} = socket.assigns
    next_page_ids = ids |> Enum.drop(shown_count) |> Enum.take(@page_size)

    {:noreply,
     socket
     |> assign(shown_count: shown_count + length(next_page_ids))
     |> stream(:metrics, metrics_by_ids(metrics, next_page_ids))}
  end

  def handle_event("show_verified_changes_modal", _params, socket) do
    {:noreply, socket |> assign(show_verified_changes_modal: true)}
  end

  def handle_event("hide_show_verified_changes_modal", _params, socket) do
    {:noreply, socket |> assign(show_verified_changes_modal: false)}
  end

  def handle_event("show_not_synced_diff", %{"metric_registry_id" => id}, socket) do
    {:noreply,
     socket
     |> assign(
       show_not_synced_diff: true,
       not_synced_metric_registry: Enum.find(socket.assigns.metrics, &(&1.id == id))
     )}
  end

  def handle_event("hide_show_not_synced_diff", _params, socket) do
    {:noreply, socket |> assign(show_not_synced_diff: false)}
  end

  def handle_event(
        "update_status_is_verified",
        %{"metric_registry_id" => id, "is_verified" => bool},
        socket
      ) do
    Permissions.raise_if_cannot(:access_verified_status,
      roles: socket.assigns.current_user_role_names
    )

    {:noreply, stage_verified_changes(socket, [{id, bool}])}
  end

  def handle_event("confirm_verified_changes_update", _params, socket) do
    Permissions.raise_if_cannot(:access_verified_status,
      roles: socket.assigns.current_user_role_names
    )

    changed_ids = socket.assigns.changed_metrics_ids
    errors = persist_verified_changes(socket.assigns)

    # The metrics in memory already hold the new values. Revert the ones that failed
    # to be written so the table does not show a state that is not in the DB.
    failed_original_values = Enum.map(errors, fn {id, old, _error} -> {id, old} end)

    socket =
      socket
      |> assign(
        metrics: put_is_verified(socket.assigns.metrics, failed_original_values),
        changed_metrics_ids: [],
        verified_metrics_updates_map: %{},
        show_verified_changes_modal: false
      )
      |> reapply_filters_after_save(changed_ids)

    {:noreply, put_verified_changes_flash(socket, length(changed_ids), errors)}
  end

  # Writes the staged verified statuses to the DB. Returns the failed ones as
  # {id, old_is_verified, error} tuples.
  defp persist_verified_changes(%{
         metrics: metrics,
         changed_metrics_ids: changed_ids,
         verified_metrics_updates_map: updates_map
       }) do
    metrics
    |> metrics_by_ids(changed_ids)
    |> Enum.flat_map(fn metric ->
      %{old: old, new: new} = Map.fetch!(updates_map, metric.id)

      # Explicitly put the old is_verified status in the first argument otherwise Ecto
      # will decide that the value does not change and will not mutate the DB.
      # Put the old is_verified here so after a few toggles we still know how it started
      case Sanbase.Metric.Registry.update_is_verified(%{metric | is_verified: old}, new) do
        {:ok, _} -> []
        {:error, error} -> [{metric.id, old, error}]
      end
    end)
  end

  defp put_verified_changes_flash(socket, changed_count, []) do
    put_flash(
      socket,
      :info,
      "Successfully updated the is_verified status of #{changed_count} metrics"
    )
  end

  defp put_verified_changes_flash(socket, changed_count, errors) do
    errors_str =
      Enum.map_join(errors, ", ", fn {_id, _old, error} -> changeset_errors_string(error) end)

    put_flash(
      socket,
      :error,
      """
      Successfully updated the is_verified status of #{changed_count - length(errors)} metrics.
      Failed to update the is_verified status of #{length(errors)} metrics.

      Errors:
      #{errors_str}
      """
    )
  end

  defp load_metrics(socket) do
    metrics = Sanbase.Metric.Registry.all()

    {:ok, metric_ids_with_changes} =
      Sanbase.Metric.Registry.Changelog.metric_registry_ids_with_changes()

    category_mappings_by_metric_id =
      MetricCategoryMapping.list_registry_mappings()
      |> Enum.group_by(& &1.metric_registry_id)

    socket
    |> assign(
      metrics: metrics,
      metric_ids_with_changes: metric_ids_with_changes,
      pending_change_requests: ChangeSuggestion.pending_counts_by_metric_registry_id(),
      category_mappings_by_metric_id: category_mappings_by_metric_id
    )
    |> show_metrics(Enum.map(metrics, & &1.id))
  end

  # Reset the stream to the first page of the given (already filtered and sorted) ids
  defp show_metrics(socket, visible_metrics_ids) do
    first_page_ids = Enum.take(visible_metrics_ids, @page_size)

    socket
    |> assign(visible_metrics_ids: visible_metrics_ids, shown_count: length(first_page_ids))
    |> stream(:metrics, metrics_by_ids(socket.assigns.metrics, first_page_ids), reset: true)
  end

  # After the verified changes are saved, apply the active filters again, so a
  # metric that no longer matches them (e.g. unverified while filtering by
  # Verified = yes) is removed. Toggling alone does not do this - a staged row
  # stays visible so the toggle can be reverted before it is saved.
  defp reapply_filters_after_save(socket, changed_ids) do
    %{metrics: metrics, filter: filter, visible_metrics_ids: visible_ids} = socket.assigns
    new_visible_ids = metrics |> apply_filters(filter) |> Enum.map(& &1.id)

    if new_visible_ids == visible_ids do
      refresh_rows(socket, changed_ids)
    else
      show_metrics(socket, new_visible_ids)
    end
  end

  # Re-render only the rows that are currently in the DOM. Inserting a row that is
  # not rendered yet would append it at the end of the table.
  defp refresh_rows(socket, ids) do
    %{visible_metrics_ids: visible_ids, shown_count: shown_count, metrics: metrics} =
      socket.assigns

    shown_ids = visible_ids |> Enum.take(shown_count) |> MapSet.new()
    ids = Enum.filter(ids, &(&1 in shown_ids))

    metrics
    |> metrics_by_ids(ids)
    |> Enum.reduce(socket, fn metric, acc -> stream_insert(acc, :metrics, metric) end)
  end

  defp stage_verified_changes(socket, changes) do
    verified_metrics_updates_map =
      merge_verified_updates(
        socket.assigns.verified_metrics_updates_map,
        socket.assigns.metrics,
        changes
      )

    # Keep only the IDs and not the full metric list otherwise this list needs to be
    # updated after each time the metrics list is mutated.
    changed_metrics_ids =
      for {id, %{old: old, new: new}} <- verified_metrics_updates_map, old != new, do: id

    socket
    |> assign(
      changed_metrics_ids: changed_metrics_ids,
      verified_metrics_updates_map: verified_metrics_updates_map,
      metrics: put_is_verified(socket.assigns.metrics, changes)
    )
    |> refresh_rows(Enum.map(changes, &elem(&1, 0)))
  end

  defp merge_verified_updates(updates_map, metrics, changes) do
    metrics_by_id = Map.new(metrics, &{&1.id, &1})

    Enum.reduce(changes, updates_map, fn {id, bool}, acc ->
      Map.update(
        acc,
        id,
        # Invoked only the first time the metric is staged, so after a few toggles
        # we still know the value stored in the DB
        %{old: Map.fetch!(metrics_by_id, id).is_verified, new: bool},
        &Map.put(&1, :new, bool)
      )
    end)
  end

  defp put_is_verified(metrics, []), do: metrics

  defp put_is_verified(metrics, id_value_pairs) do
    values = Map.new(id_value_pairs)

    Enum.map(metrics, fn metric ->
      case Map.fetch(values, metric.id) do
        {:ok, value} -> %{metric | is_verified: value}
        :error -> metric
      end
    end)
  end

  defp tables_and_interval(assigns) do
    ~H"""
    <div class="flex flex-col">
      <div :for={table_map <- @tables}>
        {Map.get(table_map, :name)}
      </div>
      <div class="text-base-content/60">
        (min interval <b>{@min_interval}</b>)
      </div>
    </div>
    """
  end

  defp diff_since_last_sync(assigns) do
    with {:ok, old_state_json} <-
           Sanbase.Metric.Registry.Changelog.state_before_last_sync(
             assigns.metric_registry.id,
             assigns.metric_registry.last_sync_datetime
           ) do
      metric_registry_map = Sanbase.Metric.Registry.to_synced_map(assigns.metric_registry)

      diff_changes =
        ExAudit.Diff.diff(old_state_json, metric_registry_map)

      html_safe_changes = Sanbase.ExAudit.Patch.format_patch(%{patch: diff_changes})

      assigns = assign(assigns, :html_safe_changes, html_safe_changes)

      ~H"""
      <div :if={@metric_registry.last_sync_datetime} class="font-bold text-xl text-primary mb-4">
        Diff Since Last Sync | {@metric_registry.metric}
      </div>
      <div
        :if={!@metric_registry.last_sync_datetime}
        class="font-bold text-base-content/60 text-sm mb-4"
      >
        Diff Since Metric Creation | {@metric_registry.metric}
      </div>
      <div>{@html_safe_changes}</div>
      """
    else
      err ->
        Logger.error("""
        Error in metric registry diff.
        Metric registry:
        #{Jason.encode!(assigns.metric_registry)}

        Error:
        #{inspect(err)}
        """)

        ~H"""
        <div>
          <div>
            This should not be visible.
          </div>
          <div>
            This can be caused because some things were done on staging before some of the helper database tables were introduced.
            <br /> If you see this message contact the backend team and share the following details:
          </div>
          <div>
            Metric Id: {@metric_registry.id}
          </div>
          <div>
            Metric Name: {@metric_registry.metric}
          </div>

          <div class="text-wrap break-words ">
            {:erlang.term_to_binary(@metric_registry) |> Base.encode64()}
          </div>
        </div>
        """
    end
  end

  attr :changed_metrics_ids, :list, required: true
  attr :metrics, :list, required: true
  attr :category_mappings_by_metric_id, :map, required: true

  defp list_metrics_verified_status_changed(assigns) do
    ~H"""
    <div>
      <div :if={@changed_metrics_ids == []}>
        No changes.
        Change the verified status of one or more metrics.
      </div>
      <div :if={@changed_metrics_ids != []}>
        <.table
          id="confirm_verified_changes_update_table"
          rows={metrics_by_ids(@metrics, @changed_metrics_ids)}
        >
          <:col :let={row} label="Metric" col_class="max-w-[420px]">
            <MetricRegistryComponents.metric_names
              metric={row.metric}
              internal_metric={row.internal_metric}
              human_readable_name={row.human_readable_name}
              status={row.status}
              category_mappings={Map.get(@category_mappings_by_metric_id, row.id, [])}
            />
          </:col>
          <:col :let={row} label="New Status">
            <span :if={row.is_verified} class="ms-3 text-sm font-bold text-success">VERIFIED</span>
            <span :if={!row.is_verified} class="ms-3 text-sm font-bold text-error">UNVERIFIED</span>
          </:col>
        </.table>
        <div class="mt-4">
          <AdminSharedComponents.action_button
            id="confirm-verified-changes"
            phx_click="confirm_verified_changes_update"
            phx_disable_with="Saving..."
            class="btn-success"
            text="Confirm Changes"
            count={length(@changed_metrics_ids)}
          />
          <AdminSharedComponents.action_button
            phx_click="hide_show_verified_changes_modal"
            class="btn-soft"
            text="Close"
          />
        </div>
      </div>
    </div>
    """
  end

  attr :metrics, :list, required: true
  attr :pending_change_requests, :map, required: true
  attr :show_verification_counts, :boolean, required: true

  # Counters of what is left to do. The verification ones apply a filter on click,
  # the change requests one leads to the change requests page.
  defp summary(assigns) do
    assigns =
      assign(assigns,
        unverified_count: Enum.count(assigns.metrics, &(&1.is_verified == false)),
        ready_to_sync_count: Enum.count(assigns.metrics, &ready_to_sync?/1),
        pending_change_requests_count:
          assigns.pending_change_requests |> Map.values() |> Enum.sum()
      )

    ~H"""
    <div id="metric-registry-summary" class="flex flex-wrap items-center gap-2 my-1 text-xs">
      <button
        :if={@show_verification_counts}
        id="summary-unverified"
        type="button"
        phx-click={JS.push("quick_filter", value: %{preset: "unverified"})}
        title="Show the metrics waiting for verification"
        class="badge badge-soft badge-error gap-1 cursor-pointer hover:brightness-95"
      >
        <span class="font-bold">{@unverified_count}</span> waiting for verification
      </button>
      <button
        :if={@show_verification_counts}
        id="summary-ready-to-sync"
        type="button"
        phx-click={JS.push("quick_filter", value: %{preset: "ready_to_sync"})}
        title="Show the verified metrics that are not synced yet"
        class="badge badge-soft badge-success gap-1 cursor-pointer hover:brightness-95"
      >
        <span class="font-bold">{@ready_to_sync_count}</span> ready to sync
      </button>
      <.link
        id="summary-pending-change-requests"
        navigate={~p"/admin/metric_registry/change_suggestions"}
        title="Open the change requests"
        class="badge badge-soft badge-warning gap-1 hover:brightness-95"
      >
        <span class="font-bold">{@pending_change_requests_count}</span> pending change requests
      </.link>
    </div>
    """
  end

  attr :count, :integer, required: true

  defp pending_change_requests_badge(assigns) do
    ~H"""
    <.link
      :if={@count > 0}
      navigate={~p"/admin/metric_registry/change_suggestions"}
      class="badge badge-xs badge-warning badge-soft mt-1 whitespace-nowrap"
    >
      {@count} pending change {if @count == 1, do: "request", else: "requests"}
    </.link>
    """
  end

  attr :row, :map, required: true

  defp access_and_plans(assigns) do
    ~H"""
    <div class="flex flex-col items-start gap-0.5 text-xs">
      <span class={[
        "badge badge-xs badge-soft uppercase",
        if(@row.access == "free", do: "badge-success", else: "badge-warning")
      ]}>
        {@row.access}
      </span>
      <div class="text-nowrap">
        <span class="text-base-content/60">Sanbase:</span>
        <span data-plan="sanbase" class={plan_class(@row.sanbase_min_plan)}>{@row.sanbase_min_plan ||
          "-"}</span>
      </div>
      <div class="text-nowrap">
        <span class="text-base-content/60">API:</span>
        <span data-plan="api" class={plan_class(@row.sanapi_min_plan)}>{@row.sanapi_min_plan || "-"}</span>
      </div>
    </div>
    """
  end

  defp plan_class("pro"), do: "font-semibold text-info"
  defp plan_class("max"), do: "font-semibold text-secondary"
  defp plan_class(_), do: nil

  attr :row, :map, required: true

  defp verified_toggle(assigns) do
    ~H"""
    <label class="inline-flex items-center me-5 cursor-pointer">
      <input
        type="checkbox"
        class="sr-only peer"
        checked={@row.is_verified}
        phx-click={
          JS.push("update_status_is_verified",
            value: %{metric_registry_id: @row.id, is_verified: !@row.is_verified}
          )
        }
      />
      <div class="relative w-11 h-6 bg-error rounded-full peer peer-checked:after:translate-x-full rtl:peer-checked:after:-translate-x-full peer-checked:after:border-white after:content-[''] after:absolute after:top-0.5 after:start-[2px] after:bg-white after:border-base-300 after:border after:rounded-full after:h-5 after:w-5 after:transition-all peer-checked:bg-success">
      </div>
    </label>
    """
  end

  defp sync_status(assigns) do
    ~H"""
    <div>
      <span :if={@row.sync_status == "synced"} class="text-success ms-3 text-sm font-bold">
        SYNCED
      </span>

      <span :if={@row.sync_status == "not_synced"} class="text-error ms-3 text-sm font-bold">
        <div>NOT SYNCED</div>
      </span>

      <div
        :if={@row.sync_status == "not_synced" and @row.id in @metric_ids_with_changes}
        class="text-base-content/60 text-sm font-semibold cursor-pointer"
        phx-click={JS.push("show_not_synced_diff", value: %{metric_registry_id: @row.id})}
      >
        (click to see diff)
      </div>

      <div
        :if={@row.sync_status == "not_synced" and @row.id not in @metric_ids_with_changes}
        class="text-base-content/60 text-xs font-semibold "
      >
        (New metric, no changes)
      </div>
    </div>
    """
  end

  defp navigation(assigns) do
    ~H"""
    <div class="my-2">
      <div>
        <AdminSharedComponents.nav_button
          :if={Permissions.can?(:create, roles: @current_user_role_names)}
          icon="hero-plus"
          text="Create New Metric"
          href={~p"/admin/metric_registry/new"}
        />
        <AdminSharedComponents.nav_button
          icon="hero-list-bullet"
          text="See Change Requests"
          href={~p"/admin/metric_registry/change_suggestions"}
        />

        <AdminSharedComponents.nav_button
          :if={Permissions.can?(:start_sync, roles: @current_user_role_names)}
          icon="hero-arrow-path-rounded-square"
          text="Sync Metrics"
          href={~p"/admin/metric_registry/sync"}
        />

        <AdminSharedComponents.nav_button
          :if={Permissions.can?(:see_sync_runs, roles: @current_user_role_names)}
          text="List Sync Runs"
          href={~p"/admin/metric_registry/sync_runs"}
          icon="hero-list-bullet"
        />

        <AdminSharedComponents.nav_button
          icon="hero-document-text"
          text="Docs"
          href="https://github.com/santiment/sanbase2/blob/master/docs/metric_registry/index.md"
          target="_blank"
        />

        <AdminSharedComponents.nav_button
          icon="hero-tag"
          text="Categorization"
          href={~p"/admin/metric_registry/categorization"}
        />
        <AdminSharedComponents.nav_button
          icon="hero-list-bullet"
          text="UI Display Order"
          href={~p"/admin/metric_registry/display_order"}
        />
        <AdminSharedComponents.nav_button
          icon="hero-tag"
          text="Tags"
          href={~p"/admin/metric_registry/tags"}
        />
      </div>
    </div>
    """
  end

  defp filters(assigns) do
    assigns = assign(assigns, :plans, ["free", "pro", "max"])

    ~H"""
    <div>
      <form id="metric-registry-filters" phx-change="apply_filters" class="flex flex-col mb-4">
        <div>
          <span class="text-sm font-semibold leading-6 text-base-content">Filters</span>
          <div class="flex flex-col flex-wrap space-y-2 items-start md:flex-row md:items-center md:gap-x-2 md:space-y-0">
            <.filter_input
              id="metric-name-search"
              value={@filter["match_metric"]}
              name="match_metric"
              placeholder="Filter by metric name"
            />

            <.filter_select
              name="status"
              value={@filter["status"]}
              prompt="All Statuses"
              options={
                Enum.map(Sanbase.Metric.Registry.allowed_statuses(), &{String.capitalize(&1), &1})
              }
            />
            <.filter_select
              name="access"
              value={@filter["access"]}
              prompt="Any Access"
              options={[{"Free", "free"}, {"Restricted", "restricted"}]}
            />
            <.filter_select
              name="sanbase_min_plan"
              value={@filter["sanbase_min_plan"]}
              prompt="Any Sanbase Plan"
              options={Enum.map(@plans, &{"Sanbase: #{String.capitalize(&1)}", &1})}
            />
            <.filter_select
              name="sanapi_min_plan"
              value={@filter["sanapi_min_plan"]}
              prompt="Any API Plan"
              options={Enum.map(@plans, &{"API: #{String.capitalize(&1)}", &1})}
            />
          </div>
          <div class="flex flex-wrap items-center gap-2 mt-3">
            <.tri_state_filter
              name="deprecated"
              label="Deprecated"
              negated_label="Not deprecated"
              value={@filter["deprecated"]}
            />
            <.tri_state_filter
              name="verified"
              label="Verified"
              negated_label="Unverified"
              value={@filter["verified"]}
            />
            <.tri_state_filter
              name="synced"
              label="Synced"
              negated_label="Not synced"
              value={@filter["synced"]}
            />
            <.tri_state_filter
              name="has_docs"
              label="Has docs"
              negated_label="Without docs"
              value={@filter["has_docs"]}
            />
          </div>
        </div>
        <div>
          <span class="text-sm font-semibold leading-6 text-base-content">Sort By</span>
          <.input
            id="sort-by"
            type="select"
            name="sort_by"
            value={@sort_by}
            options={[
              "ID ↑",
              "ID ↓",
              "Name ↑",
              "Name ↓",
              "Created At ↑",
              "Created At ↓",
              "Updated At ↑",
              "Updated At ↓"
            ]}
          />
        </div>
      </form>
      <AdminSharedComponents.action_button
        :if={@can_access_verified_status?}
        id="show-verified-changes"
        phx_click="show_verified_changes_modal"
        class={
          if(@changed_metrics_ids == [],
            do:
              "bg-base-100 border border-base-content/40 hover:bg-base-200 hover:border-base-content/70",
            else: "btn-success"
          )
        }
        text="Apply Verified Status Changes"
        count={length(@changed_metrics_ids)}
      />
    </div>
    """
  end

  defp filter_input(assigns) do
    ~H"""
    <input
      type="search"
      id={@id}
      value={@value || ""}
      name={@name}
      class="input input-bordered input-sm w-64"
      placeholder={@placeholder}
      phx-debounce="200"
    />
    """
  end

  attr :name, :string, required: true
  attr :value, :string, default: nil
  attr :prompt, :string, required: true
  attr :options, :list, required: true, doc: "A list of {label, value} tuples"

  defp filter_select(assigns) do
    ~H"""
    <select id={"filter-#{@name}"} name={@name} class="select select-bordered select-sm w-44">
      <option value="">{@prompt}</option>
      <option :for={{label, value} <- @options} value={value} selected={@value == value}>
        {label}
      </option>
    </select>
    """
  end

  attr :name, :string, required: true
  attr :label, :string, required: true, doc: "Shown for 'any' and 'yes', e.g. Verified"
  attr :negated_label, :string, required: true, doc: "Shown for 'no', e.g. Unverified"
  attr :value, :string, default: nil

  # A chip that cycles any -> yes -> no on click. The value is kept in a hidden
  # input, so it is sent with the filters form like any other input.
  defp tri_state_filter(assigns) do
    assigns = assign(assigns, :value, assigns.value || "")

    ~H"""
    <input type="hidden" name={@name} value={@value} />
    <button
      type="button"
      id={"filter-#{@name}"}
      data-state={if @value == "", do: "any", else: @value}
      phx-click={JS.push("cycle_filter", value: %{name: @name})}
      title="Click to switch between: any, yes, no"
      class={[
        "badge gap-1 cursor-pointer select-none transition-colors",
        tri_state_class(@value)
      ]}
    >
      <.icon :if={@value == "yes"} name="hero-check" class="size-3" />
      <.icon :if={@value == "no"} name="hero-x-mark" class="size-3" />
      {if @value == "no", do: @negated_label, else: @label}
    </button>
    """
  end

  defp tri_state_class("yes"), do: "badge-primary"
  defp tri_state_class("no"), do: "badge-neutral"

  defp tri_state_class(_),
    do: "badge-ghost text-base-content/60 hover:text-base-content hover:bg-base-300"

  defp apply_filters(metrics, filters) do
    metrics
    |> maybe_apply_filter(:match_metric, filters)
    |> filter_by_value(filters, :status)
    |> filter_by_value(filters, :access)
    |> filter_by_value(filters, :sanbase_min_plan)
    |> filter_by_value(filters, :sanapi_min_plan)
    |> filter_tri_state(filters, "deprecated", &deprecated?/1)
    |> filter_tri_state(filters, "verified", &(&1.is_verified == true))
    |> filter_tri_state(filters, "synced", &(&1.sync_status == "synced"))
    |> filter_tri_state(filters, "has_docs", &(&1.docs != []))
    |> maybe_apply_filter(:sort_by, filters)
  end

  # Keep the metrics whose field equals the selected value. "" means any value.
  defp filter_by_value(metrics, filters, field) do
    case Map.get(filters, to_string(field)) do
      value when value in [nil, ""] -> metrics
      value -> Enum.filter(metrics, &(Map.get(&1, field) == value))
    end
  end

  # "yes" keeps the metrics matching the predicate, "no" keeps the rest, "" keeps all.
  defp filter_tri_state(metrics, filters, name, predicate) do
    case Map.get(filters, name) do
      "yes" -> Enum.filter(metrics, predicate)
      "no" -> Enum.reject(metrics, predicate)
      _ -> metrics
    end
  end

  defp deprecated?(metric) do
    metric.is_deprecated == true or
      (not is_nil(metric.hard_deprecate_after) and
         DateTime.before?(metric.hard_deprecate_after, DateTime.utc_now()))
  end

  defp ready_to_sync?(metric),
    do: metric.is_verified == true and metric.sync_status == "not_synced"

  defp maybe_apply_filter(metrics, :match_metric, %{"match_metric" => query})
       when query != "" do
    query = String.downcase(query)
    query_parts = String.split(query)

    metrics
    |> Enum.filter(fn m ->
      Enum.all?(query_parts, fn part -> String.contains?(m.metric, part) end) or
        Enum.all?(query_parts, fn part -> String.contains?(m.internal_metric, part) end) or
        Enum.all?(query_parts, fn part ->
          String.contains?(String.downcase(m.human_readable_name), part)
        end)
    end)
    |> Enum.sort_by(&String.jaro_distance(query, &1.metric), :desc)
  end

  defp maybe_apply_filter(metrics, :sort_by, %{"sort_by" => sort_by}) do
    case sort_by do
      "ID ↑" -> Enum.sort_by(metrics, & &1.id, :asc)
      "ID ↓" -> Enum.sort_by(metrics, & &1.id, :desc)
      "Name ↑" -> Enum.sort_by(metrics, & &1.metric, :asc)
      "Name ↓" -> Enum.sort_by(metrics, & &1.metric, :desc)
      "Created At ↑" -> Enum.sort_by(metrics, & &1.inserted_at, {:asc, DateTime})
      "Created At ↓" -> Enum.sort_by(metrics, & &1.inserted_at, {:desc, DateTime})
      "Updated At ↑" -> Enum.sort_by(metrics, & &1.updated_at, {:asc, DateTime})
      "Updated At ↓" -> Enum.sort_by(metrics, & &1.updated_at, {:desc, DateTime})
    end
  end

  defp maybe_apply_filter(metrics, _, _), do: metrics

  # Returns the metrics with the given ids, in the order of the ids
  defp metrics_by_ids(_metrics, []), do: []

  defp metrics_by_ids(metrics, ids) do
    metrics_map = Map.new(metrics, &{&1.id, &1})
    Enum.map(ids, &Map.fetch!(metrics_map, &1))
  end
end

defmodule SanbaseWeb.Admin.MetricVersionsLive.Show do
  @moduledoc ~s"""
  One metric version: its details, and a grid per product of the plans that can use
  it. The grid is edited locally and saved in one go, replacing the version's plan
  access (`Sanbase.Metric.VersionPlanAccess.replace_all/2`).
  """

  use SanbaseWeb, :live_view

  import SanbaseWeb.Admin.MetricVersionsLive.Components

  alias Sanbase.Admin.Permissions
  alias Sanbase.Billing.Plan.MetricVersionAccess
  alias Sanbase.Metric.VersionAlias
  alias Sanbase.Metric.VersionPlanAccess

  @no_access %{enabled: false, billing_interval: "any", accessible_if_trial: true}

  # Fields that running API clients depend on, editable only after unlocking them.
  @unlockable_fields ["version_num", "version_name"]

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    {:ok,
     socket
     |> assign(:can_edit?, Permissions.can?(:edit, roles: socket.assigns.current_user_role_names))
     |> assign(:products, VersionPlanAccess.products())
     |> assign(:plan_access_enforced?, MetricVersionAccess.enforce?())
     |> load(id)}
  end

  @impl true
  def handle_event("validate_details", %{"version_alias" => params}, socket) do
    {:noreply, assign_details_form(socket, details_params(socket, params), :validate)}
  end

  # Locking a field drops its typed value and keeps the other unsaved edits.
  def handle_event("toggle_unlock", %{"field" => field}, socket)
      when field in @unlockable_fields do
    with_edit_permission(socket, fn ->
      unlocked = socket.assigns.unlocked

      unlocked =
        if MapSet.member?(unlocked, field),
          do: MapSet.delete(unlocked, field),
          else: MapSet.put(unlocked, field)

      socket = assign(socket, :unlocked, unlocked)
      params = details_params(socket, socket.assigns.details_form.params)

      {:noreply, assign_details_form(socket, params, :validate)}
    end)
  end

  def handle_event("save_details", %{"version_alias" => params}, socket) do
    with_edit_permission(socket, fn ->
      case VersionAlias.update(socket.assigns.version, details_params(socket, params)) do
        {:ok, version} ->
          {:noreply, socket |> put_flash(:info, "Saved.") |> load(version.id)}

        {:error, changeset} ->
          {:noreply, assign(socket, :details_form, to_form(changeset, action: :update))}
      end
    end)
  end

  def handle_event("delete", _params, socket) do
    with_edit_permission(socket, fn ->
      case VersionAlias.delete(socket.assigns.version) do
        {:ok, version} ->
          {:noreply,
           socket
           |> put_flash(:info, "Deleted #{version.version_name}.")
           |> push_navigate(to: ~p"/admin/metric_versions")}

        {:error, changeset} ->
          {:noreply, put_flash(socket, :error, "Not deleted: #{errors_to_string(changeset)}")}
      end
    end)
  end

  def handle_event("change_access", %{"access" => params}, socket) do
    {:noreply, assign(socket, :access, merge_access(socket.assigns.access, params))}
  end

  def handle_event("change_access", _params, socket), do: {:noreply, socket}

  def handle_event("discard_access", _params, socket) do
    {:noreply, assign(socket, :access, socket.assigns.saved_access)}
  end

  def handle_event("save_access", _params, socket) do
    with_edit_permission(socket, fn ->
      %{version: version, access: access, grid_editable?: grid_editable?} = socket.assigns

      if grid_editable?,
        do: save_access(socket, version, access),
        else:
          {:noreply,
           put_flash(socket, :error, "The plan access of this version cannot be edited here.")}
    end)
  end

  defp save_access(socket, version, access) do
    case VersionPlanAccess.replace_all(version, enabled_entries(access, version)) do
      {:ok, _rows} ->
        {:noreply,
         socket
         |> put_flash(:info, "Plan access saved. It applies to requests right away.")
         |> load(version.id)}

      {:error, changeset} ->
        {:noreply, put_flash(socket, :error, "Not saved: #{errors_to_string(changeset)}")}
    end
  end

  # The number and the name change only while their edit is unlocked. The toggles sit
  # in the form, so the change event a toggle sends may still carry the value - it is
  # dropped here, as is one in an event sent without the page.
  defp details_params(socket, params) do
    Map.drop(params, @unlockable_fields -- MapSet.to_list(socket.assigns.unlocked))
  end

  defp team_only_help(version, enforced?) do
    who =
      cond do
        experimental?(version) ->
          "Only @santiment.net users can see and use this version, and only with alpha access."

        enforced? ->
          "Only @santiment.net users can see and use this version, and only with a plan " <>
            "ticked below."

        true ->
          "Only @santiment.net users can see and use this version. Plan access is not " <>
            "enforced right now (METRIC_VERSION_ACCESS_ENFORCE is off), so any team member " <>
            "can use it, whatever their plan."
      end

    who <>
      " Everyone else does not see it in the available versions, and requests for it are " <>
      "answered as for a version that does not exist."
  end

  defp team_only_unsaved_note(version) do
    saved = if version.team_only, do: "team only", else: "available to everyone with access"
    "Not saved yet - until you click Save details, the version stays #{saved}."
  end

  defp team_only_access_notice(version, status, plan_access_enforced?) do
    cond do
      experimental?(version) ->
        "Team only: of the users with alpha access, only @santiment.net users can use " <>
          "this version. Untick \"Team only\" above to release it to every alpha user."

      plan_access_enforced? ->
        case status do
          "alpha" ->
            "Team only: of the alpha users on the plans ticked below, only @santiment.net " <>
              "users can use this version. Untick \"Team only\" above to release it to all " <>
              "alpha users on these plans."

          "beta" ->
            "Team only: of the alpha and beta users on the plans ticked below, only " <>
              "@santiment.net users can use this version. Untick \"Team only\" above to " <>
              "release it to all alpha and beta users on these plans."

          _ ->
            "Team only: of the plans ticked below, only @santiment.net users can use this " <>
              "version. Untick \"Team only\" above to release it to everyone on these plans."
        end

      true ->
        case status do
          "alpha" ->
            "Team only: only @santiment.net users with alpha access can use this version. " <>
              "Plan access is not enforced right now, so any alpha team member can, whatever " <>
              "their plan, and unticking \"Team only\" releases it to all alpha users."

          "beta" ->
            "Team only: only @santiment.net users with alpha or beta access can use this " <>
              "version. Plan access is not enforced right now, so any alpha or beta team " <>
              "member can, whatever their plan, and unticking \"Team only\" releases it to " <>
              "all alpha and beta users."

          _ ->
            "Team only: only @santiment.net users can use this version. Plan access is not " <>
              "enforced right now, so any team member can, whatever their plan, and unticking " <>
              "\"Team only\" releases it to everyone."
        end
    end
  end

  attr(:id, :string, required: true)
  attr(:field, :string, required: true)
  attr(:unlocked, :boolean, required: true)
  attr(:label, :string, required: true)

  defp unlock_toggle(assigns) do
    ~H"""
    <label for={@id} class="flex w-fit cursor-pointer items-center gap-2 text-sm -mt-1 mb-2">
      <input
        id={@id}
        type="checkbox"
        checked={@unlocked}
        phx-click="toggle_unlock"
        phx-value-field={@field}
        class="toggle toggle-xs toggle-warning"
      />
      <span class="text-base-content/70">{@label}</span>
    </label>
    """
  end

  # Changing the number or the name changes what running API clients get, so saving
  # asks first. nil renders no attribute, so other saves go through without asking.
  defp save_confirmation(_version, nil, nil), do: nil

  defp save_confirmation(version, new_num, new_name) do
    [
      new_num &&
        "The number changes from #{version.version_num} to #{new_num}: clients that send " <>
          "#{version.version_name} will get different data.",
      new_name &&
        "The name changes from #{version.version_name} to #{new_name}: clients that send " <>
          "#{version.version_name} will get an error."
    ]
    |> Enum.filter(& &1)
    |> Enum.concat(["Save anyway?"])
    |> Enum.join("\n\n")
  end

  defp with_edit_permission(socket, fun) do
    if socket.assigns.can_edit? do
      fun.()
    else
      {:noreply, SanbaseWeb.AdminEditPermission.put_denied_flash(socket)}
    end
  end

  defp load(socket, id) do
    version = VersionAlias.get_with_plan_access!(id)
    access = access_from_rows(version.plan_access)
    duplicated = duplicated_plans(version.plan_access)

    socket
    |> assign(:page_title, "Metric version #{version.version_name}")
    |> assign(:version, version)
    |> assign(:access, access)
    |> assign(:saved_access, access)
    |> assign(:editable?, socket.assigns.can_edit? and not VersionAlias.locked?(version))
    |> assign(:duplicated_plans, duplicated)
    |> assign(:unlocked, MapSet.new())
    |> assign(
      :grid_editable?,
      socket.assigns.can_edit? and access_configurable?(version) and duplicated == []
    )
    |> assign_details_form(%{})
  end

  # Plans with more than one row (one per billing interval). The grid shows one entry
  # per plan, so saving would merge them - it is not editable until they are fixed.
  defp duplicated_plans(rows) do
    for {{product, plan}, [_, _ | _] = plan_rows} <- Enum.group_by(rows, &{&1.product, &1.plan}),
        do: %{product: product, plan: plan, intervals: Enum.map(plan_rows, & &1.billing_interval)}
  end

  defp assign_details_form(socket, params, action \\ nil) do
    %{version: version} = socket.assigns
    changeset = VersionAlias.changeset(version, params)
    exposed_in = Ecto.Changeset.get_field(changeset, :exposed_in)

    socket
    |> assign(:details_form, to_form(changeset, action: action))
    |> assign(:new_version_num, Ecto.Changeset.get_change(changeset, :version_num))
    |> assign(:new_version_name, Ecto.Changeset.get_change(changeset, :version_name))
    |> assign(:new_team_only, Ecto.Changeset.get_change(changeset, :team_only))
    # What the form says now, saved or not, so the plan access notice follows the box.
    |> assign(:team_only?, Ecto.Changeset.get_field(changeset, :team_only) == true)
    |> assign(:status, Ecto.Changeset.get_field(changeset, :status))
    |> assign(:removed_by_exposure, removed_by_exposure(version, exposed_in))
  end

  # The saved plan access rows that saving the new `exposed_in` would delete.
  defp removed_by_exposure(%VersionAlias{} = version, exposed_in) do
    narrowed = %VersionAlias{version | exposed_in: exposed_in}
    Enum.reject(version.plan_access, &VersionAlias.exposed_in?(narrowed, &1.product))
  end

  # The default version is always available and Experimental ones follow the alpha
  # rule, so plan access is not used for them.
  defp access_configurable?(version),
    do: not default_version?(version) and not experimental?(version)

  # %{{product, plan} => %{enabled:, billing_interval:, accessible_if_trial:}} for every
  # plan of the grid. Several rows of one plan (one per interval) show as one entry.
  defp access_from_rows(rows) do
    empty =
      for product <- VersionPlanAccess.products(),
          plan <- [VersionPlanAccess.any_plan() | VersionPlanAccess.plans(product)],
          into: %{},
          do: {{product, plan}, @no_access}

    Enum.reduce(rows, empty, fn row, access ->
      Map.update(access, {row.product, row.plan}, entry_from_row(row), fn existing ->
        if existing.enabled and existing.billing_interval != row.billing_interval,
          do: %{existing | billing_interval: "any"},
          else: entry_from_row(row)
      end)
    end)
  end

  defp entry_from_row(row) do
    %{
      enabled: true,
      billing_interval: row.billing_interval,
      accessible_if_trial: row.accessible_if_trial
    }
  end

  # Disabled inputs are not submitted, so a value that is missing keeps what it was.
  defp merge_access(access, params) do
    Enum.reduce(params, access, fn {product, plans}, access ->
      Enum.reduce(plans, access, fn {plan, values}, access ->
        Map.update(access, {product, plan}, @no_access, fn entry ->
          %{
            enabled: boolean(values["enabled"], entry.enabled),
            billing_interval: values["billing_interval"] || entry.billing_interval,
            accessible_if_trial: boolean(values["accessible_if_trial"], entry.accessible_if_trial)
          }
        end)
      end)
    end)
  end

  defp boolean(nil, default), do: default
  defp boolean(value, _default), do: value == "true"

  defp enabled_entries(access, version) do
    for {{product, plan}, %{enabled: true} = entry} <- access,
        VersionAlias.exposed_in?(version, product) do
      %{
        product: product,
        plan: plan,
        billing_interval: entry.billing_interval,
        accessible_if_trial: entry.accessible_if_trial
      }
    end
  end

  # [{plan, entry}] in grid order. Plans set outside this page (a Sanbase row for a
  # SanAPI plan) are shown too, so saving does not drop them.
  defp grid_rows(access, product) do
    known = [VersionPlanAccess.any_plan() | VersionPlanAccess.plans(product)]
    other = for {{^product, plan}, _} <- access, plan not in known, do: plan

    for plan <- known ++ Enum.sort(other), do: {plan, entry(access, product, plan)}
  end

  defp entry(access, product, plan), do: Map.get(access, {product, plan}, @no_access)

  # "All plans" without billing or trial limits already gives every other plan access.
  defp covered_by_any?(access, product) do
    match?(
      %{enabled: true, billing_interval: "any", accessible_if_trial: true},
      entry(access, product, VersionPlanAccess.any_plan())
    )
  end

  defp summary(access, product) do
    entries =
      for {{^product, plan}, %{enabled: true} = entry} <- access do
        Map.merge(entry, %{product: product, plan: plan})
      end

    case entries do
      [] -> "Nobody"
      entries -> entries |> sort_entries() |> Enum.map_join(", ", &access_label/1)
    end
  end

  defp field_name(product, plan, field), do: "access[#{product}][#{plan}][#{field}]"
  defp field_id(product, plan, field), do: "access-#{product}-#{plan}-#{field}"

  defp errors_to_string(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, _opts} -> msg end)
    |> Enum.map_join("; ", fn {field, messages} -> "#{field} #{Enum.join(messages, ", ")}" end)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="p-6 max-w-7xl space-y-6">
      <div>
        <.link navigate={~p"/admin/metric_versions"} class="link link-hover text-sm">
          ← Metric versions
        </.link>
        <div class="mt-2 flex flex-wrap items-start justify-between gap-4">
          <div>
            <h1 class="text-3xl font-bold">{@version.version_name}</h1>
            <div class="mt-1 flex items-center gap-2 text-sm text-base-content/70">
              <span class="font-mono">{@version.version_num}</span>
              <.scope_badge scope={@version.scope} />
              <span
                :if={not experimental?(@version) and @version.status in ["alpha", "beta"]}
                id="status-badge"
                class="badge badge-warning badge-sm"
              >
                {@version.status}
              </span>
              <span :if={@version.team_only} id="team-only-badge" class="badge badge-info badge-sm">
                Team only
              </span>
            </div>
          </div>
          <button
            :if={@editable?}
            id="delete-version"
            type="button"
            phx-click="delete"
            data-confirm={"Delete #{@version.version_name}? API clients that send this name will get an error, and its plan access is deleted with it."}
            class="btn btn-error btn-outline btn-sm"
          >
            Delete version
          </button>
        </div>
      </div>

      <div :if={VersionAlias.locked?(@version)} id="version-locked" class="alert alert-info">
        This is the default version - every request without a version uses it and every
        plan can always use it. It cannot be changed or deleted, so clients that send {@version.version_name} keep working.
      </div>

      <div class="card bg-base-100 border border-base-300">
        <div class="card-body">
          <h2 class="card-title text-lg">Details</h2>
          <.form
            for={@details_form}
            id="version-details-form"
            phx-change="validate_details"
            phx-submit="save_details"
            class="grid md:grid-cols-2 gap-x-6"
          >
            <div>
              <.input
                field={@details_form[:version_num]}
                type="text"
                label="Version number"
                disabled={not (@editable? and MapSet.member?(@unlocked, "version_num"))}
              />
              <.unlock_toggle
                :if={@editable?}
                id="unlock-version-num"
                field="version_num"
                unlocked={MapSet.member?(@unlocked, "version_num")}
                label="Edit version number"
              />
              <div
                :if={MapSet.member?(@unlocked, "version_num")}
                id="version-num-warning"
                class="text-sm text-warning -mt-1 mb-2 space-y-1"
              >
                <p>
                  The number decides which data this version returns. Changing it changes
                  the underlying data of {@version.version_name}: every client that sends
                  the name starts getting different values, without changing their queries.
                </p>
                <p :if={@new_version_num} id="version-num-change-warning">
                  Saving moves {@version.version_name}, its plan access and its settings
                  from {@version.version_num} to {@new_version_num}. Requests for {@version.version_num} no longer get this plan access.
                </p>
              </div>
            </div>
            <div>
              <.input
                field={@details_form[:version_name]}
                type="text"
                label="Version name"
                disabled={not (@editable? and MapSet.member?(@unlocked, "version_name"))}
              />
              <.unlock_toggle
                :if={@editable?}
                id="unlock-version-name"
                field="version_name"
                unlocked={MapSet.member?(@unlocked, "version_name")}
                label="Edit version name"
              />
              <div
                :if={MapSet.member?(@unlocked, "version_name")}
                id="version-name-warning"
                class="text-sm text-warning -mt-1 mb-2 space-y-1"
              >
                <p>
                  Renaming breaks existing API calls: running code that sends {@version.version_name} gets a "not a known version name" error until it is changed to the new name. Requests by number ({@version.version_num}) are not affected.
                </p>
                <p :if={@new_version_name} id="version-name-change-warning">
                  Saving renames {@version.version_name} to {@new_version_name}.
                </p>
              </div>
            </div>
            <div>
              <.input
                field={@details_form[:exposed_in]}
                type="select"
                label="Exposed in"
                options={exposure_options()}
                disabled={not @editable?}
              />
              <p
                :if={@removed_by_exposure != []}
                id="exposure-removes-access"
                class="text-sm text-warning -mt-1 mb-2"
              >
                Saving removes the access of {Enum.map_join(
                  @removed_by_exposure,
                  ", ",
                  &"#{product_label(&1.product)} #{access_label(&1)}"
                )}.
              </p>
            </div>
            <.input
              field={@details_form[:description]}
              type="textarea"
              label="Description"
              outer_div_class="md:col-span-2"
              disabled={not @editable?}
            />
            <div
              :if={not default_version?(@version) and not experimental?(@version)}
              class="md:col-span-2"
            >
              <.input
                field={@details_form[:status]}
                type="select"
                label="Status"
                options={Sanbase.Metric.Registry.allowed_statuses()}
                disabled={not @editable?}
              />
              <p class="text-xs text-base-content/60 -mt-1 mb-2">
                Applies to every metric in the {@version.scope} scope. Released adds no
                limit; if the metric's own status is stricter, it wins.
              </p>
            </div>
            <div :if={not default_version?(@version)} class="md:col-span-2">
              <.input
                field={@details_form[:team_only]}
                type="checkbox"
                label="Team only"
                disabled={not @editable?}
              />
              <p class="text-xs text-base-content/60 -mt-1 mb-2">
                {team_only_help(@version, @plan_access_enforced?)}
              </p>
              <p
                :if={not is_nil(@new_team_only)}
                id="team-only-unsaved"
                class="text-sm text-warning -mt-1 mb-2"
              >
                {team_only_unsaved_note(@version)}
              </p>
            </div>
            <div :if={@editable?} class="md:col-span-2 flex justify-end">
              <button
                id="save-details"
                type="submit"
                class="btn btn-primary btn-sm"
                phx-disable-with="Saving..."
                data-confirm={save_confirmation(@version, @new_version_num, @new_version_name)}
              >
                Save details
              </button>
            </div>
          </.form>
        </div>
      </div>

      <div class="card bg-base-100 border border-base-300">
        <div class="card-body">
          <div class="flex flex-wrap items-center justify-between gap-2">
            <h2 class="card-title text-lg">Plan access</h2>
            <span :if={@access != @saved_access} id="unsaved-access" class="badge badge-warning">
              Unsaved changes
            </span>
          </div>

          <div :if={@team_only?} id="team-only-access" class="alert alert-info text-sm">
            {team_only_access_notice(@version, @status, @plan_access_enforced?)}
          </div>

          <div :if={experimental?(@version)} class="alert alert-info text-sm">
            Experimental versions are available only to users with alpha access.
            Plan access is not used for them.
          </div>

          <div
            :if={@duplicated_plans != []}
            id="duplicated-plans"
            class="alert alert-warning text-sm"
          >
            <span>
              {Enum.map_join(@duplicated_plans, "; ", fn d ->
                "#{product_label(d.product)} #{plan_label(d.plan, d.product)} has one row per billing interval (#{Enum.join(d.intervals, ", ")})"
              end)}. This page shows one entry per plan, so saving would merge them.
              Fix the rows in the database before editing here.
            </span>
          </div>

          <p :if={access_configurable?(@version)} class="text-sm text-base-content/70">
            Tick the plans that can use this version. A plan that is not ticked cannot use it.
            Custom plans count as the plan they are based on, and bundles count as Pro.
          </p>

          <.form
            for={%{}}
            as={:access}
            id="plan-access-form"
            phx-change="change_access"
            phx-submit="save_access"
          >
            <div class="grid xl:grid-cols-2 gap-6">
              <section
                :for={product <- @products}
                id={"access-#{product}"}
                class="rounded-box border border-base-300 p-4"
              >
                <h3 class="font-semibold">
                  {product_label(product)}
                  <span class="text-xs font-normal text-base-content/60">
                    ({product_description(product)})
                  </span>
                </h3>

                <%= if VersionAlias.exposed_in?(@version, product) do %>
                  <p
                    :if={access_configurable?(@version)}
                    id={"access-summary-#{product}"}
                    class="text-sm mt-1"
                  >
                    <span class="text-base-content/60">Who can use it:</span>
                    {summary(@access, product)}
                  </p>
                  <p
                    :if={product == "SANBASE" and access_configurable?(@version)}
                    class="text-xs text-base-content/60 mt-1"
                  >
                    SanAPI subscribers without a Sanbase plan count by their SanAPI plan:
                    SanAPI Pro as Pro, Essential as Basic, and the plans marked (SanAPI).
                  </p>
                  <table class="table table-sm mt-2">
                    <thead>
                      <tr>
                        <th>Plan</th>
                        <th class="text-center">Has access</th>
                        <th>Billing</th>
                        <th class="text-center">Trial users too</th>
                      </tr>
                    </thead>
                    <tbody>
                      <tr
                        :for={{plan, entry} <- grid_rows(@access, product)}
                        id={"access-#{product}-#{plan}"}
                        class={[
                          plan != "ANY" && covered_by_any?(@access, product) && "opacity-50"
                        ]}
                      >
                        <td>
                          <div class="font-medium">{plan_label(plan, product)}</div>
                          <div :if={plan == "ANY"} class="text-xs text-base-content/60">
                            Every plan, free users included
                          </div>
                        </td>
                        <td class="text-center">
                          <input
                            type="hidden"
                            name={field_name(product, plan, "enabled")}
                            value="false"
                            disabled={not @grid_editable?}
                          />
                          <input
                            id={field_id(product, plan, "enabled")}
                            type="checkbox"
                            name={field_name(product, plan, "enabled")}
                            value="true"
                            checked={entry.enabled}
                            disabled={not @grid_editable?}
                            class="toggle toggle-sm toggle-success"
                          />
                        </td>
                        <td>
                          <select
                            id={field_id(product, plan, "billing_interval")}
                            name={field_name(product, plan, "billing_interval")}
                            disabled={not @grid_editable? or not entry.enabled}
                            class="select select-sm select-bordered"
                          >
                            {Phoenix.HTML.Form.options_for_select(
                              interval_options(),
                              entry.billing_interval
                            )}
                          </select>
                        </td>
                        <td class="text-center">
                          <input
                            type="hidden"
                            name={field_name(product, plan, "accessible_if_trial")}
                            value="false"
                            disabled={not @grid_editable? or not entry.enabled}
                          />
                          <input
                            id={field_id(product, plan, "accessible_if_trial")}
                            type="checkbox"
                            name={field_name(product, plan, "accessible_if_trial")}
                            value="true"
                            checked={entry.accessible_if_trial}
                            disabled={not @grid_editable? or not entry.enabled}
                            class="checkbox checkbox-sm"
                          />
                        </td>
                      </tr>
                    </tbody>
                  </table>
                <% else %>
                  <p class="text-sm text-base-content/60 mt-2">
                    Not exposed in {product_label(product)}. Change "Exposed in" above to
                    configure its plans.
                  </p>
                <% end %>
              </section>
            </div>

            <div :if={@grid_editable?} class="mt-4 flex justify-end gap-2">
              <button
                id="discard-access"
                type="button"
                phx-click="discard_access"
                class="btn btn-ghost btn-sm"
                disabled={@access == @saved_access}
              >
                Discard changes
              </button>
              <button
                id="save-access"
                type="submit"
                class="btn btn-primary btn-sm"
                phx-disable-with="Saving..."
                disabled={@access == @saved_access}
              >
                Save plan access
              </button>
            </div>
          </.form>
        </div>
      </div>
    </div>
    """
  end
end

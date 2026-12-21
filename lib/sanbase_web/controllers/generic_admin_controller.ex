defmodule SanbaseWeb.GenericAdminController do
  @moduledoc """
  Phoenix controller that provides CRUD operations for GenericAdmin resources.

  All actions receive the resource name via the `?resource=` query parameter and
  look up the corresponding configuration from `SanbaseWeb.GenericAdmin.resource_module_map/1`.

  ## Actions

  | Action        | Verb   | Path                    | Description |
  |---------------|--------|-------------------------|-------------|
  | `home`        | GET    | `/admin/generic`        | Admin home page with navigation |
  | `index`       | GET    | `/admin/generic?resource=X` | Paginated listing |
  | `show`        | GET    | `/admin/generic/:id?resource=X` | Detail view with belongs_to/has_many |
  | `new`         | GET    | `/admin/generic/new?resource=X` | Render create form |
  | `create`      | POST   | `/admin/generic?resource=X` | Insert new record |
  | `edit`        | GET    | `/admin/generic/:id/edit?resource=X` | Render edit form |
  | `update`      | PATCH  | `/admin/generic/:id?resource=X` | Update existing record |
  | `delete`      | DELETE | `/admin/generic/:id?resource=X` | Delete record |
  | `search`      | GET    | `/admin/generic/search?resource=X&search[...]` | Filtered listing |
  | `show_action` | GET    | `/admin/generic/show_action?resource=X&id=Y&action=Z` | Read-only custom action (`:show` permission) |
  | `show_action` | POST   | `/admin/generic/show_action?resource=X&id=Y&action=Z` | Any custom action; required for mutating ones |

  ## Request lifecycle

  1. The `resource` param selects the config from `GenericAdmin.resource_module_map/1`
  2. `resource_params/4` computes fields, types, overrides, and belongs_to for the action
  3. The appropriate template is rendered with computed assigns
  4. On create/update, `save_and_redirect/8` handles insert/update, `after_filter`, and flash messages
  """
  use SanbaseWeb, :controller

  import Ecto.Query

  alias Sanbase.Repo
  alias SanbaseWeb.GenericAdmin

  # The permission a mutating action needs. create/update reuse the new/edit
  # permission — the form and the write it submits are one privilege.
  @action_permission %{new: :new, create: :new, edit: :edit, update: :edit, delete: :delete}

  plug(:require_action_allowed when action in [:new, :create, :edit, :update, :delete])
  plug(:require_csrf_token when action == :show_action)
  plug(:require_show_action_allowed when action == :show_action)

  # The resource's `:actions` list, already narrowed to what the caller's admin
  # role may do, decides which buttons render. The routes stay reachable
  # without them, so every mutating action re-checks it here — otherwise a
  # resource declaring `actions: []` is only read-only in the UI.
  defp require_action_allowed(%Plug.Conn{} = conn, _opts) do
    resource = conn.params["resource"] || ""
    action = Map.fetch!(@action_permission, action_name(conn))

    case resource_module_map(conn)[resource] do
      %{actions: actions} ->
        if action in actions, do: conn, else: forbid_action(conn, resource, action)

      _ ->
        forbid_action(conn, resource, action)
    end
  end

  # The admin scope skips CSRF protection (`SanbaseWeb.Plug.AdminPodOnly`), but
  # every mutating custom action goes through POST show_action, so check the token
  # here. The SameSite=Lax session cookie blocks only cross-site POSTs, not ones
  # from a same-site origin. The show page form sends the token.
  defp require_csrf_token(%Plug.Conn{method: "POST"} = conn, _opts) do
    conn
    |> put_private(:plug_skip_csrf_protection, false)
    |> Plug.CSRFProtection.call(Plug.CSRFProtection.init([]))
  end

  defp require_csrf_token(%Plug.Conn{} = conn, _opts), do: conn

  # Custom show-page actions can't live in `:actions`, which only ever holds
  # [:show, :new, :edit, :delete], so they come from `show_actions/0` instead.
  defp require_show_action_allowed(%Plug.Conn{} = conn, _opts) do
    resource = conn.params["resource"] || ""
    action = conn.params["action"] || ""

    case Map.fetch(declared_show_actions(conn, resource), action) do
      {:ok, {function, permission}} ->
        cond do
          not show_action_permitted?(conn, permission) ->
            forbid_action(conn, resource, function)

          # A mutating action over GET is a CSRF vector: the SameSite=Lax session
          # cookie is sent on a cross-site link click, and no CSRF token is checked
          # on GET. Only POST (CSRF-checked by `require_csrf_token/2`) may change data.
          conn.method != "POST" and not read_only_show_action?(permission) ->
            conn
            |> put_flash(:error, "#{function} changes data and must be submitted with POST.")
            |> redirect(to: ~p"/admin/generic/#{conn.params["id"] || ""}?resource=#{resource}")
            |> halt()

          true ->
            assign(conn, :show_action_function, function)
        end

      :error ->
        forbid_action(conn, resource, "run that action on")
    end
  end

  # `:show` actions only navigate (they redirect to a page with its own role
  # gate), so they may stay plain GET links.
  defp read_only_show_action?(:show), do: true
  defp read_only_show_action?(_permission), do: false

  # String-keyed, so an unknown param never reaches `String.to_existing_atom/1`.
  defp declared_show_actions(%Plug.Conn{} = conn, resource) do
    case resource_module_map(conn)[resource] do
      %{admin_module: admin_module} ->
        GenericAdmin.call_module_function_or_default(admin_module, :show_actions, [], %{})
        |> Map.new(fn {function, permission} ->
          {Atom.to_string(function), {function, permission}}
        end)

      _ ->
        %{}
    end
  end

  # `:show` means "anyone the /admin pipeline already let through".
  defp show_action_permitted?(%Plug.Conn{}, :show), do: true

  defp show_action_permitted?(%Plug.Conn{} = conn, permission) do
    Sanbase.Admin.Permissions.can?(permission,
      roles: conn.assigns[:current_user_role_names] || []
    )
  end

  defp forbid_action(%Plug.Conn{} = conn, resource, action) do
    # A Viewer is told how to get the Editor role. An Editor or Owner was refused
    # because the resource does not allow the action, which no role changes.
    message =
      if SanbaseWeb.AdminEditPermission.can_edit?(conn),
        do: "Not allowed to #{action} #{resource}.",
        else:
          "Not allowed to #{action} #{resource}. " <>
            SanbaseWeb.AdminEditPermission.denied_message(conn.assigns[:current_user])

    conn
    |> put_flash(:error, message)
    |> redirect(to: ~p"/admin/generic?resource=#{resource}")
    |> halt()
  end

  defp resource_module_map(%Plug.Conn{} = conn) do
    SanbaseWeb.GenericAdmin.resource_module_map(conn)
  end

  def all_routes(conn \\ nil) do
    sorted_routes = (resources_to_routes() ++ custom_routes()) |> Enum.sort()

    case conn do
      %{assigns: %{current_user: _user}} ->
        sorted_routes

      %{assigns: _} ->
        [{"Authenticate", ~p"/admin_auth/login"}] ++ sorted_routes

      _ ->
        sorted_routes
    end
  end

  def custom_routes do
    [
      {"Reports", ~p"/admin/reports"},
      {"Custom Plans", ~p"/admin/custom_plans"},
      {"Monitored Twitter Handles", ~p"/admin/monitored_twitter_handle_live"},
      {"Ecosystem Project Labels Suggestions", ~p"/forms/suggest_ecosystems"},
      {"User Forms", ~p"/forms"},
      {"Admin Forms", ~p"/admin/admin_forms"},
      {"Major Topics", ~p"/admin/major_topics"},
      {"Metric Registry", ~p"/admin/metric_registry"},
      {"Metric Versions", ~p"/admin/metric_versions"},
      {"Memory Stats", ~p"/admin/memory_stats"},
      {"AI Bot Review", ~p"/admin/ai_bot_review"},
      {"SES Events", ~p"/admin/ses_events"},
      {"User Roles", ~p"/admin/user_roles"},
      {"User Overview", ~p"/admin/user_overview"},
      {"User Rankings", ~p"/admin/user_rankings"},
      {"Invoice Archives", ~p"/admin/invoices"},
      {"Credit Payments", ~p"/admin/credit_payments"},
      {"Business Clients", ~p"/admin/business_clients"},
      {"Bundle Packages", ~p"/admin/bundle_packages"},
      {"Bundle Subscriptions", ~p"/admin/bundle_subscriptions"},
      {"Subscription Grants", ~p"/admin/subscription_grants"},
      {"Monitored Users", ~p"/admin/monitored_users"},
      {"Hyperliquid API Access", ~p"/admin/hyperliquid_api_access"},
      {"User Deletions", ~p"/admin/user_deletions"},
      {"Broadcast Notifications Overview", ~p"/admin/notifications/broadcast/overview"}
    ]
  end

  def resources_to_routes do
    SanbaseWeb.GenericAdmin.resources()
    |> Enum.map(fn resource ->
      resource_name =
        String.split(resource, [" ", "_", "-"])
        |> Enum.map(&String.capitalize/1)
        |> Enum.join(" ")

      {resource_name, ~p"/admin/generic?resource=#{resource}"}
    end)
  end

  def home(%Plug.Conn{} = conn, _params) do
    render(conn, "home.html")
  end

  def index(%Plug.Conn{} = conn, %{"resource" => "promo_trials"}) do
    Phoenix.Controller.redirect(conn, to: "/admin/promo_trials")
  end

  def index(%Plug.Conn{} = conn, %{"resource" => resource} = params) do
    case module_from_resource(conn, resource) do
      nil ->
        conn |> put_status(:not_found) |> render("error.html", message: "Unknown resource.")

      _module ->
        page = params["page"] || 0
        page_size = params["page_size"] || 10

        render(%Plug.Conn{} = conn, "index.html",
          table: resource_to_table_params(conn, resource, %{page: page, page_size: page_size})
        )
    end
  end

  def index(%Plug.Conn{} = conn, _) do
    render(conn, "error.html")
  end

  def new(%Plug.Conn{} = conn, %{"resource" => "promo_trials"}) do
    Phoenix.Controller.redirect(conn, to: "/admin/promo_trials/new")
  end

  def new(%Plug.Conn{} = conn, %{"resource" => resource} = params) do
    module = module_from_resource(conn, resource)
    changeset = module.changeset(struct(module), %{})

    args =
      %{
        changeset: changeset,
        data: %{},
        type: "new"
      }
      |> Map.merge(resource_params(conn, resource, :new, params))
      |> Keyword.new()

    render(conn, "resource_form.html", args)
  end

  def create(%Plug.Conn{} = conn, %{"resource" => resource} = params) do
    module = module_from_resource(conn, resource)
    admin_module = resource_module_map(conn)[resource][:admin_module]
    resource_params = resource_params(conn, resource, :new, params)

    field_type_map = resource_params.field_type_map

    changes = transform_changes(params[resource], field_type_map)

    changeset_function =
      if function_exported?(module, :create_changeset, 2), do: :create_changeset, else: :changeset

    changeset = apply(module, changeset_function, [struct(module), changes])

    save_and_redirect(conn, :create, changeset, %{}, changes, params, resource, admin_module)
  end

  def search(
        %Plug.Conn{} = conn,
        %{"resource" => resource, "search" => %{"filters" => filters}} = params
      ) do
    case module_from_resource(conn, resource) do
      nil ->
        conn |> put_status(:not_found) |> render("error.html", message: "Unknown resource.")

      module ->
        do_search(conn, resource, module, filters, params)
    end
  end

  defp do_search(%Plug.Conn{} = conn, resource, module, filters, params) do
    preloads = resource_module_map(conn)[resource][:preloads] || []
    page = to_integer(params["page"] || 0)
    page_size = to_integer(params["page_size"] || 10)

    query = build_query_with_filters(module, filters)

    sort_field = sort_field(module)
    query = order_by(query, [m], desc: field(m, ^sort_field))

    total_rows = Repo.aggregate(query, :count, :id)

    paginated_rows =
      query
      |> preload(^preloads)
      |> limit(^page_size)
      |> offset(^(page_size * page))
      |> Repo.all()

    render(conn, "index.html",
      table:
        resource_to_table_params(conn, resource, %{
          total_rows: total_rows,
          rows: paginated_rows,
          page: page,
          page_size: page_size,
          search: params["search"]
        })
    )
  end

  @doc """
  Exports all rows of a resource (respecting the active search filters) as a CSV
  download. Only available for resources that opt in with `csv_export: true` in
  their `resource/0` config — admin auth alone does not enable bulk export.
  """
  def export(%Plug.Conn{} = conn, %{"resource" => resource} = params) do
    resource_config = resource_module_map(conn)[resource]

    if resource_config && resource_config[:csv_export] do
      module = resource_config[:module]
      admin_module = resource_config[:admin_module]
      preloads = resource_config[:preloads] || []

      filters = get_in(params, ["search", "filters"])

      query =
        case filters do
          filters when is_map(filters) and map_size(filters) > 0 ->
            build_query_with_filters(module, filters)

          _ ->
            from(m in module)
        end

      sort_field = sort_field(module)

      rows =
        query
        |> order_by([m], desc: field(m, ^sort_field))
        |> preload(^preloads)
        |> Repo.all()
        |> Enum.map(
          &GenericAdmin.call_module_function_or_default(admin_module, :before_filter, [&1], &1)
        )

      %{fields: fields, funcs: funcs, field_type_map: field_type_map} =
        resource_params(conn, resource, :index)

      conn
      |> put_resp_content_type("text/csv")
      |> put_resp_header(
        "content-disposition",
        ~s(attachment; filename="#{resource}.csv")
      )
      |> send_resp(200, build_csv(rows, fields, funcs, field_type_map))
    else
      conn
      |> put_flash(:error, "CSV export is not enabled for #{resource}.")
      |> redirect(to: ~p"/admin/generic?resource=#{resource}")
    end
  end

  def show(%Plug.Conn{} = conn, %{"resource" => resource, "id" => id}) do
    case module_from_resource(conn, resource) do
      nil -> conn |> put_status(:not_found) |> render("error.html", message: "Unknown resource.")
      module -> do_show(conn, resource, module, id)
    end
  end

  defp do_show(%Plug.Conn{} = conn, resource, module, id) do
    resource_config = resource_module_map(conn)[resource]
    admin_module = resource_config[:admin_module]
    data = Repo.get(module, id) |> Repo.preload(resource_config[:preloads] || [])

    assocs =
      Enum.map([data], fn row ->
        {row.id, SanbaseWeb.GenericAdminController.LinkBuilder.build_link(module, row)}
      end)
      |> Map.new()

    data =
      GenericAdmin.call_module_function_or_default(admin_module, :before_filter, [data], data)

    has_many =
      GenericAdmin.call_module_function_or_default(admin_module, :has_many, [data], [])
      |> Enum.map(fn table ->
        singular =
          case resource_module_map(conn)[table.resource] do
            %{singular: singular} -> singular
            _ -> table.resource
          end

        Map.put_new(table, :singular, singular)
      end)

    args =
      %{
        data: data,
        assocs: assocs,
        belongs_to:
          GenericAdmin.call_module_function_or_default(admin_module, :belongs_to, [data], [])
          |> filter_belongs_to_actions(conn, resource),
        has_many: has_many
      }
      |> Map.merge(resource_params(conn, resource, :show))
      |> Keyword.new()

    render(conn, "show.html", args)
  end

  def edit(%Plug.Conn{} = conn, %{"resource" => resource, "id" => id} = params) do
    module = module_from_resource(conn, resource)
    admin_module = resource_module_map(conn)[resource][:admin_module]
    data = Repo.get(module, id)
    changeset = module.changeset(data, %{})

    data =
      GenericAdmin.call_module_function_or_default(admin_module, :before_filter, [data], data)

    args =
      %{
        changeset: changeset,
        data: data,
        type: "edit"
      }
      |> Map.merge(resource_params(conn, resource, :edit, params))
      |> Keyword.new()

    render(conn, "resource_form.html", args)
  end

  def update(%Plug.Conn{} = conn, %{"id" => id, "resource" => resource} = params) do
    module = module_from_resource(conn, resource)
    admin_module = resource_module_map(conn)[resource][:admin_module]
    resource_params = resource_params(conn, resource, :update, params)
    data = Repo.get(module, id)
    field_type_map = resource_params.field_type_map

    changes = transform_changes(params[resource], field_type_map)

    changeset_function =
      if function_exported?(module, :update_changeset, 2), do: :update_changeset, else: :changeset

    changeset = apply(module, changeset_function, [data, changes])

    save_and_redirect(conn, :update, changeset, data, changes, params, resource, admin_module)
  end

  def delete(%Plug.Conn{} = conn, %{"id" => id, "resource" => resource}) do
    resource_config = resource_module_map(conn)[resource]
    record = Repo.get(resource_config[:module], id)

    # A resource can replace the hard delete, e.g. to revoke and keep the row.
    resource_config[:admin_module]
    |> GenericAdmin.call_module_function_or_default(:delete_record, [record], nil)
    |> case do
      nil -> Repo.delete(record)
      result -> result
    end
    |> case do
      {:ok, record} ->
        {kind, message} =
          resource_config[:admin_module]
          |> GenericAdmin.call_module_function_or_default(:after_delete, [record], :ok)
          |> case do
            {:error, error} ->
              {:error, "#{resource} item deleted, but after_delete error: #{inspect(error)}"}

            _ ->
              {:info, "#{resource} item deleted successfully."}
          end

        conn
        |> put_flash(kind, message)
        |> redirect(to: ~p"/admin/generic?resource=#{resource}")

      {:error, changeset} ->
        conn
        |> put_flash(:error, "Error deleting #{resource}: #{inspect(changeset.errors)}")
        |> redirect(to: ~p"/admin/generic/#{id}?resource=#{resource}")
    end
  end

  # `require_show_action_allowed/2` resolved and authorized the function name.
  def show_action(%Plug.Conn{} = conn, %{"resource" => resource, "id" => id}) do
    admin_module = resource_module_map(conn)[resource][:admin_module]
    apply(admin_module, conn.assigns.show_action_function, [conn, %{resource: resource, id: id}])
  end

  # private

  # Cosmetic only — `require_show_action_allowed/2` is what enforces this.
  defp filter_belongs_to_actions(belongs_to, %Plug.Conn{} = conn, resource) do
    declared = declared_show_actions(conn, resource)

    # Each surviving action carries whether it is read-only, so the template can
    # render it as a GET link or as a CSRF-protected POST form.
    Enum.map(belongs_to, fn section ->
      Map.update(section, :actions, [], fn actions ->
        Enum.flat_map(actions, fn action ->
          case Map.fetch(declared, Atom.to_string(action)) do
            {:ok, {_function, permission}} ->
              if show_action_permitted?(conn, permission),
                do: [%{name: action, read_only?: read_only_show_action?(permission)}],
                else: []

            :error ->
              []
          end
        end)
      end)
    end)
  end

  defp save_and_redirect(
         conn,
         operation,
         changeset,
         data,
         changes,
         params,
         resource,
         admin_module
       ) do
    repo_fn = if operation == :create, do: &Repo.insert/1, else: &Repo.update/1
    action_label = if operation == :create, do: "created", else: "updated"

    case repo_fn.(changeset) do
      {:ok, response_resource} ->
        GenericAdmin.call_module_function_or_default(
          admin_module,
          :after_filter,
          [response_resource, changeset, changes],
          :ok
        )
        |> case do
          {:error, error} ->
            conn
            |> put_flash(
              :error,
              "#{resource} #{action_label}, but after_filter error: #{inspect(error)}"
            )
            |> redirect(to: ~p"/admin/generic/#{response_resource}?resource=#{resource}")

          _ ->
            conn
            |> put_flash(:info, "#{resource} #{action_label} successfully.")
            |> redirect(to: ~p"/admin/generic/#{response_resource}?resource=#{resource}")
        end

      {:error, %Ecto.Changeset{} = changeset} ->
        type = if operation == :create, do: "new", else: "edit"

        args =
          %{
            changeset: changeset,
            data: data,
            type: type
          }
          |> Map.merge(resource_params(conn, resource, operation, params))
          |> Keyword.new()

        render(conn, "resource_form.html", args)
    end
  end

  defp transform_changes(changes, field_type_map) do
    Enum.map(changes, fn {field, value} ->
      case Map.get(field_type_map, String.to_existing_atom(field)) do
        type when type in [:map, {:array, :string}] ->
          {field, decode_json(value)}

        :boolean_nullable ->
          {field, decode_tristate_boolean(value)}

        _ ->
          {field, value}
      end
    end)
    |> Enum.into(%{})
  end

  defp decode_tristate_boolean(""), do: nil
  defp decode_tristate_boolean("true"), do: true
  defp decode_tristate_boolean("false"), do: false
  defp decode_tristate_boolean(value), do: value

  defp decode_json(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} -> decoded
      {:error, _} -> value
    end
  end

  defp decode_json(value), do: value

  defp module_from_resource(%Plug.Conn{} = conn, resource) when is_binary(resource),
    do: resource_module_map(conn)[resource][:module]

  defp resource_to_table_params(%Plug.Conn{} = conn, resource, params) when is_binary(resource) do
    resource_config = resource_module_map(conn)[resource]
    module = resource_config[:module]
    admin_module = resource_config[:admin_module]
    preloads = resource_config[:preloads] || []
    rows = params[:rows]
    page = to_integer(params[:page])
    page_size = to_integer(params[:page_size])

    total_count =
      case rows do
        nil -> Repo.aggregate(module, :count, :id)
        _ -> params[:total_rows]
      end

    action = if rows == nil, do: :index, else: :search

    fetched_rows = maybe_fetch_rows(rows, module, preloads, page, page_size)

    fetched_rows =
      Enum.map(
        fetched_rows,
        &GenericAdmin.call_module_function_or_default(admin_module, :before_filter, [&1], &1)
      )

    assocs =
      Enum.map(fetched_rows, fn row ->
        {row.id, SanbaseWeb.GenericAdminController.LinkBuilder.build_link(module, row)}
      end)
      |> Map.new()

    %{
      rows: fetched_rows,
      rows_count: total_count,
      current_page: page,
      page_size: page_size,
      action: action,
      assocs: assocs,
      search: params[:search]
    }
    |> Map.merge(resource_params(conn, resource, action))
  end

  defp maybe_fetch_rows(rows, module, preloads, page, page_size) do
    offset = page * page_size

    case rows do
      nil ->
        sort_field = sort_field(module)

        Repo.all(
          from(m in module,
            order_by: [desc: field(m, ^sort_field)],
            preload: ^preloads,
            limit: ^page_size,
            offset: ^offset
          )
        )

      _ ->
        rows
    end
  end

  defp resource_params(%Plug.Conn{} = conn, resource, action, params \\ %{}) do
    resource_config = resource_module_map(conn)[resource]
    resource_name = String.capitalize(resource)
    module = resource_config[:module]

    fields_override = resource_config[:fields_override] || %{}
    field_type_map = field_type_map(module, fields_override)
    extra_fields = Map.keys(fields_override)
    funcs = field_key_map(fields_override, :value_modifier)
    collections = field_key_map(fields_override, :collection)
    belongs_to_fields = resource_config[:belongs_to_fields] || %{}
    belongs_to_fields = transform_belongs_to(belongs_to_fields, params)

    fields = determine_fields(action, resource_config, module, extra_fields)

    form_config = resource_config[:form] || %{}
    form_layout = normalize_form_layout(params["layout"], form_config)

    %{
      resource: resource,
      resource_name: resource_name,
      singular: resource_config[:singular] || resource,
      csv_export: resource_config[:csv_export] || false,
      fields: fields,
      funcs: funcs,
      actions: resource_config[:actions],
      field_type_map: field_type_map,
      search_fields: fields(module, extra_fields),
      collections: collections,
      belongs_to_fields: belongs_to_fields,
      custom_index_actions: resource_config[:custom_index_actions],
      form_layout: form_layout,
      form_label_width: Map.get(form_config, :label_width, "12rem"),
      form_input_max_width: Map.get(form_config, :input_max_width),
      fields_override: fields_override
    }
  end

  defp normalize_form_layout("vertical", _form_config), do: :vertical
  defp normalize_form_layout("compact", _form_config), do: :compact

  defp normalize_form_layout(_, form_config) do
    case Map.get(form_config, :layout, :compact) do
      layout when layout in [:compact, :vertical] -> layout
      _ -> :compact
    end
  end

  defp determine_fields(action, resource_config, module, extra_fields) do
    case action do
      action when action in [:index, :search] ->
        determine_index_fields(resource_config, module, extra_fields)

      :show ->
        fields(module, extra_fields)

      action when action in [:new, :create] ->
        resource_config[:new_fields] || []

      action when action in [:edit, :update] ->
        resource_config[:edit_fields] || []

      _ ->
        fields(module, extra_fields)
    end
  end

  defp determine_index_fields(resource_config, module, extra_fields) do
    case resource_config[:index_fields] do
      nil -> fields(module, extra_fields)
      :all -> fields(module, extra_fields)
      fields when is_list(fields) -> fields
    end
  end

  defp field_key_map(fields_override, key) do
    fields_override
    |> Map.filter(fn {_field, data} -> Map.has_key?(data, key) end)
    |> Enum.map(fn {field, data} -> {field, Map.get(data, key)} end)
    |> Enum.into(%{})
  end

  defp fields(module, extra_fields \\ []) do
    (module.__schema__(:fields) ++ extra_fields) |> Enum.uniq()
  end

  defp field_type_map(module, fields_override) do
    field_type_map = field_type_map(module) |> tag_nullable_booleans(module)

    fields_override =
      fields_override
      |> Enum.filter(fn {_field, data} -> Map.has_key?(data, :type) end)
      |> Enum.map(fn {field, data} -> {field, data.type} end)
      |> Enum.into(%{})

    Map.merge(field_type_map, fields_override)
  end

  defp field_type_map(module) do
    fields(module)
    |> Enum.map(&{&1, module.__schema__(:type, &1)})
    |> Enum.into(%{})
  end

  defp tag_nullable_booleans(field_type_map, module) do
    nullable = nullable_columns(module)

    Map.new(field_type_map, fn
      {field, :boolean} = pair ->
        column = to_string(module.__schema__(:field_source, field) || field)
        if Map.get(nullable, column, false), do: {field, :boolean_nullable}, else: pair

      pair ->
        pair
    end)
  end

  defp nullable_columns(module) do
    key = {__MODULE__, :nullable_columns, module}

    case :persistent_term.get(key, :undefined) do
      :undefined ->
        case fetch_nullable_columns(module) do
          {:ok, result} ->
            :persistent_term.put(key, result)
            result

          :error ->
            %{}
        end

      value ->
        value
    end
  end

  defp fetch_nullable_columns(module) do
    table = module.__schema__(:source)
    schema = module.__schema__(:prefix) || "public"

    query =
      "SELECT column_name, is_nullable FROM information_schema.columns " <>
        "WHERE table_schema = $1 AND table_name = $2"

    case Sanbase.Repo.query(query, [schema, table]) do
      {:ok, %{rows: rows}} ->
        {:ok, Map.new(rows, fn [col, nullable] -> {col, nullable == "YES"} end)}

      {:error, _} ->
        :error
    end
  end

  defp transform_belongs_to(belongs_to_fields, params) do
    Enum.map(belongs_to_fields, fn
      {field, %{query: query, transform: transform} = metadata} ->
        if params["linked_resource"] && params["linked_resource_id"] &&
             params["linked_resource"] == to_string(field) do
          query = query |> where([p], p.id == ^params["linked_resource_id"])
          data = Repo.all(query) |> transform.()
          {field, %{data: data, type: :select}}
        else
          {field,
           %{
             type: :live_select,
             resource: metadata[:resource],
             search_fields: metadata[:search_fields]
           }}
        end

      {field, metadata} ->
        {field,
         %{
           type: :live_select,
           resource: metadata[:resource],
           search_fields: metadata[:search_fields]
         }}
    end)
    |> Enum.into(%{})
  end

  defp build_field_condition(field, value, module) do
    field = String.to_existing_atom(field)
    value = String.trim(value)
    field_type = module.__schema__(:type, field)

    # Get the source field definition from the schema
    field_source = module.__schema__(:field_source, field)
    table = module.__schema__(:source)

    # Query to get the column type from PostgreSQL's information schema
    [data_type, _udt_name] =
      Sanbase.Repo.query!(
        """
        SELECT data_type, udt_name
        FROM information_schema.columns
        WHERE table_name = $1 AND column_name = $2
        """,
        [table, to_string(field_source || field)]
      )
      |> Map.get(:rows)
      |> List.first()

    cond do
      # Check if it's a custom enum type
      # Oban jobs' state return :string ecto type but underneath is a custom enum type
      data_type == "USER-DEFINED" ->
        dynamic([m], field(m, ^field) == ^value)

      field_type == :string ->
        value = "%" <> value <> "%"
        dynamic([m], ilike(field(m, ^field), ^value))

      true ->
        # A value that cannot be cast to the field type (e.g. a slug for an
        # id field) cannot match any row.
        case Ecto.Type.cast(field_type, value) do
          {:ok, _} -> dynamic([m], field(m, ^field) == ^value)
          _ -> dynamic(false)
        end
    end
  end

  # Builds an Ecto query that applies the search filters (map keyed by index,
  # each value a %{"field" => ..., "value" => ...}). Shared by `search` and `export`.
  defp build_query_with_filters(module, filters) do
    base_query = from(m in module)

    # Convert map of filters to list and sort by keys to maintain order
    filters_list =
      filters
      |> Map.to_list()
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(&elem(&1, 1))

    Enum.reduce(filters_list, base_query, fn %{"field" => field, "value" => value}, query ->
      condition = build_field_condition(field, value, module)
      where(query, ^condition)
    end)
  end

  defp build_csv(rows, fields, funcs, field_type_map) do
    header = Enum.map(fields, &to_string/1)

    data_rows =
      Enum.map(rows, fn row ->
        Enum.map(fields, &csv_cell_value(row, &1, funcs, field_type_map))
      end)

    NimbleCSV.RFC4180.dump_to_iodata([header | data_rows])
  end

  defp csv_cell_value(row, field, funcs, field_type_map) do
    value = if funcs[field], do: funcs[field].(row), else: Map.get(row, field)
    format_csv_value(value, Map.get(field_type_map, field))
  end

  # Mirrors the on-screen value resolution but produces plain text for CSV:
  # value_modifier output that is HTML (e.g. a resource link) is stripped to its
  # text content, lists are joined, and maps are JSON-encoded.
  defp format_csv_value(value, type) do
    cond do
      match?({:safe, _}, value) ->
        value |> Phoenix.HTML.safe_to_string() |> strip_html()

      is_nil(value) ->
        ""

      is_list(value) ->
        Enum.map_join(value, ", ", &to_string/1)

      is_map(value) and not is_struct(value) ->
        Jason.encode!(value)

      type == :map ->
        if is_binary(value), do: value, else: Jason.encode!(value)

      true ->
        to_string(value)
    end
  end

  defp strip_html(string) do
    string
    |> String.replace(~r/<[^>]*>/, "")
    |> String.trim()
  end

  defp sort_field(module) do
    fields = fields(module)

    cond do
      :id in fields -> :id
      :inserted_at in fields -> :inserted_at
      true -> raise("Ecto schema module #{module} does not have :id or :inserted_at fields")
    end
  end

  defp to_integer(value) do
    case value do
      nil -> nil
      value when is_integer(value) -> value
      value when is_binary(value) -> String.to_integer(value)
    end
  end
end

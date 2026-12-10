defmodule Sanbase.Accounts.Role do
  use Ecto.Schema

  import Ecto.Changeset
  import Ecto.Query

  @san_team_role_id 1
  @san_family_role_id 2
  @san_moderator_role_id 3

  @registry_viewer_role_id 4
  @registry_change_suggester_role_id 5
  @registry_change_approver_role_id 6
  @registry_deployer_role_id 7
  @registry_owner_role_id 8

  @admin_panel_viewer_role_id 9
  @admin_panel_editor_role_id 10
  @admin_panel_owner_role_id 11

  @mcp_knowledge_access_role_id 12
  @mcp_dev_access_role_id 13

  @trial_granter_role_id 14

  # Every role, with the ids and names the migrations insert. A new role goes
  # both here and in its migration.
  @roles [
    {@san_team_role_id, "Santiment Team Member"},
    {@san_family_role_id, "Santiment Family Member"},
    {@san_moderator_role_id, "Santiment Moderator"},
    {@registry_viewer_role_id, "Metric Registry Viewer"},
    {@registry_change_suggester_role_id, "Metric Registry Change Suggester"},
    {@registry_change_approver_role_id, "Metric Registry Change Approver"},
    {@registry_deployer_role_id, "Metric Registry Deployer"},
    {@registry_owner_role_id, "Metric Registry Owner"},
    {@admin_panel_viewer_role_id, "Admin Panel Viewer"},
    {@admin_panel_editor_role_id, "Admin Panel Editor"},
    {@admin_panel_owner_role_id, "Admin Panel Owner"},
    {@mcp_knowledge_access_role_id, "Knowledge MCP User"},
    {@mcp_dev_access_role_id, "Dev MCP User"},
    {@trial_granter_role_id, "Trial Granter"}
  ]

  schema "roles" do
    field(:name, :string)
  end

  def changeset(%__MODULE__{} = role, attrs \\ %{}) do
    role
    |> cast(attrs, [:name])
  end

  @doc ~s"""
  All roles, with the ids and names the migrations insert. The test database is
  loaded from structure.sql, which has no rows, so the test seeds insert these.
  """
  @spec all() :: [%__MODULE__{}]
  def all(), do: for({id, name} <- @roles, do: %__MODULE__{id: id, name: name})

  def san_team_role_id(), do: @san_team_role_id
  def san_family_role_id(), do: @san_family_role_id
  def san_moderator_role_id(), do: @san_moderator_role_id

  def san_family_ids(), do: get_role_ids(@san_family_role_id)
  def san_team_ids(), do: get_role_ids(@san_team_role_id)
  def san_moderator_ids(), do: get_role_ids(@san_moderator_role_id)

  def admin_panel_viewer_role_id(), do: @admin_panel_viewer_role_id
  def admin_panel_editor_role_id(), do: @admin_panel_editor_role_id
  def admin_panel_owner_role_id(), do: @admin_panel_owner_role_id

  def mcp_knowledge_access_role_id(), do: @mcp_knowledge_access_role_id
  def mcp_dev_access_role_id(), do: @mcp_dev_access_role_id

  def trial_granter_role_id(), do: @trial_granter_role_id

  def metric_registry_viewer_role_id(), do: @registry_viewer_role_id
  def metric_registry_change_suggester_role_id(), do: @registry_change_suggester_role_id
  def metric_registry_change_approver_role_id(), do: @registry_change_approver_role_id
  def metric_registry_deployer_role_id(), do: @registry_deployer_role_id
  def metric_registry_owner_role_id(), do: @registry_owner_role_id

  @spec user_has_role?(non_neg_integer() | nil, non_neg_integer()) :: boolean()
  def user_has_role?(user_id, role_id) when is_integer(user_id) do
    from(ur in Sanbase.Accounts.UserRole,
      where: ur.user_id == ^user_id and ur.role_id == ^role_id
    )
    |> Sanbase.Repo.exists?()
  end

  def user_has_role?(_user_id, _role_id), do: false

  def by_names(names) do
    from(
      r in __MODULE__,
      where: r.name in ^names
    )
    |> Sanbase.Repo.all()
  end

  @doc ~s"""
  Return a map from user id to the list of role names that user has
  """
  @spec role_names_by_user_ids(list(non_neg_integer())) :: %{non_neg_integer() => [String.t()]}
  def role_names_by_user_ids(user_ids) do
    from(
      ur in Sanbase.Accounts.UserRole,
      join: r in assoc(ur, :role),
      where: ur.user_id in ^user_ids,
      select: {ur.user_id, r.name}
    )
    |> Sanbase.Repo.all()
    |> Enum.group_by(fn {user_id, _} -> user_id end, fn {_, name} -> name end)
  end

  # Private functions

  defp get_role_ids(role_id) do
    from(
      ur in Sanbase.Accounts.UserRole,
      where: ur.role_id == ^role_id,
      select: ur.user_id
    )
    |> Sanbase.Repo.all()
  end
end

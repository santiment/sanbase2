defmodule Sanbase.Repo.Migrations.AddTrialGranterRole do
  use Ecto.Migration

  # Lets a team member grant, extend and cancel free trials, in the admin panel and with
  # the knowledge MCP's `grant_trial` tool, without the much broader Admin Panel Editor
  # role.
  def up() do
    execute("""
    INSERT INTO roles (id, name) VALUES (14, 'Trial Granter')
    ON CONFLICT (id) DO NOTHING
    """)
  end

  def down() do
    execute("DELETE FROM user_roles WHERE role_id = 14")
    execute("DELETE FROM roles WHERE id = 14")
  end
end

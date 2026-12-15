defmodule Sanbase.Repo.Migrations.AddProtocolVersionToMcpToolInvocations do
  use Ecto.Migration

  def change() do
    alter table(:mcp_tool_invocations) do
      add(:protocol_version, :string, size: 16)
    end
  end
end

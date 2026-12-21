defmodule Sanbase.Repo.Migrations.CreateHyperliquidApiAllowedUsers do
  use Ecto.Migration

  # The users allowed to use the Hyperliquid liquidation API. The admin panel manages them.
  def change do
    create table(:hyperliquid_api_allowed_users) do
      add(:user_id, references(:users, on_delete: :delete_all), null: false)
      add(:granted_by_id, references(:users, on_delete: :nilify_all))
      add(:note, :text)

      timestamps()
    end

    create(unique_index(:hyperliquid_api_allowed_users, [:user_id]))
  end
end

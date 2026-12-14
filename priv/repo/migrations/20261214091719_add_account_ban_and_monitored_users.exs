defmodule Sanbase.Repo.Migrations.AddAccountBanAndMonitoredUsers do
  use Ecto.Migration

  def change do
    # A total ban: checked on every authenticated request from the user row that
    # authentication already loads, so it costs no extra query.
    alter table(:users) do
      add(:is_banned, :boolean, null: false, default: false)
      add(:banned_at, :utc_datetime)
      add(:banned_reason, :text)
    end

    # Accounts the team keeps an eye on, with the evidence for it.
    create table(:monitored_users) do
      add(:user_id, references(:users, on_delete: :delete_all), null: false)
      add(:status, :string, null: false, default: "watching")
      add(:reason, :text, null: false)
      add(:evidence, :text)
      add(:added_by_id, references(:users, on_delete: :nilify_all))
      add(:banned_by_id, references(:users, on_delete: :nilify_all))
      add(:banned_at, :utc_datetime)
      add(:ban_summary, :text)

      timestamps()
    end

    create(unique_index(:monitored_users, [:user_id]))
    create(index(:monitored_users, [:status]))
  end
end

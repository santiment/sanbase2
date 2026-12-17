defmodule Sanbase.Repo.Migrations.CreateUserDeletions do
  use Ecto.Migration

  def change do
    # The record of an account deletion. It outlives the user, so `user_id` is not
    # a foreign key, and it holds no personal data.
    create table(:user_deletions) do
      add(:user_id, :bigint, null: false)
      add(:requested_by_id, references(:users, on_delete: :nilify_all))
      add(:status, :string, null: false)
      add(:steps, :map, null: false, default: %{})
      add(:stripe_customer_ids, {:array, :string}, null: false, default: [])
      add(:completed_at, :utc_datetime)

      timestamps(type: :utc_datetime)
    end

    create(unique_index(:user_deletions, [:user_id]))
    create(index(:user_deletions, [:stripe_customer_ids], using: :gin))
  end
end

defmodule Sanbase.Repo.Migrations.AddGrantedByToPromoTrials do
  use Ecto.Migration

  # Who granted a promo trial and through which tool. Both stay NULL for the trials
  # granted before they were recorded.
  def change() do
    alter table(:promo_trials) do
      add(:granted_by_id, references(:users, on_delete: :nilify_all))
      add(:source, :string)
    end

    create(index(:promo_trials, [:granted_by_id]))
  end
end

defmodule Sanbase.Repo.Migrations.AddGrantAsActiveToPromoTrials do
  use Ecto.Migration

  def change do
    alter table(:promo_trials) do
      add(:grant_as_active, :boolean, null: false, default: false)
    end
  end
end

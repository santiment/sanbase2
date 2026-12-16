defmodule Sanbase.Repo.Migrations.CreateActivityMatrixAssets do
  use Ecto.Migration

  def change() do
    create table(:activity_matrix_assets, primary_key: false) do
      add(:date, :date, null: false, primary_key: true)
      add(:slug, :string, null: false, primary_key: true)
      add(:ticker, :string)
      add(:market_cap_rank, :integer)
      add(:market_cap_usd, :float)
      add(:price_change_1d, :float)
      add(:price_change_7d, :float)
      add(:price_change_30d, :float)
      add(:price_change_90d, :float)
      add(:daily_price_changes, {:array, :float})
      add(:metrics_available, :integer, null: false)
      add(:overall_rank, :float)
      add(:ranks, :map, null: false)
      add(:values, :map, null: false)
      add(:levels, :map, null: false)

      timestamps()
    end
  end
end

defmodule Sanbase.Repo.Migrations.AddStatusToMetricVersionAliases do
  use Ecto.Migration

  # alpha/beta/released. Released adds no limit: the metric's own status applies.
  def change() do
    alter table(:metric_version_aliases) do
      add(:status, :string, null: false, default: "released")
    end
  end
end

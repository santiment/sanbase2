defmodule Sanbase.Repo.Migrations.AddTeamOnlyToMetricVersionAliases do
  use Ecto.Migration

  # A team-only version can be used and seen only by @santiment.net users (who still
  # need the plan access). Every existing version stays as it is.
  def change() do
    alter table(:metric_version_aliases) do
      add(:team_only, :boolean, null: false, default: false)
    end
  end
end

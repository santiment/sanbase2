defmodule Sanbase.Repo.Migrations.AddStatusCheckToMetricVersionAliases do
  use Ecto.Migration

  def change() do
    create(
      constraint(:metric_version_aliases, :metric_version_aliases_status_check,
        check: "status IN ('alpha', 'beta', 'released')"
      )
    )
  end
end

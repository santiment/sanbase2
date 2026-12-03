defmodule Sanbase.Repo.Migrations.PopulateMetricRegistry do
  use Ecto.Migration

  # Used to populate the registry from the removed JSON files; see mix metric_registry.load.
  def up(), do: :ok

  def down(), do: :ok
end

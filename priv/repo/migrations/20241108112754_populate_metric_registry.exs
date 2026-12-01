defmodule Sanbase.Repo.Migrations.PopulateMetricRegistry do
  use Ecto.Migration

  # This migration used to populate the metric registry from the metric JSON files.
  # The files are gone: the registry lives in the DB and a local database is filled
  # from the committed dump with `mix metric_registry.load`.
  def up(), do: :ok

  def down(), do: :ok
end

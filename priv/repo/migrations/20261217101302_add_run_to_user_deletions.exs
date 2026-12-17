defmodule Sanbase.Repo.Migrations.AddRunToUserDeletions do
  @moduledoc """
  Counts the runs of a deletion. A run writes only while the counter is still its own,
  so a run that was taken over cannot overwrite the one that took over.
  """
  use Ecto.Migration

  def change do
    alter table(:user_deletions) do
      add(:run, :integer, null: false, default: 0)
    end
  end
end

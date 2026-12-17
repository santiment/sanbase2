defmodule Sanbase.Repo.Migrations.AddPendingFilesToUserDeletions do
  @moduledoc """
  The S3 keys of the user's files that S3 refused to delete during the deletion. They
  are deleted later, see `Sanbase.Accounts.Deletion.delete_pending_files/0`.
  """
  use Ecto.Migration

  def change do
    alter table(:user_deletions) do
      add(:pending_files, {:array, :text}, null: false, default: [])
    end
  end
end

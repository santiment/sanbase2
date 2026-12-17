defmodule Sanbase.Accounts.Deletion.UserDeletion do
  @moduledoc """
  The record of one account deletion and of how far each of its steps got.

  It stays after the user is gone, as the evidence that the data was deleted. It must
  not hold personal data: only ids, and step details without names or emails.

  `steps` maps a step key (see `Sanbase.Accounts.Deletion.Steps`) to a map with:
    - `"status"` - one of:
      - `"running"`
      - `"done"`
      - `"failed"`
      - `"skipped"` - not done on purpose, because this is not production
      - `"deferred"` - left for later, see `pending_files`
      - `"confirmed"` - an admin confirmed they deleted the data by hand
    - `"outcome"` - for a `"done"` step, `"deleted"` or `"nothing_found"`
    - `"detail"` - what happened, for the admin
    - `"finished_at"` - ISO 8601 datetime
  A step that has not started is not in the map.

  `pending_files` holds the S3 keys of the user's files that S3 refused to delete. The
  deletion goes on without them and `Sanbase.Accounts.Deletion.delete_pending_files/0`
  deletes them later. A file name can be chosen by the user, so the list is emptied as
  soon as the files are gone.
  """
  use Ecto.Schema

  import Ecto.Changeset
  import Ecto.Query, only: [from: 2]

  alias Sanbase.Accounts.User
  alias Sanbase.Repo

  @statuses ~w(running needs_attention completed)
  @settled ~w(done skipped confirmed deferred)

  schema "user_deletions" do
    # Not a belongs_to: the user does not exist once the deletion is completed
    field(:user_id, :integer)
    belongs_to(:requested_by, User)
    field(:status, :string)
    field(:steps, :map, default: %{})
    field(:stripe_customer_ids, {:array, :string}, default: [])
    field(:pending_files, {:array, :string}, default: [])
    field(:completed_at, :utc_datetime)
    # Increased by every run, which writes only while it is still its own
    field(:run, :integer, default: 0)

    timestamps(type: :utc_datetime)
  end

  def changeset(%__MODULE__{} = deletion, attrs) do
    deletion
    |> cast(attrs, [:status, :steps, :stripe_customer_ids, :pending_files, :completed_at])
    |> validate_required([:status])
    |> validate_inclusion(:status, @statuses)
    |> unique_constraint(:user_id)
  end

  @doc """
  Saves the changes only while the deletion is still in the run that `deletion` was
  read in. A run that was taken over, as it looked dead, must not overwrite the newer
  one. Moves `updated_at`, which shows that the run is alive.
  """
  @spec update_in_own_run(%__MODULE__{}, map()) :: {:ok, %__MODULE__{}} | {:error, :taken_over}
  def update_in_own_run(%__MODULE__{} = deletion, attrs) do
    changeset = changeset(deletion, attrs)
    if not changeset.valid?, do: raise(Ecto.InvalidChangesetError, changeset: changeset)

    now = DateTime.utc_now() |> DateTime.truncate(:second)
    set = changeset.changes |> Map.put(:updated_at, now) |> Map.to_list()

    from(d in __MODULE__, where: d.id == ^deletion.id and d.run == ^deletion.run, select: d)
    |> Repo.update_all(set: set)
    |> case do
      {1, [saved]} -> {:ok, %{saved | requested_by: deletion.requested_by}}
      {0, _} -> {:error, :taken_over}
    end
  end

  @doc "The status of a step, `\"pending\"` when it has not started."
  def step_status(%__MODULE__{steps: steps}, key),
    do: get_in(steps, [to_string(key), "status"]) || "pending"

  def step_detail(%__MODULE__{steps: steps}, key), do: get_in(steps, [to_string(key), "detail"])

  @doc "For a done step, whether it deleted something: `\"deleted\"` or `\"nothing_found\"`."
  def step_outcome(%__MODULE__{steps: steps}, key),
    do: get_in(steps, [to_string(key), "outcome"])

  @doc "Whether nothing is left to do for the step."
  def settled?(%__MODULE__{} = deletion, key), do: step_status(deletion, key) in @settled

  @doc "The steps map with the step set to the status, for `changeset/2`."
  def put_step(%__MODULE__{steps: steps}, key, status, detail \\ nil, outcome \\ nil) do
    finished_at = if status != "running", do: DateTime.utc_now() |> DateTime.to_iso8601()

    Map.put(steps, to_string(key), %{
      "status" => status,
      "outcome" => outcome && to_string(outcome),
      "detail" => detail,
      "finished_at" => finished_at
    })
  end
end

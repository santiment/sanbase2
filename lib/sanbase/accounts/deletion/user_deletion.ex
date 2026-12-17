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
      - `"confirmed"` - an admin confirmed they deleted the data by hand
    - `"outcome"` - for a `"done"` step, `"deleted"` or `"nothing_found"`
    - `"detail"` - what happened, for the admin
    - `"finished_at"` - ISO 8601 datetime
  A step that has not started is not in the map.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias Sanbase.Accounts.User

  @statuses ~w(running needs_attention completed)
  @settled ~w(done skipped confirmed)

  schema "user_deletions" do
    # Not a belongs_to: the user does not exist once the deletion is completed
    field(:user_id, :integer)
    belongs_to(:requested_by, User)
    field(:status, :string)
    field(:steps, :map, default: %{})
    field(:stripe_customer_ids, {:array, :string}, default: [])
    field(:completed_at, :utc_datetime)

    timestamps(type: :utc_datetime)
  end

  def changeset(%__MODULE__{} = deletion, attrs) do
    deletion
    |> cast(attrs, [:status, :steps, :stripe_customer_ids, :completed_at])
    |> validate_required([:status])
    |> validate_inclusion(:status, @statuses)
    |> unique_constraint(:user_id)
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

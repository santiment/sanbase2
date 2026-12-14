defmodule Sanbase.Accounts.Ban.MonitoredUser do
  @moduledoc ~s"""
  An account the team keeps an eye on, with the reason and the evidence for it.

  `status` is `"watching"` until the account is banned through
  `Sanbase.Accounts.Ban.ban/3`, then `"banned"`. Unbanning moves it back to
  `"watching"` and keeps the evidence.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias Sanbase.Accounts.User

  @statuses ~w(watching banned)

  schema "monitored_users" do
    belongs_to(:user, User)
    field(:status, :string, default: "watching")
    field(:reason, :string)
    field(:evidence, :string)
    belongs_to(:added_by, User)
    belongs_to(:banned_by, User)
    field(:banned_at, :utc_datetime)
    field(:ban_summary, :string)

    timestamps()
  end

  @doc "Changeset for the fields an admin types: the reason and the evidence."
  def notes_changeset(%__MODULE__{} = monitored_user, attrs) do
    monitored_user
    |> cast(attrs, [:reason, :evidence])
    |> update_change(:reason, &(&1 && String.trim(&1)))
    |> validate_required([:reason])
    |> validate_length(:reason, max: 1_000)
    |> validate_length(:evidence, max: 50_000)
  end

  @doc false
  def status_changeset(%__MODULE__{} = monitored_user, attrs) do
    monitored_user
    |> cast(attrs, [:status, :banned_by_id, :banned_at, :ban_summary])
    |> validate_inclusion(:status, @statuses)
  end
end

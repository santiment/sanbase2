defmodule Sanbase.Hyperliquid.ApiAccess.AllowedUser do
  @moduledoc ~s"""
  A user allowed to use the Hyperliquid liquidation API. See `Sanbase.Hyperliquid.ApiAccess`.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias Sanbase.Accounts.User

  schema "hyperliquid_api_allowed_users" do
    belongs_to(:user, User)
    # Who granted the access. Nil once that admin's account is deleted.
    belongs_to(:granted_by, User)
    field(:note, :string)

    timestamps()
  end

  @doc false
  def changeset(%__MODULE__{} = allowed_user, attrs) do
    allowed_user
    |> cast(attrs, [:note])
    |> validate_length(:note, max: 1000)
    |> foreign_key_constraint(:user_id)
    |> unique_constraint(:user_id, message: "already has access")
  end
end

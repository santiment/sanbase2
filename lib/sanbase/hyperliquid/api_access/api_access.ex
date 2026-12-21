defmodule Sanbase.Hyperliquid.ApiAccess do
  @moduledoc ~s"""
  Who may use the Hyperliquid liquidation API.

  The queries in `queries/0` are allowed only to the users in the allow list. The list is
  managed in the admin panel at /admin/hyperliquid_api_access, and checked on every request
  by `SanbaseWeb.Graphql.Middlewares.HyperliquidApiAccess`, so a grant or a revoke applies
  to the next request.
  """

  import Ecto.Query

  alias Sanbase.Accounts.User
  alias Sanbase.Hyperliquid.ApiAccess.AllowedUser
  alias Sanbase.Repo

  @queries [
    "getHyperliquidLiquidationHeatmap",
    "getHyperliquidLiquidationHeatmapWithPositions",
    "getHyperliquidLiquidationsTimeseries",
    "getHyperliquidLiquidations"
  ]

  @doc "The GraphQL queries the allow list controls, as named in the API calls log."
  @spec queries() :: [String.t()]
  def queries(), do: @queries

  @spec allowed?(non_neg_integer()) :: boolean()
  def allowed?(user_id) when is_integer(user_id) do
    Repo.exists?(from(a in AllowedUser, where: a.user_id == ^user_id))
  end

  @doc "Allow `user_id` to use the API. `granted_by` is the admin who does it."
  @spec grant(non_neg_integer(), User.t(), String.t() | nil) ::
          {:ok, AllowedUser.t()} | {:error, Ecto.Changeset.t()}
  def grant(user_id, %User{} = granted_by, note \\ nil) when is_integer(user_id) do
    %AllowedUser{user_id: user_id, granted_by_id: granted_by.id}
    |> AllowedUser.changeset(%{note: note})
    |> Repo.insert()
  end

  @doc "Take the access away. Revoking a user who has no access is not an error."
  @spec revoke(non_neg_integer()) :: :ok
  def revoke(user_id) when is_integer(user_id) do
    from(a in AllowedUser, where: a.user_id == ^user_id) |> Repo.delete_all()
    :ok
  end

  @doc "Every allowed user with their user and the admin who granted the access, newest first."
  @spec list() :: [AllowedUser.t()]
  def list() do
    from(a in AllowedUser,
      order_by: [desc: a.inserted_at, desc: a.id],
      preload: [:user, :granted_by]
    )
    |> Repo.all()
  end

  @doc ~s"""
  Find a user by id or email, as typed in the admin panel. The email match ignores case.
  """
  @spec find_user(String.t()) :: {:ok, User.t()} | {:error, String.t()}
  def find_user(id_or_email) when is_binary(id_or_email) do
    value = String.trim(id_or_email)

    user =
      case Integer.parse(value) do
        {id, ""} ->
          Repo.get(User, id)

        _ ->
          Repo.one(
            from(u in User, where: fragment("lower(?)", u.email) == ^String.downcase(value))
          )
      end

    case user do
      %User{} -> {:ok, user}
      nil -> {:error, "No user with id or email #{inspect(value)}."}
    end
  end

  @doc "The users with these ids, as `%{id => user}`. Ids of deleted users are left out."
  @spec users_by_ids([non_neg_integer()]) :: %{non_neg_integer() => User.t()}
  def users_by_ids([]), do: %{}

  def users_by_ids(user_ids) do
    from(u in User, where: u.id in ^user_ids) |> Repo.all() |> Map.new(&{&1.id, &1})
  end

  @doc "How many API keys that are not revoked each of these users has, as `%{user_id => count}`."
  @spec apikeys_count([non_neg_integer()]) :: %{non_neg_integer() => non_neg_integer()}
  def apikeys_count([]), do: %{}

  def apikeys_count(user_ids) do
    from(t in Sanbase.Accounts.UserApikeyToken,
      where: t.user_id in ^user_ids and is_nil(t.revoked_at),
      group_by: t.user_id,
      select: {t.user_id, count(t.id)}
    )
    |> Repo.all()
    |> Map.new()
  end
end

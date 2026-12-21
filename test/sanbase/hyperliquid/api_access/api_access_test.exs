defmodule Sanbase.Hyperliquid.ApiAccessTest do
  use Sanbase.DataCase, async: true

  import Sanbase.Factory

  alias Sanbase.Accounts.Apikey
  alias Sanbase.Hyperliquid.ApiAccess
  alias Sanbase.Hyperliquid.ApiAccess.AllowedUser
  alias Sanbase.Repo

  setup do
    %{user: insert(:user, email: "Trader@Example.com"), admin: insert(:user)}
  end

  test "grant, list and revoke", %{user: user, admin: admin} do
    refute ApiAccess.allowed?(user.id)

    assert {:ok, %AllowedUser{}} = ApiAccess.grant(user.id, admin, "asked on Discord")
    assert ApiAccess.allowed?(user.id)

    assert [%AllowedUser{note: "asked on Discord"} = allowed] = ApiAccess.list()
    assert allowed.user.id == user.id
    assert allowed.granted_by.id == admin.id

    assert :ok = ApiAccess.revoke(user.id)
    refute ApiAccess.allowed?(user.id)
    assert ApiAccess.list() == []

    # Revoking again is not an error
    assert :ok = ApiAccess.revoke(user.id)
  end

  test "a user is granted only once", %{user: user, admin: admin} do
    assert {:ok, _} = ApiAccess.grant(user.id, admin)
    assert {:error, changeset} = ApiAccess.grant(user.id, admin)
    assert %{user_id: ["already has access"]} = errors_on(changeset)
  end

  test "a user that does not exist cannot be granted", %{admin: admin} do
    assert {:error, changeset} = ApiAccess.grant(-1, admin)
    assert %{user_id: [_]} = errors_on(changeset)
  end

  test "the access goes away with the user, and stays when the admin is deleted", context do
    %{user: user, admin: admin} = context
    other = insert(:user)

    {:ok, _} = ApiAccess.grant(user.id, admin)
    {:ok, _} = ApiAccess.grant(other.id, admin)

    Repo.delete!(user)
    Repo.delete!(admin)

    assert [%AllowedUser{granted_by: nil} = allowed] = ApiAccess.list()
    assert allowed.user_id == other.id
  end

  test "find a user by id or email", %{user: user} do
    assert {:ok, %{id: id}} = ApiAccess.find_user(" #{user.id} ")
    assert id == user.id

    assert {:ok, %{id: ^id}} = ApiAccess.find_user("trader@example.COM")
    assert {:error, message} = ApiAccess.find_user("nobody@example.com")
    assert message =~ "No user"
    assert {:error, _} = ApiAccess.find_user("-1")
  end

  test "count the API keys that are not revoked", %{user: user, admin: admin} do
    {:ok, _} = Apikey.generate_apikey(user)
    {:ok, revoked} = Apikey.generate_apikey(user)
    :ok = Apikey.revoke_apikey(user, revoked)

    assert ApiAccess.apikeys_count([user.id, admin.id]) == %{user.id => 1}
  end
end

defmodule Sanbase.Accounts.ApiKeyTest do
  use Sanbase.DataCase, async: true

  alias Sanbase.Accounts.{
    User,
    Apikey
  }

  setup do
    {:ok, user} = User.find_or_insert_by(:email, "as819asdnmaso1011@santiment.net")

    %{user: user}
  end

  test "masking apikey" do
    apikey = String.duplicate("x", 16) <> "_" <> String.duplicate("y", 16)
    masked_apikey = Apikey.mask_apikey(apikey)
    assert masked_apikey == "xxxxxx*************************yy"
  end

  test "an apikey shorter than 8 characters is rejected without crashing" do
    assert Apikey.mask_apikey("ab_cd") == "ab_cd"
    assert {:error, "Apikey 'ab_cd' is not valid"} = Apikey.apikey_to_user("ab_cd")
  end

  test "get user by apikey", %{user: user} do
    {:ok, apikey} = Apikey.generate_apikey(user)
    {:ok, retrieved_user} = Apikey.apikey_to_user(apikey)
    assert user.id == retrieved_user.id
  end

  test "cannot create more than N api keys", %{user: user} do
    # Create 10 apikeys
    limit = Sanbase.Accounts.UserApikeyToken.api_keys_per_user_limit()

    for _ <- 1..limit do
      assert {:ok, _} = Apikey.generate_apikey(user)
    end

    # Try to create the 11th and expect an error
    assert {:error, error} = Apikey.generate_apikey(user)
    assert error =~ "Cannot create more than #{limit} API keys"
  end

  test "revoking keeps the token row and the key stops working", %{user: user} do
    {:ok, apikey} = Apikey.generate_apikey(user)
    {:ok, {token, _}} = Sanbase.Accounts.Hmac.split_apikey(apikey)

    assert :ok = Apikey.revoke_apikey(user, apikey)

    row = Sanbase.Repo.get_by(Sanbase.Accounts.UserApikeyToken, token: token)
    assert %DateTime{} = row.revoked_at
    assert {:error, _} = Apikey.apikey_to_user(apikey)
    assert {:ok, []} = Apikey.apikeys_list(user)
    assert {:error, _} = Apikey.revoke_apikey(user, apikey)
  end

  test "revoking a row that another request already revoked keeps the first revoked_at",
       %{user: user} do
    import Ecto.Query

    {:ok, apikey} = Apikey.generate_apikey(user)
    {:ok, {token, _}} = Sanbase.Accounts.Hmac.split_apikey(apikey)

    # Loaded before the other request revokes it, so it still has revoked_at: nil
    stale_row = Sanbase.Repo.get_by(Sanbase.Accounts.UserApikeyToken, token: token)
    first_revoked_at = ~U[2026-01-01 00:00:00Z]

    from(t in Sanbase.Accounts.UserApikeyToken, where: t.id == ^stale_row.id)
    |> Sanbase.Repo.update_all(set: [revoked_at: first_revoked_at])

    assert {:ok, row} = Sanbase.Accounts.UserApikeyToken.revoke(stale_row)
    assert row.revoked_at == first_revoked_at

    assert Sanbase.Repo.get(Sanbase.Accounts.UserApikeyToken, stale_row.id).revoked_at ==
             first_revoked_at
  end

  test "revoked keys do not count towards the limit", %{user: user} do
    limit = Sanbase.Accounts.UserApikeyToken.api_keys_per_user_limit()

    for _ <- 1..limit do
      {:ok, apikey} = Apikey.generate_apikey(user)
      :ok = Apikey.revoke_apikey(user, apikey)
    end

    assert {:ok, _} = Apikey.generate_apikey(user)
  end

  # Will find th token in the db but will fail at the hmac part
  test "fail when apikey second part is invalid", %{user: user} do
    {:ok, apikey} = Apikey.generate_apikey(user)
    apikey = apikey <> "s"
    {:error, error} = Apikey.apikey_to_user(apikey)
    assert error =~ "Apikey '#{Apikey.mask_apikey(apikey)}' is not valid"
  end

  # Won't find the token in the db
  test "fail when the apikey first part is invalid", %{user: user} do
    {:ok, apikey} = Apikey.generate_apikey(user)
    apikey = "s" <> apikey
    {:error, error} = Apikey.apikey_to_user(apikey)
    assert error =~ "Apikey '#{Apikey.mask_apikey(apikey)}' is not valid"
  end

  # Splitting the apikey will fail
  test "fail when the apikey cannot be split properly" do
    apikey = "notproperlyformatedapikey"
    {:error, error} = Apikey.apikey_to_user("notproperlyformatedapikey")

    assert error =~
             "Apikey '#{apikey}' is malformed - it must have two string parts separated by underscore"
  end

  test "revoke apikey", %{user: user} do
    # Create and test the apikey
    {:ok, apikey} = Apikey.generate_apikey(user)
    {:ok, retrieved_user} = Apikey.apikey_to_user(apikey)
    assert user.id == retrieved_user.id

    # Revoke the apikey and expect it to be non valid
    :ok = Apikey.revoke_apikey(user, apikey)

    assert {:error, "Apikey '#{Apikey.mask_apikey(apikey)}' is not valid"} ==
             Apikey.apikey_to_user(apikey)
  end

  test "get list of apikeys", %{user: user} do
    {:ok, apikey1} = Apikey.generate_apikey(user)
    {:ok, apikey2} = Apikey.generate_apikey(user)

    assert {:ok, [apikey1, apikey2]} == Apikey.apikeys_list(user)
  end

  test "get list of apikeys when there are none", %{user: user} do
    assert {:ok, []} == Apikey.apikeys_list(user)
  end
end

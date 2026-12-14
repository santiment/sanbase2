defmodule SanbaseWeb.Graphql.BannedUserTest do
  use SanbaseWeb.ConnCase, async: false

  import Sanbase.Factory
  import Ecto.Query, only: [from: 2]

  alias Sanbase.Accounts.Ban
  alias Sanbase.Accounts.User
  alias Sanbase.Repo

  @query ~s|{"query": "{ currentUser { id } }"}|

  setup do
    user = insert(:user)
    {:ok, apikey} = Sanbase.Accounts.Apikey.generate_apikey(user)
    {:ok, tokens} = SanbaseWeb.Guardian.get_jwt_tokens(user)

    # Banned after the credentials exist, as it happens for a real account.
    {1, _} =
      Repo.update_all(from(u in User, where: u.id == ^user.id),
        set: [is_banned: true, banned_reason: "test"]
      )

    %{user: user, apikey: apikey, tokens: tokens}
  end

  test "a request with an existing session is refused", %{tokens: tokens} do
    body =
      build_conn()
      |> Plug.Test.init_test_session(tokens)
      |> put_req_header("content-type", "application/json")
      |> post("/graphql", @query)
      |> response(403)

    assert body =~ Ban.suspended_message()
  end

  test "a request with an apikey is refused", %{apikey: apikey} do
    body =
      build_conn()
      |> put_req_header("authorization", "Apikey " <> apikey)
      |> put_req_header("content-type", "application/json")
      |> post("/graphql", @query)
      |> response(403)

    assert body =~ Ban.suspended_message()
  end

  test "no new login tokens are issued", %{user: user} do
    user = Repo.get!(User, user.id)
    assert {:error, message} = SanbaseWeb.Guardian.get_jwt_tokens(user)
    assert message == Ban.suspended_message()
  end

  test "an MCP request with an apikey is refused with 403", %{apikey: apikey} do
    conn =
      build_conn(:post, "/mcp", %{"method" => "tools/call"})
      |> put_req_header("authorization", "Apikey " <> apikey)
      |> Sanbase.MCP.AuthPlug.call([])

    assert conn.halted
    assert conn.status == 403
    assert conn.resp_body =~ Ban.suspended_message()
  end

  test "an unbanned user gets through again", %{user: user, apikey: apikey} do
    {1, _} =
      Repo.update_all(from(u in User, where: u.id == ^user.id),
        set: [is_banned: false]
      )

    build_conn()
    |> put_req_header("authorization", "Apikey " <> apikey)
    |> put_req_header("content-type", "application/json")
    |> post("/graphql", @query)
    |> json_response(200)
  end
end

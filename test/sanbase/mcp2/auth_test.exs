defmodule Sanbase.MCP2.AuthTest do
  @moduledoc "Signing in to `/mcp2` with OAuth and API keys, the way MCP clients do it."
  use SanbaseWeb.ConnCase, async: false

  import Sanbase.Factory
  import Sanbase.MCP2.TestHelpers

  alias Sanbase.MCP2.Instructions
  alias Sanbase.MCP2.Server
  alias Sanbase.TestHelpers

  @moduletag capture_log: true
  @redirect_uri "https://claude.ai/api/mcp/auth_callback"

  defp bearer(user, scope), do: "Bearer " <> TestHelpers.setup_mcp_oauth_client(user, scope)

  test "every request without valid credentials starts the sign-in" do
    for method <- ["initialize", "server/discover", "tools/list", "tools/call"],
        authorization <- [nil, "Bearer wrong", "Apikey wrong"] do
      conn = post_rpc(method, %{"name" => "search_metrics"}, authorization)
      assert conn.status == 401
      assert [challenge] = get_resp_header(conn, "www-authenticate")
      assert challenge =~ ~r{resource_metadata="[^"]+/.well-known/oauth-protected-resource/mcp2"$}
    end
  end

  test "the metadata names this server and asks for no scope", %{conn: conn} do
    metadata =
      conn |> get("/.well-known/oauth-protected-resource/mcp2") |> json_response(200)

    assert String.ends_with?(metadata["resource"], "/mcp2")
    assert [_] = metadata["authorization_servers"]
    refute Map.has_key?(metadata, "scopes_supported")
  end

  test "register, sign in, get a token and call a tool", %{conn: conn} do
    user = insert(:user, email: "team@santiment.net")

    client_id =
      conn
      |> post("/oauth/register", %{
        "redirect_uris" => [@redirect_uri],
        "client_name" => "Claude",
        "grant_types" => ["authorization_code", "refresh_token"],
        "token_endpoint_auth_method" => "none"
      })
      |> json_response(201)
      |> Map.fetch!("client_id")

    verifier = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    query =
      URI.encode_query(%{
        "response_type" => "code",
        "client_id" => client_id,
        "redirect_uri" => @redirect_uri,
        "state" => "state",
        "code_challenge" => Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false),
        "code_challenge_method" => "S256",
        "resource" => "http://localhost:4000/mcp2"
      })

    {:ok, tokens} = SanbaseWeb.Guardian.get_jwt_tokens(user)

    location =
      build_conn()
      |> init_test_session(tokens)
      |> post("/oauth/authorize?" <> query, %{"decision" => "approve"})
      |> redirected_to(302)

    %{"code" => code} = URI.decode_query(URI.parse(location).query)

    token =
      build_conn()
      |> post("/oauth/token", %{
        "grant_type" => "authorization_code",
        "code" => code,
        "redirect_uri" => @redirect_uri,
        "client_id" => client_id,
        "code_verifier" => verifier
      })
      |> json_response(200)
      |> Map.fetch!("access_token")

    assert {:ok, _} = call_tool("search_metrics", %{}, "Bearer #{token}")
  end

  test "OAuth tokens with any scope and API keys in every form" do
    user = insert(:user, email: "team@santiment.net")
    {:ok, apikey} = Sanbase.Accounts.Apikey.generate_apikey(user)

    for authorization <- [
          bearer(user, ""),
          bearer(user, "mcp"),
          "Apikey #{apikey}",
          "Bearer Apikey #{apikey}",
          "Bearer #{apikey}"
        ] do
      assert {:ok, _} = call_tool("search_metrics", %{}, authorization)
    end
  end

  test "other accounts are told why and where to go, and are not sent to sign in again" do
    conn = post_rpc("initialize", %{}, bearer(insert(:user, email: "user@example.com"), "mcp"))

    assert conn.status == 403
    assert get_resp_header(conn, "www-authenticate") == []
    assert %{"error_description" => message} = Jason.decode!(conn.resp_body)
    assert message =~ "only to Santiment team members"
    assert message =~ "https://api.santiment.net/mcp"
  end

  describe "instructions" do
    test "are sent when a client connects" do
      auth = authorization(insert(:user, email: "team@santiment.net"))

      params = %{
        "protocolVersion" => "2025-06-18",
        "capabilities" => %{},
        "clientInfo" => %{"name" => "test", "version" => "1"}
      }

      conn =
        build_conn()
        |> put_req_header("content-type", "application/json")
        |> put_req_header("accept", "application/json")
        |> put_req_header("authorization", auth)
        |> post(
          "/mcp2",
          Jason.encode!(%{jsonrpc: "2.0", id: 1, method: "initialize", params: params})
        )

      assert json_response(conn, 200)["result"]["instructions"] == Instructions.text()
    end

    test "name the categories of the catalog" do
      for category <- ["Market", "On-chain", "On-chain Labels", "Social", "Development"] do
        assert Instructions.text() =~ "- #{category}: "
      end
    end

    test "fit in Claude Code and name every tool, and no other" do
      text = Instructions.text()
      assert String.length(text) <= 4096

      tools = Enum.map(Server.__components__(:tool), & &1.name)

      named =
        ~r/\b(?:search|describe|fetch|screen|get|show|check|explain)_[a-z_]+/
        |> Regex.scan(text)
        |> List.flatten()
        |> Enum.uniq()

      assert Enum.sort(named) == Enum.sort(tools)
    end
  end
end

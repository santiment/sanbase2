defmodule SanbaseWeb.Graphql.MCPAuthTest do
  use SanbaseWeb.ConnCase, async: false

  import Sanbase.Factory
  import Sanbase.TestHelpers, only: [try_few_times: 2, wait_for_mcp_initialization: 0]

  @moduletag capture_log: true

  setup do
    user = insert(:user)

    # Create an OAuth client and access token for Bearer authentication
    {:ok, oauth_client} =
      %Boruta.Ecto.Client{}
      |> Boruta.Ecto.Client.create_changeset(%{
        redirect_uris: ["http://localhost:4000/callback"]
      })
      |> Sanbase.Repo.insert()

    {:ok, token} =
      %Boruta.Ecto.Token{}
      |> Boruta.Ecto.Token.changeset(%{
        client_id: oauth_client.id,
        sub: to_string(user.id),
        scope: "",
        access_token_ttl: oauth_client.access_token_ttl
      })
      |> Sanbase.Repo.insert()

    # Generate an API key for the same user
    {:ok, apikey} = Sanbase.Accounts.Apikey.generate_apikey(user)

    on_exit(fn ->
      if pid = Process.whereis(Sanbase.MCP.Client) do
        try do
          GenServer.stop(pid, :normal, 1000)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    %{user: user, bearer_token: token.value, apikey: apikey}
  end

  test "OAuth authentication", context do
    port = Sanbase.Utils.Config.module_get(SanbaseWeb.Endpoint, [:http, :port])

    {:ok, client} =
      Sanbase.MCP.Client.start_link(
        transport:
          {:streamable_http,
           [
             base_url: "http://localhost:#{port}",
             headers: %{
               "authorization" => "Bearer #{context.bearer_token}",
               "content-type" => "application/json",
               "host" => "localhost:#{port}"
             }
           ]},
        client_info: %{"name" => "SanbaseTestMCPClient", "version" => "1.0.0"},
        capabilities: %{"tools" => %{}},
        protocol_version: "2025-03-26"
      )

    assert client |> Process.alive?() == true
    wait_for_mcp_initialization()

    assert Sanbase.MCP.Client |> Process.whereis() |> Process.alive?() == true

    registry_name = Anubis.Server.Registry.registry_name(Sanbase.MCP.Server)
    assert registry_name |> Process.whereis() |> Process.alive?() == true

    assert {:ok,
            %Anubis.MCP.Response{
              result: %{
                "content" => [
                  %{
                    "text" => json,
                    "type" => "text"
                  }
                ],
                "isError" => false
              },
              id: "req_" <> _,
              method: "tools/call",
              is_error: false
            }} =
             try_few_times(fn -> Sanbase.MCP.Client.call_tool("check_authentication", %{}) end,
               attempts: 3,
               sleep: 250
             )

    assert {:ok,
            %{
              "id" => id,
              "email" => email,
              "auth_method" => "oauth",
              "apikey" => nil,
              "subscriptions" => _subscriptions
            }} = Jason.decode(json)

    assert id == context.user.id
    assert email == context.user.email
  end

  test "API key authentication with Apikey scheme", context do
    port = Sanbase.Utils.Config.module_get(SanbaseWeb.Endpoint, [:http, :port])

    {:ok, client} =
      Sanbase.MCP.Client.start_link(
        transport:
          {:streamable_http,
           [
             base_url: "http://localhost:#{port}",
             headers: %{
               "authorization" => "Apikey #{context.apikey}",
               "content-type" => "application/json",
               "host" => "localhost:#{port}"
             }
           ]},
        client_info: %{"name" => "SanbaseTestMCPClient", "version" => "1.0.0"},
        capabilities: %{"tools" => %{}},
        protocol_version: "2025-03-26"
      )

    assert client |> Process.alive?() == true
    wait_for_mcp_initialization()

    assert {:ok,
            %Anubis.MCP.Response{
              result: %{
                "content" => [
                  %{
                    "text" => json,
                    "type" => "text"
                  }
                ],
                "isError" => false
              },
              id: "req_" <> _,
              method: "tools/call",
              is_error: false
            }} =
             try_few_times(fn -> Sanbase.MCP.Client.call_tool("check_authentication", %{}) end,
               attempts: 3,
               sleep: 250
             )

    assert {:ok,
            %{
              "id" => id,
              "email" => email,
              "auth_method" => "apikey",
              "apikey" => obfuscated_apikey,
              "subscriptions" => _subscriptions
            }} = Jason.decode(json)

    assert id == context.user.id
    assert email == context.user.email
    # Obfuscated apikey preserves first 3 and last 3 chars
    assert String.slice(obfuscated_apikey, 0, 3) == String.slice(context.apikey, 0, 3)
    assert String.slice(obfuscated_apikey, -3, 3) == String.slice(context.apikey, -3, 3)
    assert String.contains?(obfuscated_apikey, "***")
  end

  test "API key authentication with Bearer Apikey scheme", context do
    port = Sanbase.Utils.Config.module_get(SanbaseWeb.Endpoint, [:http, :port])

    {:ok, client} =
      Sanbase.MCP.Client.start_link(
        transport:
          {:streamable_http,
           [
             base_url: "http://localhost:#{port}",
             headers: %{
               "authorization" => "Bearer Apikey #{context.apikey}",
               "content-type" => "application/json",
               "host" => "localhost:#{port}"
             }
           ]},
        client_info: %{"name" => "SanbaseTestMCPClient", "version" => "1.0.0"},
        capabilities: %{"tools" => %{}},
        protocol_version: "2025-03-26"
      )

    assert client |> Process.alive?() == true
    wait_for_mcp_initialization()

    assert {:ok,
            %Anubis.MCP.Response{
              result: %{
                "content" => [
                  %{
                    "text" => json,
                    "type" => "text"
                  }
                ],
                "isError" => false
              },
              id: "req_" <> _,
              method: "tools/call",
              is_error: false
            }} =
             try_few_times(fn -> Sanbase.MCP.Client.call_tool("check_authentication", %{}) end,
               attempts: 3,
               sleep: 250
             )

    assert {:ok,
            %{
              "id" => id,
              "auth_method" => "apikey"
            }} = Jason.decode(json)

    assert id == context.user.id
  end

  test "API key authentication with Bearer scheme", context do
    port = Sanbase.Utils.Config.module_get(SanbaseWeb.Endpoint, [:http, :port])

    {:ok, client} =
      Sanbase.MCP.Client.start_link(
        transport:
          {:streamable_http,
           [
             base_url: "http://localhost:#{port}",
             headers: %{
               "authorization" => "Bearer #{context.apikey}",
               "content-type" => "application/json",
               "host" => "localhost:#{port}"
             }
           ]},
        client_info: %{"name" => "SanbaseTestMCPClient", "version" => "1.0.0"},
        capabilities: %{"tools" => %{}},
        protocol_version: "2025-03-26"
      )

    assert client |> Process.alive?() == true
    wait_for_mcp_initialization()

    assert {:ok,
            %Anubis.MCP.Response{
              result: %{
                "content" => [
                  %{
                    "text" => json,
                    "type" => "text"
                  }
                ],
                "isError" => false
              },
              id: "req_" <> _,
              method: "tools/call",
              is_error: false
            }} =
             try_few_times(fn -> Sanbase.MCP.Client.call_tool("check_authentication", %{}) end,
               attempts: 3,
               sleep: 250
             )

    assert {:ok,
            %{
              "id" => id,
              "auth_method" => "apikey",
              "apikey" => obfuscated_apikey
            }} = Jason.decode(json)

    assert id == context.user.id
    assert String.slice(obfuscated_apikey, 0, 3) == String.slice(context.apikey, 0, 3)
    assert String.slice(obfuscated_apikey, -3, 3) == String.slice(context.apikey, -3, 3)
  end

  test "unauthenticated - initialize and list methods are public, tools/call is rejected",
       _context do
    port = Sanbase.Utils.Config.module_get(SanbaseWeb.Endpoint, [:http, :port])

    {:ok, client} =
      Sanbase.MCP.Client.start_link(
        transport:
          {:streamable_http,
           [
             base_url: "http://localhost:#{port}",
             headers: %{
               "content-type" => "application/json",
               "host" => "localhost:#{port}"
             }
           ]},
        client_info: %{"name" => "SanbaseTestMCPClient", "version" => "1.0.0"},
        capabilities: %{"tools" => %{}},
        protocol_version: "2025-03-26"
      )

    # The handshake succeeds without credentials so directory probes can
    # introspect the tool surface
    assert Process.alive?(client)
    wait_for_mcp_initialization()

    assert {:ok, %Anubis.MCP.Response{result: %{"tools" => tools}}} =
             try_few_times(fn -> Anubis.Client.list_tools(Sanbase.MCP.Client) end,
               attempts: 3,
               sleep: 250
             )

    assert is_list(tools)
    assert length(tools) > 0
    assert Enum.all?(tools, fn tool -> is_binary(tool["name"]) end)

    # Prompt and resource introspection is public as well
    assert {:ok, %Anubis.MCP.Response{result: %{"prompts" => prompts}}} =
             Anubis.Client.list_prompts(Sanbase.MCP.Client)

    assert is_list(prompts)

    assert {:ok, %Anubis.MCP.Response{result: %{"resources" => resources}}} =
             Anubis.Client.list_resources(Sanbase.MCP.Client)

    assert is_list(resources)

    # Data-returning methods are still rejected with 401 at the HTTP layer
    assert {:error,
            %Anubis.MCP.Error{
              reason: :send_failure,
              data: %{
                original_reason:
                  {:authorization_required, %Anubis.Client.Authorization.Challenge{status: 401}}
              }
            }} = Sanbase.MCP.Client.call_tool("check_authentication", %{})
  end

  test "unauthenticated - direct tools/call POST returns 401 with www-authenticate", %{
    conn: conn
  } do
    body =
      Jason.encode!(%{
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: %{name: "check_authentication", arguments: %{}}
      })

    conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> post("/mcp", body)

    assert conn.status == 401
    assert [www_authenticate] = get_resp_header(conn, "www-authenticate")
    assert www_authenticate =~ "resource_metadata"
  end

  test "unauthenticated - batch mixing public and private methods returns 401", %{conn: conn} do
    body =
      Jason.encode!([
        %{jsonrpc: "2.0", id: 1, method: "tools/list"},
        %{
          jsonrpc: "2.0",
          id: 2,
          method: "tools/call",
          params: %{name: "check_authentication", arguments: %{}}
        }
      ])

    conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> post("/mcp", body)

    assert conn.status == 401
  end

  test "unauthenticated - invalid bearer token returns 401", _context do
    port = Sanbase.Utils.Config.module_get(SanbaseWeb.Endpoint, [:http, :port])

    start_mcp_client!(
      transport:
        {:streamable_http,
         [
           base_url: "http://localhost:#{port}",
           headers: %{
             "authorization" => "Bearer invalid_token_value",
             "content-type" => "application/json",
             "host" => "localhost:#{port}"
           }
         ]},
      client_info: %{"name" => "SanbaseTestMCPClient", "version" => "1.0.0"},
      capabilities: %{"tools" => %{}},
      protocol_version: "2025-03-26"
    )

    # The 401 prevents initialization. The client stays up (so the caller can
    # run the OAuth flow from the challenge) and reports why it is not ready.
    assert {:error,
            %Anubis.MCP.Error{
              data: %{
                original_reason:
                  {:authorization_required, %Anubis.Client.Authorization.Challenge{status: 401}}
              }
            }} = Anubis.Client.await_ready(Sanbase.MCP.Client)
  end

  test "unauthenticated - invalid apikey returns 401", _context do
    port = Sanbase.Utils.Config.module_get(SanbaseWeb.Endpoint, [:http, :port])

    start_mcp_client!(
      transport:
        {:streamable_http,
         [
           base_url: "http://localhost:#{port}",
           headers: %{
             "authorization" => "Apikey invalid_apikey_value",
             "content-type" => "application/json",
             "host" => "localhost:#{port}"
           }
         ]},
      client_info: %{"name" => "SanbaseTestMCPClient", "version" => "1.0.0"},
      capabilities: %{"tools" => %{}},
      protocol_version: "2025-03-26"
    )

    # The 401 prevents initialization. The client stays up (so the caller can
    # run the OAuth flow from the challenge) and reports why it is not ready.
    assert {:error,
            %Anubis.MCP.Error{
              data: %{
                original_reason:
                  {:authorization_required, %Anubis.Client.Authorization.Challenge{status: 401}}
              }
            }} = Anubis.Client.await_ready(Sanbase.MCP.Client)
  end

  # Supervised by the test, so the client is stopped (and its name freed)
  # before the next test starts.
  defp start_mcp_client!(opts) do
    start_supervised!(%{
      id: Sanbase.MCP.Client,
      start: {Sanbase.MCP.Client, :start_link, [opts]},
      type: :supervisor
    })
  end
end

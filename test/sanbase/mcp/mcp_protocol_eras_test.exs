defmodule Sanbase.MCP.ProtocolErasTest do
  @moduledoc """
  The public MCP server answers both protocol eras through the real HTTP stack:
  the session-based (legacy) era that starts with `initialize`, and the
  stateless era (protocol 2026-07-28) where every request carries its own
  protocol version in `params._meta` and in the `MCP-Protocol-Version` header.
  """
  use SanbaseWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Sanbase.Factory

  @moduletag capture_log: true

  @stateless_version "2026-07-28"
  @legacy_version "2025-06-18"

  setup do
    user = insert(:user)
    {:ok, apikey} = Sanbase.Accounts.Apikey.generate_apikey(user)

    %{user: user, authorization: "Apikey #{apikey}"}
  end

  describe "stateless era" do
    test "server/discover is public and lists the stateless version" do
      conn = stateless_post("server/discover", %{})

      assert conn.status == 200
      assert %{"result" => %{"supportedVersions" => versions}} = Jason.decode!(conn.resp_body)
      assert @stateless_version in versions
    end

    test "tools/list is public" do
      conn = stateless_post("tools/list", %{})

      assert conn.status == 200
      assert %{"result" => %{"tools" => tools}} = Jason.decode!(conn.resp_body)
      assert "fetch_metric_data_tool" in Enum.map(tools, & &1["name"])
    end

    test "tools/call without credentials is rejected with 401" do
      conn = stateless_post("tools/call", %{"name" => "check_authentication", "arguments" => %{}})

      assert conn.status == 401
      assert [www_authenticate] = get_resp_header(conn, "www-authenticate")
      assert www_authenticate =~ "resource_metadata"
    end

    test "tools/call resolves the user from the request credentials", context do
      conn =
        stateless_post(
          "tools/call",
          %{"name" => "check_authentication", "arguments" => %{}},
          context.authorization
        )

      assert conn.status == 200
      assert %{"result" => %{"isError" => false} = result} = Jason.decode!(conn.resp_body)
      assert %{"id" => id, "auth_method" => "apikey"} = decode_tool_text(result)
      assert id == context.user.id

      assert [%{protocol_version: @stateless_version, session_id: nil}] =
               invocations(context.user)
    end
  end

  describe "legacy (session) era" do
    test "initialize, then tools/call on the session", context do
      conn =
        legacy_post(
          %{
            "jsonrpc" => "2.0",
            "id" => 1,
            "method" => "initialize",
            "params" => %{
              "protocolVersion" => @legacy_version,
              "capabilities" => %{},
              "clientInfo" => %{"name" => "eras-test", "version" => "1.0.0"}
            }
          },
          context.authorization
        )

      assert conn.status == 200

      assert %{"result" => %{"protocolVersion" => @legacy_version}} =
               Jason.decode!(conn.resp_body)

      assert [session_id] = get_resp_header(conn, "mcp-session-id")

      conn =
        legacy_post(
          %{"jsonrpc" => "2.0", "method" => "notifications/initialized"},
          context.authorization,
          session_id
        )

      assert conn.status == 202

      conn =
        legacy_post(
          %{
            "jsonrpc" => "2.0",
            "id" => 2,
            "method" => "tools/call",
            "params" => %{"name" => "check_authentication", "arguments" => %{}}
          },
          context.authorization,
          session_id
        )

      assert conn.status == 200
      assert %{"result" => %{"isError" => false} = result} = Jason.decode!(conn.resp_body)
      assert %{"id" => id, "auth_method" => "apikey"} = decode_tool_text(result)
      assert id == context.user.id

      assert [%{protocol_version: @legacy_version, session_id: ^session_id}] =
               invocations(context.user)
    end

    test "a request on an unknown session gets 404 and is logged", context do
      log =
        capture_log(fn ->
          conn =
            legacy_post(
              %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"},
              context.authorization,
              "unknown-session-id"
            )

          assert conn.status == 404
        end)

      assert log =~ "MCP request on unknown session"
      assert log =~ "server=mcp "
      assert log =~ "mcp_method=tools/list"
      assert log =~ "session_id=unknown-session-id"
      assert log =~ "user_id=#{context.user.id}"
    end
  end

  defp stateless_post(method, params, authorization \\ nil) do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => @stateless_version,
      "io.modelcontextprotocol/clientCapabilities" => %{},
      "io.modelcontextprotocol/clientInfo" => %{"name" => "eras-test", "version" => "1.0.0"}
    }

    body = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => method,
      "params" => Map.put(params, "_meta", meta)
    }

    build_conn()
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept", "application/json, text/event-stream")
    |> put_req_header("mcp-protocol-version", @stateless_version)
    |> put_req_header("mcp-method", method)
    |> maybe_put_header("mcp-name", params["name"])
    |> maybe_put_header("authorization", authorization)
    |> post("/mcp", Jason.encode!(body))
  end

  defp legacy_post(body, authorization, session_id \\ nil) do
    build_conn()
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept", "application/json, text/event-stream")
    |> maybe_put_header("authorization", authorization)
    |> maybe_put_header("mcp-session-id", session_id)
    |> maybe_put_header("mcp-protocol-version", session_id && @legacy_version)
    |> post("/mcp", Jason.encode!(body))
  end

  defp maybe_put_header(conn, _name, nil), do: conn
  defp maybe_put_header(conn, name, value), do: put_req_header(conn, name, value)

  defp invocations(user) do
    Sanbase.MCP.ToolInvocation.list_invocations([])
    |> Enum.filter(&(&1.user_id == user.id))
  end

  defp decode_tool_text(%{"content" => [%{"text" => text} | _]}), do: Jason.decode!(text)
end

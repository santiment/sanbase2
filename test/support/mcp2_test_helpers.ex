defmodule Sanbase.MCP2.TestHelpers do
  @moduledoc "Calls `/mcp2` over HTTP the way MCP clients do, in both protocol eras."

  import Phoenix.ConnTest
  import Plug.Conn

  @endpoint SanbaseWeb.Endpoint
  @stateless_version "2026-07-28"
  @session_version "2025-06-18"
  @client_info %{"name" => "mcp2-test", "version" => "1.0.0"}

  def authorization(user) do
    {:ok, apikey} = Sanbase.Accounts.Apikey.generate_apikey(user)
    "Apikey #{apikey}"
  end

  @doc "Store the Academy page of a metric, parsed the way the reindex does it."
  def insert_metric_page(name, markdown) do
    Sanbase.Repo.insert!(%Sanbase.Knowledge.AcademyArticle{
      github_path: "src/content/docs/resources/metrics/#{name}/index.mdx",
      academy_url: "https://academy.santiment.net/metrics/#{name}/",
      title: name,
      content_sha: name,
      metric_doc: Sanbase.Knowledge.AcademyMetricDoc.parse(markdown),
      metric_doc_version: Sanbase.Knowledge.AcademyMetricDoc.version()
    })
  end

  @doc "Call a tool and return its text as `{:ok, text}`, or `{:error, text}` for a tool error."
  def call_tool(name, arguments, authorization) do
    %{"result" => %{"content" => [%{"text" => text}], "isError" => error?}} =
      rpc("tools/call", %{"name" => name, "arguments" => arguments}, authorization)

    {if(error?, do: :error, else: :ok), text}
  end

  def rpc(method, params, authorization, user_agent \\ nil, capabilities \\ %{}) do
    method
    |> post_rpc(params, authorization, user_agent, capabilities)
    |> Map.fetch!(:resp_body)
    |> Jason.decode!()
  end

  @doc "One request of the stateless protocol, returns the conn."
  def post_rpc(method, params, authorization, user_agent \\ nil, capabilities \\ %{}) do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => @stateless_version,
      "io.modelcontextprotocol/clientCapabilities" => capabilities,
      "io.modelcontextprotocol/clientInfo" => @client_info
    }

    post_json(body(method, Map.put(params, "_meta", meta)), [
      {"mcp-protocol-version", @stateless_version},
      {"mcp-method", method},
      {"mcp-name", params["name"] || params["uri"]},
      {"user-agent", user_agent},
      {"authorization", authorization}
    ])
  end

  @doc "Initialize a session of the session based protocol and return its id."
  def start_session(authorization) do
    params = %{
      "protocolVersion" => @session_version,
      "capabilities" => %{},
      "clientInfo" => @client_info
    }

    conn = post_json(body("initialize", params), [{"authorization", authorization}])
    [session_id] = get_resp_header(conn, "mcp-session-id")

    notification = %{"jsonrpc" => "2.0", "method" => "notifications/initialized"}
    %{status: 202} = post_json(notification, session_headers(authorization, session_id))

    session_id
  end

  def session_rpc(method, params, authorization, session_id) do
    body(method, params)
    |> post_json(session_headers(authorization, session_id))
    |> Map.fetch!(:resp_body)
    |> Jason.decode!()
  end

  @doc "The rows of a Markdown list response, without their continuation lines and the notes."
  def rows(text) do
    text
    |> String.split("\n## notes")
    |> hd()
    |> String.split("\n")
    |> Enum.filter(&String.starts_with?(&1, "- "))
  end

  @doc "The bold name of every row."
  def names(text) do
    for row <- rows(text), [_, name] <- [Regex.run(~r/^- \*\*(.+?)\*\*/, row)], do: name
  end

  defp session_headers(authorization, session_id) do
    [
      {"authorization", authorization},
      {"mcp-session-id", session_id},
      {"mcp-protocol-version", @session_version}
    ]
  end

  defp body(method, params),
    do: %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params}

  defp post_json(body, headers) do
    headers = [
      {"content-type", "application/json"},
      {"accept", "application/json, text/event-stream"} | headers
    ]

    headers
    |> Enum.reject(fn {_name, value} -> is_nil(value) end)
    |> Enum.reduce(build_conn(), fn {name, value}, conn -> put_req_header(conn, name, value) end)
    |> post("/mcp2", Jason.encode!(body))
  end
end

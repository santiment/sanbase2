defmodule Sanbase.MCP.AuthPlug do
  @moduledoc """
  Plug that enforces authentication for MCP endpoints.
  Supports both OAuth Bearer tokens and API key authentication.
  Rejects unauthenticated requests with 401 before they reach the MCP server.

  The MCP handshake and surface introspection (`initialize`, `ping`, the
  `notifications/initialized` notification, the stateless-era
  `server/discover` probe and the `*/list` methods) are
  allowed without credentials so MCP directory probes and anonymous clients
  can discover the available tools, prompts and resources. No data is
  reachable this way: `Sanbase.MCP.Server` rejects `tools/call` and
  `prompts/get` when there is no `current_user`.
  """
  @behaviour Plug

  import Plug.Conn

  alias Boruta.Oauth.Authorization

  @public_methods [
    "initialize",
    "notifications/initialized",
    # Stateless-era (protocol 2026-07-28) replacement for the handshake:
    # clients send it before anything else to learn what the server speaks.
    "server/discover",
    "ping",
    "tools/list",
    "prompts/list",
    "resources/list",
    "resources/templates/list",
    "tasks/list"
  ]

  @doc "Returns the given options unchanged."
  @spec init(opts :: term()) :: term()
  @impl Plug
  def init(opts), do: opts

  @doc "Authenticates via OAuth Bearer token or API key and assigns the user to the conn."
  @spec call(conn :: Plug.Conn.t(), opts :: term()) :: Plug.Conn.t()
  @impl Plug
  def call(conn, _opts) do
    case get_authorization_value(conn) do
      nil ->
        if public_request?(conn) do
          conn
        else
          reject(conn, "Authorization header required")
        end

      header_value ->
        # Credentials that fail validation are rejected even for public
        # methods, so clients with expired tokens get the 401 + www-authenticate
        # that restarts their OAuth flow instead of silently degrading to
        # an anonymous session.
        case try_oauth(header_value) || try_apikey(header_value) do
          {:ok, %{is_banned: true}} -> forbid_banned(conn)
          {:ok, user} -> assign(conn, :current_user, user)
          nil -> reject(conn, "Invalid credentials")
        end
    end
  end

  # 403, not 401: a 401 would restart the client's OAuth flow and loop.
  defp forbid_banned(conn) do
    body =
      Jason.encode!(%{
        error: "forbidden",
        error_description: Sanbase.Accounts.Ban.suspended_message()
      })

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(403, body)
    |> halt()
  end

  defp public_request?(%Plug.Conn{method: "POST", body_params: body_params}) do
    case body_params do
      %{"method" => method} ->
        method in @public_methods

      # JSON-RPC batch requests: Plug.Parsers wraps top-level arrays in "_json"
      %{"_json" => requests} when is_list(requests) and requests != [] ->
        Enum.all?(requests, fn request ->
          is_map(request) and request["method"] in @public_methods
        end)

      _ ->
        false
    end
  end

  defp public_request?(_conn), do: false

  defp get_authorization_value(conn) do
    case get_req_header(conn, "authorization") do
      [value | _] when byte_size(value) > 0 -> value
      _ -> nil
    end
  end

  defp try_oauth("Bearer " <> token) do
    if String.starts_with?(token, "Apikey ") do
      nil
    else
      with {:ok, oauth_token} <- Authorization.AccessToken.authorize(value: token),
           {:ok, user_id} <- parse_user_id(oauth_token.sub),
           {:ok, user} <- Sanbase.Accounts.User.by_id(user_id) do
        {:ok, user}
      else
        _ -> nil
      end
    end
  end

  defp try_oauth(_), do: nil

  # Tokens without a user (e.g. issued with client credentials) have no
  # numeric sub and cannot authenticate a user.
  defp parse_user_id(sub) when is_binary(sub) do
    case Integer.parse(sub) do
      {user_id, ""} -> {:ok, user_id}
      _ -> :error
    end
  end

  defp parse_user_id(_), do: :error

  defp try_apikey(header_value) do
    case extract_apikey(header_value) do
      nil ->
        nil

      apikey ->
        case Sanbase.Accounts.Apikey.apikey_to_user(apikey) do
          {:ok, %Sanbase.Accounts.User{} = user} -> {:ok, user}
          _ -> nil
        end
    end
  end

  defp extract_apikey(header_value) do
    case header_value do
      "Bearer Apikey " <> apikey -> apikey
      "Apikey " <> apikey -> apikey
      "Bearer " <> apikey -> apikey
      _ -> nil
    end
  end

  defp reject(conn, description) do
    body = Jason.encode!(%{error: "unauthorized", error_description: description})
    backend_url = Sanbase.Utils.Config.module_get(SanbaseWeb.Endpoint, :backend_url)
    resource_metadata_url = "#{backend_url}/.well-known/oauth-protected-resource"

    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header(
      "www-authenticate",
      ~s(Bearer resource_metadata="#{resource_metadata_url}")
    )
    |> send_resp(401, body)
    |> halt()
  end
end

defmodule Sanbase.MCP.StreamableHTTPPlug do
  @moduledoc "Wrapper plug to expose Sanbase.MCP.Server via forward"
  @behaviour Plug

  import Plug.Conn, only: [get_req_header: 2, put_req_header: 3]

  require Logger

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    conn = normalize_post_accept_header(conn)

    conn
    |> Anubis.Server.Transport.StreamableHTTP.Plug.call(
      Anubis.Server.Transport.StreamableHTTP.Plug.init(
        server: Sanbase.MCP.Server,
        request_timeout: 150_000
      )
    )
    |> log_unknown_session("mcp")
  end

  @doc """
  Logs a warning when Anubis answered a request on a session it does not know
  with 404, which happens when a client keeps using a session from before a
  restart or deploy. The client is expected to re-initialize after it.

  `node_uptime_s` tells how long after the node started the request arrived,
  so the warnings can be tied to deploys.
  """
  @spec log_unknown_session(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def log_unknown_session(%Plug.Conn{status: 404} = conn, server) do
    case get_req_header(conn, "mcp-session-id") do
      [session_id | _] ->
        {uptime_ms, _} = :erlang.statistics(:wall_clock)
        user = conn.assigns[:current_user]

        method =
          case conn.body_params do
            %{"method" => method} when is_binary(method) -> method
            _ -> nil
          end

        Logger.warning(
          "MCP request on unknown session " <>
            "server=#{server} http_method=#{conn.method} mcp_method=#{method} " <>
            "session_id=#{session_id} user_id=#{user && user.id} " <>
            "node_uptime_s=#{div(uptime_ms, 1000)} " <>
            "user_agent=#{inspect(List.first(get_req_header(conn, "user-agent")))}"
        )

      [] ->
        :ok
    end

    conn
  end

  def log_unknown_session(conn, _server), do: conn

  # When both JSON and SSE are advertised on POST, Anubis can choose SSE
  # response mode and keep the response stream open, causing client timeouts.
  # Force JSON responses for POST requests; SSE remains available via GET.
  def normalize_post_accept_header(%Plug.Conn{method: "POST"} = conn) do
    case get_req_header(conn, "accept") do
      [accept | _] ->
        if String.contains?(accept, "application/json") and
             String.contains?(accept, "text/event-stream") do
          put_req_header(conn, "accept", "application/json")
        else
          conn
        end

      _ ->
        conn
    end
  end

  def normalize_post_accept_header(conn), do: conn
end

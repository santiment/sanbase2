defmodule Sanbase.MCP.Knowledge.StreamableHTTPPlug do
  @moduledoc "Wrapper plug to expose Sanbase.MCP.Knowledge.Server via forward"
  @behaviour Plug

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    conn = Sanbase.MCP.StreamableHTTPPlug.normalize_post_accept_header(conn)

    conn
    |> Anubis.Server.Transport.StreamableHTTP.Plug.call(
      Anubis.Server.Transport.StreamableHTTP.Plug.init(
        server: Sanbase.MCP.Knowledge.Server,
        request_timeout: 150_000
      )
    )
    |> Sanbase.MCP.StreamableHTTPPlug.log_unknown_session("mcp_knowledge")
  end
end

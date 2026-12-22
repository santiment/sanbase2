defmodule Sanbase.MCP2.StreamableHTTPPlug do
  @moduledoc "Wrapper plug to expose Sanbase.MCP2.Server via forward"
  @behaviour Plug

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    conn = Sanbase.MCP.StreamableHTTPPlug.normalize_post_accept_header(conn)

    conn
    |> Anubis.Server.Transport.StreamableHTTP.Plug.call(
      Anubis.Server.Transport.StreamableHTTP.Plug.init(
        server: Sanbase.MCP2.Server,
        request_timeout: 150_000
      )
    )
    |> Sanbase.MCP.StreamableHTTPPlug.log_unknown_session("mcp2")
  end
end

defmodule Sanbase.MCP2.Widgets do
  @moduledoc "Which clients can draw the interactive widgets (MCP Apps) of the tools."

  alias Anubis.Server.Frame

  @extension "io.modelcontextprotocol/ui"
  # Claude (web, desktop, mobile) and ChatGPT, also when they do not declare the extension
  @user_agents ["claude-user", "openai-mcp"]
  @terminal_marker "codex"

  @spec supported?(Frame.t()) :: boolean()
  def supported?(%Frame{context: context}),
    do: declared?(context.client_capabilities) or known?(context.headers)

  defp declared?(%{"extensions" => %{@extension => _}}), do: true
  defp declared?(_capabilities), do: false

  defp known?(headers) do
    user_agent =
      Enum.find_value(headers || [], "", fn {name, value} ->
        if String.downcase(name) == "user-agent", do: String.downcase(value)
      end)

    String.starts_with?(user_agent, @user_agents) and
      not String.contains?(user_agent, @terminal_marker)
  end
end

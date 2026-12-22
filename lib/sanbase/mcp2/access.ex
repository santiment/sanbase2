defmodule Sanbase.MCP2.Access do
  @moduledoc """
  Who may use the v2 MCP server: only accounts with a `@santiment.net` email.

  The server has no plan restrictions yet, so everything it serves is visible to
  anyone who passes this check. Do not open it to customers before the plan based
  access control is in place.
  """

  alias Sanbase.Accounts.User
  alias Sanbase.MCP.Knowledge

  @spec allowed?(User.t() | nil) :: boolean()
  def allowed?(%User{is_banned: true}), do: false
  def allowed?(%User{is_mcp_banned: true}), do: false
  def allowed?(%User{email: email}), do: Knowledge.Access.team_email?(email)
  def allowed?(_user), do: false

  @spec denied_message() :: String.t()
  def denied_message(),
    do:
      "This MCP server is available only to Santiment team members. Sign in with your " <>
        "@santiment.net account, or use https://api.santiment.net/mcp with any other account."
end

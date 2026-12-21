defmodule SanbaseWeb.Graphql.Middlewares.HyperliquidApiAccess do
  @moduledoc """
  Allow a query only to logged in users (API key or JWT) who are in the Hyperliquid API
  allow list. See `Sanbase.Hyperliquid.ApiAccess`.
  """
  @behaviour Absinthe.Middleware

  alias Absinthe.Resolution
  alias Sanbase.Hyperliquid.ApiAccess
  alias SanbaseWeb.Graphql.Middlewares.UserAuth

  @not_allowed_message "Access to the Hyperliquid liquidation API is granted per user. " <>
                         "Contact Santiment support to request access."

  @impl true
  def call(%Resolution{} = resolution, opts) do
    case UserAuth.call(resolution, opts) do
      %Resolution{state: :resolved} = resolution ->
        resolution

      %Resolution{context: %{auth: %{current_user: %{id: user_id}}}} = resolution ->
        if ApiAccess.allowed?(user_id),
          do: resolution,
          else: Resolution.put_result(resolution, {:error, @not_allowed_message})
    end
  end
end

defmodule SanbaseWeb.Graphql.Middlewares.ApikeyAuth do
  @moduledoc """
  Authenticate that the request is made with a valid API key.

  Anonymous requests and requests with any other authentication (JWT, basic) are rejected.

  Example:
    query do
      field :project, :project do
        arg :id, non_null(:id)

        middleware(SanbaseWeb.Graphql.Middlewares.ApikeyAuth)

        resolve &ProjectResolver.project/3
      end
    end
  """
  @behaviour Absinthe.Middleware

  alias Absinthe.Resolution
  alias SanbaseWeb.Graphql.Middlewares.Helpers

  @doc ~s"""
  Decides whether the user has access or not.

  As with the other user authentication middlewares, the user must have accepted
  the privacy policy.
  """
  def call(
        %Resolution{
          context: %{auth: %{auth_method: :apikey, current_user: current_user}}
        } = resolution,
        opts
      ) do
    Helpers.handle_user_access(resolution, current_user, opts)
  end

  def call(resolution, _) do
    Resolution.put_result(
      resolution,
      {:error, "Unauthorized. This query can be used only with an API key."}
    )
  end
end

defmodule Sanbase.GoogleAnalytics do
  @moduledoc """
  Google Analytics Admin API client, used to delete the data of a user.

  It authenticates as a service account: a JWT signed with the account's private key
  is exchanged for a short-lived access token.
  """

  alias Sanbase.Utils.Config

  @scope "https://www.googleapis.com/auth/analytics.edit"
  @token_url "https://oauth2.googleapis.com/token"
  @admin_api_url "https://analyticsadmin.googleapis.com/v1alpha"

  @doc "Whether the credentials needed by this module are set."
  @spec configured?() :: boolean()
  def configured?(), do: property_ids() != [] and config(:service_account_json) != ""

  @doc """
  Ask Google to delete all data collected until now for the user id, in every
  configured property.

  Google accepts the request for any id and does not say whether it has data for it.
  It has some only if the website sent this user id to Google Analytics.
  """
  @spec delete_user_data(non_neg_integer()) :: :ok | {:error, String.t()}
  def delete_user_data(user_id) do
    with {:ok, account} <- service_account(),
         {:ok, token} <- access_token(account) do
      Enum.reduce_while(property_ids(), :ok, fn property_id, :ok ->
        case submit_user_deletion(property_id, user_id, token) do
          :ok -> {:cont, :ok}
          {:error, error} -> {:halt, {:error, error}}
        end
      end)
    end
  end

  defp submit_user_deletion(property_id, user_id, token) do
    request(
      url: "#{@admin_api_url}/properties/#{property_id}:submitUserDeletion",
      auth: {:bearer, token},
      json: %{userId: to_string(user_id)}
    )
    |> case do
      {:ok, %{status: 200, body: %{"deletionRequestTime" => _}}} -> :ok
      error -> {:error, request_error(error)}
    end
  end

  defp service_account() do
    json = config(:service_account_json)

    json =
      case Base.decode64(json, ignore: :whitespace) do
        {:ok, decoded} -> decoded
        :error -> json
      end

    case Jason.decode(json) do
      {:ok, %{"client_email" => _, "private_key" => _} = account} -> {:ok, account}
      _ -> {:error, "GA_SERVICE_ACCOUNT_JSON is not a service account key"}
    end
  end

  defp access_token(%{"client_email" => client_email, "private_key" => private_key}) do
    now = System.system_time(:second)

    claims = %{
      "iss" => client_email,
      "scope" => @scope,
      "aud" => @token_url,
      "iat" => now,
      "exp" => now + 600
    }

    {_, assertion} =
      private_key
      |> JOSE.JWK.from_pem()
      |> JOSE.JWT.sign(%{"alg" => "RS256", "typ" => "JWT"}, claims)
      |> JOSE.JWS.compact()

    request(
      url: @token_url,
      form: [grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer", assertion: assertion]
    )
    |> case do
      {:ok, %{status: 200, body: %{"access_token" => token}}} -> {:ok, token}
      error -> {:error, "Google login failed. " <> request_error(error)}
    end
  end

  defp request(opts) do
    [receive_timeout: 30_000, retry: false]
    |> Keyword.merge(opts)
    |> Keyword.merge(Config.module_get(__MODULE__, :req_options, nil) || [])
    |> Req.post()
  end

  defp request_error({:ok, %{status: status}}), do: "Google responded with HTTP #{status}"

  defp request_error({:error, exception}),
    do: "Could not reach Google: #{Exception.message(exception)}"

  defp property_ids(), do: config(:property_ids) |> String.split([",", " "], trim: true)

  defp config(key), do: to_string(Config.module_get(__MODULE__, key, nil))
end

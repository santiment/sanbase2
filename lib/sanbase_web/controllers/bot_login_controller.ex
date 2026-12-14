defmodule SanbaseWeb.BotLoginController do
  use SanbaseWeb, :controller

  require Logger

  alias Sanbase.Accounts.User

  def index(conn, %{"user" => user_idx}) do
    Sanbase.Repo.get_by(User, email: User.sanbase_bot_email(user_idx))
    |> send_response(conn)
  end

  def index(conn, _params) do
    Sanbase.Repo.get_by(User, email: User.sanbase_bot_email())
    |> send_response(conn)
  end

  defp send_response(user, conn) do
    device_data = SanbaseWeb.Guardian.device_data(conn)

    case SanbaseWeb.Guardian.get_jwt_tokens(user, device_data) do
      {:ok, jwt_tokens} ->
        conn
        |> SanbaseWeb.Guardian.add_jwt_tokens_to_conn_session(jwt_tokens)
        |> put_resp_header("cache-control", "no-store")
        |> put_resp_header("pragma", "no-cache")
        |> put_resp_content_type("text/plain")
        |> resp(200, jwt_tokens.access_token)
        |> send_resp()

      {:error, reason} ->
        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(403, to_string(reason))
    end
  end
end

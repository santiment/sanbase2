defmodule SanbaseWeb.BotLoginControllerTest do
  use SanbaseWeb.ConnCase, async: false

  import Sanbase.Factory

  test "a banned bot account gets 403 instead of a crash", %{conn: conn} do
    insert(:user, email: Sanbase.Accounts.User.sanbase_bot_email(7), is_banned: true)

    conn =
      conn
      |> Plug.Test.init_test_session(%{})
      |> SanbaseWeb.BotLoginController.index(%{"user" => "7"})

    assert conn.status == 403
    assert conn.resp_body == Sanbase.Accounts.Ban.suspended_message()
  end
end

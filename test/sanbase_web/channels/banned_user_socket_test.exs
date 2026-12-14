defmodule SanbaseWeb.BannedUserSocketTest do
  use SanbaseWeb.ChannelCase

  import Sanbase.Factory
  import Ecto.Query, only: [from: 2]

  test "a banned user cannot open the user socket" do
    user = insert(:user)
    {:ok, tokens} = SanbaseWeb.Guardian.get_jwt_tokens(user)

    {1, _} =
      Sanbase.Repo.update_all(
        from(u in Sanbase.Accounts.User, where: u.id == ^user.id),
        set: [is_banned: true]
      )

    assert {:error, %{reason: reason}} =
             connect(SanbaseWeb.UserSocket, %{"access_token" => tokens.access_token})

    assert reason == Sanbase.Accounts.Ban.suspended_message()
  end
end

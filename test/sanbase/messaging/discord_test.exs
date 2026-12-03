defmodule Sanbase.Messaging.DiscordTest do
  use ExUnit.Case, async: false

  import Mock
  import ExUnit.CaptureLog

  @webhook "https://discord.example/webhooks/1"

  test "a failed publish logs the status and the body" do
    with_mock HTTPoison,
      post: fn url, body, headers ->
        {:ok,
         %HTTPoison.Response{
           status_code: 400,
           body: ~s({"message": "Cannot send an empty message"}),
           request_url: url,
           request: %HTTPoison.Request{method: :post, url: url, headers: headers, body: body}
         }}
      end do
      log =
        capture_log(fn ->
          assert {:error, _} = Sanbase.Messaging.Discord.send_notification(@webhook, "test", "{}")
        end)

      assert log =~ "HTTP Status: 400"
      assert log =~ "Cannot send an empty message"
    end
  end
end

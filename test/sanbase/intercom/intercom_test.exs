defmodule Sanbase.IntercomTest do
  use ExUnit.Case, async: false

  import Mock
  import ExUnit.CaptureLog

  @not_found_body ~s({"type":"error.list","errors":[{"code":"not_found","message":"User Not Found"}]})

  test "a user unknown to Intercom has no events and logs nothing" do
    with_mock HTTPoison,
      get: fn _url, _headers ->
        {:ok, %HTTPoison.Response{status_code: 404, body: @not_found_body}}
      end do
      log =
        capture_log(fn ->
          assert Sanbase.Intercom.get_events_for_user(1) == []
        end)

      refute log =~ "Error fetching intercom events"
    end
  end

  test "an unexpected status logs a warning without the request headers" do
    with_mock HTTPoison,
      get: fn url, headers ->
        {:ok,
         %HTTPoison.Response{
           status_code: 500,
           body: "boom",
           request: %HTTPoison.Request{method: :get, url: url, headers: headers}
         }}
      end do
      log =
        capture_log(fn ->
          assert Sanbase.Intercom.get_events_for_user(1) == []
        end)

      assert log =~ "[warning]"
      assert log =~ "Status: 500"
      refute log =~ "Authorization"
      refute log =~ "Bearer"
    end
  end

  test "an Intercom error list is logged as its codes and messages" do
    body =
      ~s({"type":"error.list","request_id":"abc","errors":[{"code":"unauthorized","message":"Access Token Invalid"}]})

    with_mock HTTPoison,
      get: fn _url, _headers -> {:ok, %HTTPoison.Response{status_code: 401, body: body}} end do
      log = capture_log(fn -> assert Sanbase.Intercom.get_events_for_user(1) == [] end)

      assert log =~ "Errors: unauthorized: Access Token Invalid"
    end
  end

  test "a body that is not an Intercom error list is not logged" do
    with_mock HTTPoison,
      get: fn _url, _headers ->
        {:ok, %HTTPoison.Response{status_code: 502, body: "<html>user@example.com</html>"}}
      end do
      log = capture_log(fn -> assert Sanbase.Intercom.get_events_for_user(1) == [] end)

      assert log =~ "Status: 502"
      refute log =~ "user@example.com"
    end
  end

  test "events from all pages are collected" do
    page_2 = "https://api.intercom.io/events/page2"

    with_mock HTTPoison,
      get: fn
        ^page_2, _headers ->
          {:ok, %HTTPoison.Response{status_code: 200, body: ~s({"events":[{"id":"2"}]})}}

        _url, _headers ->
          {:ok,
           %HTTPoison.Response{
             status_code: 200,
             body: Jason.encode!(%{"events" => [%{"id" => "1"}], "pages" => %{"next" => page_2}})
           }}
      end do
      assert Sanbase.Intercom.get_events_for_user(1) == [%{"id" => "1"}, %{"id" => "2"}]
    end
  end
end

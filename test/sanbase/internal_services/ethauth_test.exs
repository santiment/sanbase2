defmodule Sanbase.InternalServices.EthauthTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Sanbase.InternalServices.Ethauth

  @contract "0x0000000000000000000000000000000000000001"

  setup do
    # Return the request env so the response keeps its url, as a real adapter does.
    Tesla.Mock.mock(fn env -> %{env | status: 500, body: ""} end)

    :ok
  end

  test "a failed token decimals call is logged as a warning" do
    log = capture_log(fn -> assert {:error, _} = Ethauth.token_decimals(@contract) end)

    assert log =~ "[warning] GET http://localhost/decimals -> 500"
    refute log =~ "[error]"
  end

  test "a failed total supply call is logged as a warning" do
    log = capture_log(fn -> assert {:error, _} = Ethauth.total_supply(@contract) end)

    assert log =~ "[warning] GET http://localhost/total_supply -> 500"
    refute log =~ "[error]"
  end

  test "other endpoints keep logging failures as errors" do
    log = capture_log(fn -> assert {:error, _} = Ethauth.san_balance(@contract) end)

    assert log =~ "[error] GET http://localhost/san_balance -> 500"
  end
end

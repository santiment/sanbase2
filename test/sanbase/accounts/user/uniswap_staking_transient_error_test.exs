defmodule Sanbase.Accounts.User.UniswapStakingTransientErrorTest do
  use Sanbase.DataCase, async: false

  import Sanbase.Factory
  import ExUnit.CaptureLog

  alias Sanbase.Accounts.EthAccount
  alias Sanbase.Accounts.User.UniswapStaking
  alias Sanbase.SmartContracts.UniswapPair

  @bad_gateway_error {:error,
                      {:invalid_json,
                       %Jason.DecodeError{
                         position: 0,
                         token: nil,
                         data:
                           "<html>\r\n<head><title>502 Bad Gateway</title></head>\r\n<body>\r\n" <>
                             "<center><h1>502 Bad Gateway</h1></center>\r\n<hr><center>cloudflare" <>
                             "</center>\r\n</body>\r\n</html>\r\n"
                       }}}

  setup do
    user = insert(:user)
    {:ok, _} = EthAccount.create(user.id, "0x9024d48cc7be15343dfd76ef051fa5264cfbf7a9")
    %{user: user}
  end

  for {name, error} <- [
        {"a 502 HTML page", Macro.escape(@bad_gateway_error)},
        {"a transport error", Macro.escape({:error, %Mint.TransportError{reason: :closed}})},
        {"a Finch transport error",
         Macro.escape(
           {:error,
            %Finch.TransportError{reason: :closed, source: %Mint.TransportError{reason: :closed}}}
         )}
      ] do
    test "a single transient error (#{name}) is retried and not reported", %{user: user} do
      test_pid = self()
      error = unquote(error)

      balances_of =
        [fn -> error end, fn -> {:ok, [2.0]} end, fn -> {:ok, [2.0]} end]
        |> Sanbase.Mock.wrap_consecutives(arity: 2, cycle?: false)

      stub_uniswap_and_sentry(balances_of, test_pid)

      capture_log(fn ->
        assert {:ok, {1, _}} = UniswapStaking.update_all_uniswap_san_staked_users()
      end)

      assert [%UniswapStaking{user_id: user_id}] =
               UniswapStaking.fetch_all_uniswap_staked_users()

      assert user_id == user.id
      refute_received {:sentry_exception, _}
    end
  end

  test "a non-transient error is not retried and is reported" do
    test_pid = self()

    balances_of = fn _addresses, _contract ->
      send(test_pid, :balances_of_called)
      {:error, :contract_reverted}
    end

    stub_uniswap_and_sentry(balances_of, test_pid)

    capture_log(fn ->
      assert {:error, :contract_reverted} =
               UniswapStaking.update_all_uniswap_san_staked_users()
    end)

    assert_received :balances_of_called
    refute_received :balances_of_called
    assert_received {:sentry_exception, _}
  end

  defp stub_uniswap_and_sentry(balances_of, test_pid) do
    # Sentry and UniswapPair are copied by Mimic (see Sanbase.MimicHelpers)
    Mimic.stub(Sentry, :capture_exception, fn exception, _opts ->
      send(test_pid, {:sentry_exception, exception})
      {:ok, "mocked"}
    end)

    Mimic.stub(UniswapPair, :balances_of, balances_of)
    Mimic.stub(UniswapPair, :total_supply, fn _ -> 10.0 end)
    Mimic.stub(UniswapPair, :reserves, fn _ -> {5.0, 3.0} end)
    Mimic.stub(UniswapPair, :get_san_position, fn _ -> 0 end)

    :ok
  end
end

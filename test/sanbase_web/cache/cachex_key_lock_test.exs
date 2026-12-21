defmodule SanbaseWeb.Graphql.CachexKeyLockTest do
  use ExUnit.Case, async: true

  import Sanbase.TestHelpers, only: [eventually: 1]

  alias SanbaseWeb.Graphql.CachexKeyLock
  alias SanbaseWeb.Graphql.CachexProvider

  setup do
    n = System.unique_integer([:positive])
    cache = :"key_lock_test_cache_#{n}"
    start_supervised!({CachexProvider, name: cache, id: :"key_lock_test_id_#{n}"})

    %{cache: cache}
  end

  test "runs the function in the calling process and returns its result", %{cache: cache} do
    assert {:executed, self()} == CachexKeyLock.try_with_lock(cache, "key", fn -> self() end)
  end

  test "returns :locked without running the function while another process holds the lock",
       %{cache: cache} do
    holder = hold_lock(cache, "key")

    assert :locked == CachexKeyLock.try_with_lock(cache, "key", fn -> flunk("must not run") end)

    release(holder)
    assert {:executed, :ok} == CachexKeyLock.try_with_lock(cache, "key", fn -> :ok end)
  end

  test "the lock is released when the function raises", %{cache: cache} do
    assert_raise RuntimeError, fn ->
      CachexKeyLock.try_with_lock(cache, "key", fn -> raise "boom" end)
    end

    assert {:executed, :ok} == CachexKeyLock.try_with_lock(cache, "key", fn -> :ok end)
  end

  test "the lock is released when its owner is brutally killed", %{cache: cache} do
    holder = hold_lock(cache, "key")
    assert :locked == CachexKeyLock.try_with_lock(cache, "key", fn -> :ok end)

    ref = Process.monitor(holder)
    Process.exit(holder, :kill)
    assert_receive {:DOWN, ^ref, :process, ^holder, :killed}

    # The release guard reacts to the same :DOWN, shortly after this process
    assert eventually(fn ->
             CachexKeyLock.try_with_lock(cache, "key", fn -> :ok end) == {:executed, :ok}
           end)
  end

  test "a failed lock attempt leaves the holder's lock and no stray lock behind", %{cache: cache} do
    holder = hold_lock(cache, "key")

    for _ <- 1..50 do
      assert :locked == CachexKeyLock.try_with_lock(cache, "key", fn -> :ok end)
    end

    # Still held by the original owner: the losers' guards must not release it
    assert [{{^cache, "key"}, ^holder}] = :ets.lookup(:cachex_locksmith, {cache, "key"})

    release(holder)
    assert [] == :ets.lookup(:cachex_locksmith, {cache, "key"})
  end

  # Takes the lock in another process and keeps it until told to release
  defp hold_lock(cache, key) do
    test_pid = self()

    holder =
      spawn(fn ->
        CachexKeyLock.try_with_lock(cache, key, fn ->
          send(test_pid, {:locked, self()})

          receive do
            :release -> :ok
          end
        end)

        send(test_pid, {:released, self()})
      end)

    assert_receive {:locked, ^holder}
    holder
  end

  defp release(holder) do
    send(holder, :release)
    assert_receive {:released, ^holder}
  end
end

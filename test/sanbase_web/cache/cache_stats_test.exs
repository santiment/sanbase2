defmodule SanbaseWeb.Graphql.CacheStatsTest do
  use ExUnit.Case, async: true

  alias SanbaseWeb.Graphql.CacheStats
  alias SanbaseWeb.Graphql.CachexProvider

  setup do
    cache = :"cache_stats_test_#{System.unique_integer([:positive])}"
    start_supervised!(CachexProvider.child_spec(name: cache, id: cache))

    %{cache: cache}
  end

  test "an unregistered cache counts nothing and reports zeros" do
    assert :ok == CacheStats.increment(:cache_stats_test_unregistered, :hits)

    snapshot = CacheStats.snapshot(:cache_stats_test_unregistered)
    assert Enum.sort(Map.keys(snapshot)) == Enum.sort(CacheStats.events())
    assert Enum.all?(snapshot, fn {_event, count} -> count == 0 end)
  end

  test "diff is the change between two snapshots" do
    zeros = Map.new(CacheStats.events(), &{&1, 0})
    previous = %{zeros | hits: 10, misses: 4}
    current = %{zeros | hits: 25, misses: 5, writes: 1}

    assert %{hits: 15, misses: 1, writes: 1, lock_waits: 0} = CacheStats.diff(current, previous)
  end

  test "diff returns the current totals when the counters were reset" do
    zeros = Map.new(CacheStats.events(), &{&1, 0})
    previous = %{zeros | hits: 100}
    current = %{zeros | hits: 3, misses: 200}

    assert current == CacheStats.diff(current, previous)
  end

  test "get_or_store counts a miss and a write, then a hit", %{cache: cache} do
    middleware = fn _, _, _ -> flunk("not expected") end

    assert {:ok, 1} == CachexProvider.get_or_store(cache, "key", fn -> {:ok, 1} end, middleware)
    assert %{hits: 0, misses: 1, writes: 1} = CacheStats.snapshot(cache)

    assert {:ok, 1} == CachexProvider.get_or_store(cache, "key", fn -> {:ok, 2} end, middleware)
    assert %{hits: 1, misses: 1, writes: 1} = CacheStats.snapshot(cache)
  end

  test "an error result is a miss without a write", %{cache: cache} do
    middleware = fn _, _, _ -> flunk("not expected") end

    assert {:error, "boom"} ==
             CachexProvider.get_or_store(cache, "key", fn -> {:error, "boom"} end, middleware)

    assert %{hits: 0, misses: 1, writes: 0} = CacheStats.snapshot(cache)
  end

  test "get counts its own hits and misses", %{cache: cache} do
    assert nil == CachexProvider.get(cache, "key")
    CachexProvider.store(cache, "key", {:ok, 1})
    assert {:ok, 1} == CachexProvider.get(cache, "key")

    assert %{get_hits: 1, get_misses: 1, hits: 0, misses: 0, writes: 1} =
             CacheStats.snapshot(cache)
  end

  test "a value over the size cap is counted as oversized, not as a write", %{cache: cache} do
    CachexProvider.store(cache, "key", {:ok, :crypto.strong_rand_bytes(600_000)})

    assert nil == CachexProvider.get(cache, "key")
    assert %{writes: 0, writes_oversized: 1} = CacheStats.snapshot(cache)
  end

  test "a caller that finds the key locked is counted as one lock wait", %{cache: cache} do
    middleware = fn _, _, _ -> flunk("not expected") end
    test_pid = self()

    holder =
      Task.async(fn ->
        CachexProvider.get_or_store(
          cache,
          "key",
          fn ->
            send(test_pid, :holder_computing)

            receive do
              :finish -> {:ok, :from_holder}
            end
          end,
          middleware
        )
      end)

    assert_receive :holder_computing

    waiter =
      Task.async(fn ->
        CachexProvider.get_or_store(cache, "key", fn -> {:ok, :from_waiter} end, middleware)
      end)

    # The waiter polls several times while the holder computes, the wait is
    # still counted once
    assert Sanbase.TestHelpers.eventually(fn ->
             CacheStats.snapshot(cache).lock_waits == 1
           end)

    send(holder.pid, :finish)

    assert {:ok, :from_holder} == Task.await(holder)
    assert {:ok, :from_holder} == Task.await(waiter)
    assert %{lock_waits: 1, lock_timeouts: 0, misses: 2, writes: 1} = CacheStats.snapshot(cache)
  end
end

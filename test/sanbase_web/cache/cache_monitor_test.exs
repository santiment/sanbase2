defmodule SanbaseWeb.Graphql.CacheMonitorTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias SanbaseWeb.Graphql.CachexProvider
  alias SanbaseWeb.Graphql.CacheMonitor

  setup do
    cache = :"cache_monitor_test_#{System.unique_integer([:positive])}"
    # Supervised, so the cache is shut down cleanly after the test (killing it
    # made its linked processes log "terminating ... killed")
    start_supervised!(CachexProvider.child_spec(name: cache, id: cache))

    %{cache: cache}
  end

  test "periodically logs entries, table memory and payload size", %{cache: cache} do
    CachexProvider.store(cache, "k1", {:ok, "some value"})
    CachexProvider.store(cache, "k2", {:ok, "another value"})

    log =
      capture_log(fn ->
        {:ok, pid} =
          CacheMonitor.start_link(
            name: :"#{cache}_monitor",
            cache: cache,
            interval: 50
          )

        Process.sleep(150)
        GenServer.stop(pid)
      end)

    assert log =~ "GraphQL cache stats: entries=2"
    assert log =~ "table_memory_mb="
    assert log =~ "payload_mb="
  end

  test "logs the cache events since the previous tick", %{cache: cache} do
    middleware = fn _, _, _ -> flunk("not expected") end

    # Before the monitor starts: must not be part of its first tick
    CachexProvider.get_or_store(cache, "before", fn -> {:ok, 0} end, middleware)

    {:ok, pid} =
      CacheMonitor.start_link(
        name: :"#{cache}_monitor",
        cache: cache,
        # Ticks are sent by hand, so the test controls what each one covers
        interval: :timer.hours(1)
      )

    CachexProvider.get_or_store(cache, "k1", fn -> {:ok, 1} end, middleware)
    CachexProvider.get_or_store(cache, "k1", fn -> {:ok, 1} end, middleware)
    CachexProvider.get_or_store(cache, "k1", fn -> {:ok, 1} end, middleware)

    first_tick =
      capture_log(fn ->
        send(pid, :check)
        _ = :sys.get_state(pid)
      end)

    assert first_tick =~ "hits=2 misses=1 hit_ratio=0.667 get_hits=0 get_misses=0"
    assert first_tick =~ "lock_waits=0 lock_timeouts=0 writes=1 writes_shed=0 writes_oversized=0"

    second_tick =
      capture_log(fn ->
        send(pid, :check)
        _ = :sys.get_state(pid)
      end)

    # Nothing happened since the first tick; no ratio without lookups
    assert second_tick =~ "hits=0 misses=0 get_hits=0"
    refute second_tick =~ "hit_ratio"

    GenServer.stop(pid)
  end

  test "sweeps the oldest entries when the payload exceeds the bound", %{cache: cache} do
    # ~100kb of incompressible payload per entry, 20 entries => ~2MB total
    for i <- 1..20 do
      CachexProvider.store(cache, "k_#{i}", {:ok, :crypto.strong_rand_bytes(100_000)})
      # Distinct :modified timestamps so the LRW order is deterministic
      Process.sleep(2)
    end

    assert 20 == CachexProvider.count(cache)

    log =
      capture_log(fn ->
        {:ok, pid} =
          CacheMonitor.start_link(
            name: :"#{cache}_monitor",
            cache: cache,
            interval: 50,
            # 1MB bound, ~half of what is stored
            max_payload_mb: 1
          )

        Process.sleep(150)
        GenServer.stop(pid)
      end)

    assert log =~ "exceeded the"
    assert log =~ "swept the oldest entries"

    count = CachexProvider.count(cache)
    assert count < 20

    # The sweep is LRW: the newest entries must survive, the oldest must go
    assert nil == CachexProvider.get(cache, "k_1")
    assert {:ok, _} = CachexProvider.get(cache, "k_20")

    # Payload is back under the bound
    assert CachexProvider.payload_bytes(cache) <= 1024 * 1024
  end

  test "does not crash when the cache table does not exist" do
    log =
      capture_log(fn ->
        {:ok, pid} =
          CacheMonitor.start_link(
            name: :cache_monitor_missing_test,
            cache: :nonexistent_cache_table,
            interval: 50
          )

        Process.sleep(150)
        GenServer.stop(pid)
      end)

    refute log =~ "GraphQL cache stats"
  end
end

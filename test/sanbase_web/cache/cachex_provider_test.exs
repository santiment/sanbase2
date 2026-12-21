defmodule SanbaseWeb.Graphql.CachexProviderTest do
  use SanbaseWeb.ConnCase, async: true

  import Sanbase.TestHelpers, only: [eventually: 1]

  alias SanbaseWeb.Graphql.CachexProvider, as: CacheProvider

  # Each test gets its own cache: processes a test spawns can still write to the
  # cache after the test ends, and with a shared name those writes would land in
  # the next test's cache.
  setup do
    n = System.unique_integer([:positive])
    cache = :"graphql_cache_test_cachex_#{n}"
    start_supervised!({CacheProvider, name: cache, id: :"graphql_cache_test_id_#{n}"})

    %{cache: cache}
  end

  # ---------------------------------------------------------------------------
  # get/2
  # ---------------------------------------------------------------------------

  test "get returns nil when key is not present", %{cache: cache} do
    assert nil == CacheProvider.get(cache, "missing_key")
  end

  test "get with a TTL tuple key and a plain key both resolve to the same stored entry", %{
    cache: cache
  } do
    CacheProvider.store(cache, {"ttl_key", 60}, {:ok, "hello"})
    assert {:ok, "hello"} == CacheProvider.get(cache, "ttl_key")
    assert {:ok, "hello"} == CacheProvider.get(cache, {"ttl_key", 60})
  end

  # ---------------------------------------------------------------------------
  # store/3
  # ---------------------------------------------------------------------------

  test "store then get returns the value", %{cache: cache} do
    CacheProvider.store(cache, {123_123, 60}, {:ok, "something"})
    assert {:ok, "something"} == CacheProvider.get(cache, 123_123)
  end

  test "store with a plain key (no TTL) works", %{cache: cache} do
    CacheProvider.store(cache, "plain_key", {:ok, 99})
    assert {:ok, 99} == CacheProvider.get(cache, "plain_key")
  end

  test "store does not cache error values", %{cache: cache} do
    CacheProvider.store(cache, "error_key", {:error, "boom"})
    assert nil == CacheProvider.get(cache, "error_key")
  end

  test "store does not cache nocache values and sets :do_not_cache_query in the caller", %{
    cache: cache
  } do
    CacheProvider.store(cache, "nocache_key", {:nocache, {:ok, "ignored"}})
    assert nil == CacheProvider.get(cache, "nocache_key")
    assert true == Process.get(:do_not_cache_query)
  end

  test "complex Elixir terms survive the encode/decode round-trip", %{cache: cache} do
    value = {:ok, %{name: "Alice", tags: [:a, :b], nested: %{x: {1, 2}}}}
    CacheProvider.store(cache, "complex_key", value)
    assert value == CacheProvider.get(cache, "complex_key")
  end

  # ---------------------------------------------------------------------------
  # count/1, clear_all/1, size/1
  # ---------------------------------------------------------------------------

  test "count returns 0 for an empty cache", %{cache: cache} do
    assert 0 == CacheProvider.count(cache)
  end

  test "count increases as values are stored, ignoring errors", %{cache: cache} do
    CacheProvider.store(cache, "ck1", {:ok, 1})
    CacheProvider.store(cache, "ck2", {:ok, 2})
    CacheProvider.store(cache, "ck_err", {:error, "oops"})
    assert 2 == CacheProvider.count(cache)
  end

  test "clear_all removes all entries", %{cache: cache} do
    CacheProvider.store(cache, "del1", {:ok, 1})
    CacheProvider.store(cache, "del2", {:ok, 2})
    CacheProvider.clear_all(cache)
    assert 0 == CacheProvider.count(cache)
    assert nil == CacheProvider.get(cache, "del1")
  end

  test "size returns a non-negative float", %{cache: cache} do
    size = CacheProvider.size(cache)
    assert is_float(size) and size >= 0.0
  end

  # ---------------------------------------------------------------------------
  # get_or_store/4 — basic single-caller behaviour
  # ---------------------------------------------------------------------------

  test "get_or_store returns {:ok, value} and caches it", %{cache: cache} do
    result = CacheProvider.get_or_store(cache, "ok_key", fn -> {:ok, 42} end, & &1)
    assert {:ok, 42} == result
    # Second call hits the cache, function is not called again
    assert {:ok, 42} == CacheProvider.get(cache, "ok_key")
  end

  test "get_or_store returns {:error, reason} and does not cache it", %{cache: cache} do
    result =
      CacheProvider.get_or_store(cache, "err_key", fn -> {:error, "oops"} end, & &1)

    assert {:error, "oops"} == result
    assert nil == CacheProvider.get(cache, "err_key")
  end

  test "an exception in the resolver is returned as an error and reported", %{cache: cache} do
    Sanbase.MimicHelpers.stub_mocks([
      {Sentry, [], [capture_exception: fn _, _ -> {:ok, ""} end]}
    ])

    {result, _log} =
      ExUnit.CaptureLog.with_log(fn ->
        CacheProvider.get_or_store(cache, "raise_key", fn -> raise "boom" end, & &1)
      end)

    assert {:error, "boom"} == result
    assert nil == CacheProvider.get(cache, "raise_key")

    assert [[%RuntimeError{message: "boom"}, opts]] =
             Sanbase.MimicHelpers.calls(Sentry, :capture_exception, 2)

    assert opts[:tags] == %{area: "graphql_cache"}
  end

  test "an expected metric error is returned and not reported", %{cache: cache} do
    Sanbase.MimicHelpers.stub_mocks([
      {Sentry, [], [capture_exception: fn _, _ -> {:ok, ""} end]}
    ])

    result =
      CacheProvider.get_or_store(
        cache,
        "catchable_key",
        fn -> raise Sanbase.Metric.CatchableError, message: "not available" end,
        & &1
      )

    assert {:error, "not available"} == result
    refute Sanbase.MimicHelpers.called?(Sentry, :capture_exception, [:_, :_])
  end

  test "get_or_store returns {:ok, value} for nocache and does not cache it", %{cache: cache} do
    result =
      CacheProvider.get_or_store(cache, "nc_key", fn -> {:nocache, {:ok, "raw"}} end, & &1)

    assert {:ok, "raw"} == result
    assert nil == CacheProvider.get(cache, "nc_key")
  end

  test "get_or_store nocache sets :do_not_cache_query in the calling process", %{cache: cache} do
    CacheProvider.get_or_store(cache, "nc_flag", fn -> {:nocache, {:ok, "v"}} end, & &1)
    assert true == Process.get(:do_not_cache_query)
  end

  test "get_or_store middleware tuple calls the second function and does not cache", %{
    cache: cache
  } do
    test_pid = self()

    CacheProvider.get_or_store(
      cache,
      "mw_key",
      fn ->
        send(test_pid, :func_called)
        {:middleware, "arg2", "arg3"}
      end,
      fn _, _, _ ->
        send(test_pid, :middleware_called)
        {:ok, "Hello"}
      end
    )

    assert_receive :func_called
    assert_receive :middleware_called
    # Not cached — second call triggers both functions again
    CacheProvider.get_or_store(
      cache,
      "mw_key",
      fn ->
        send(test_pid, :func_called)
        {:middleware, "arg2", "arg3"}
      end,
      fn _, _, _ ->
        send(test_pid, :middleware_called)
        {:ok, "Hello"}
      end
    )

    assert_receive :func_called
    assert_receive :middleware_called
  end

  test "get_or_store with a {key, ttl} tuple stores and retrieves under the plain key", %{
    cache: cache
  } do
    result =
      CacheProvider.get_or_store(
        cache,
        {"ttl_gs_key", 60},
        fn -> {:ok, "stored"} end,
        & &1
      )

    assert {:ok, "stored"} == result
    assert {:ok, "stored"} == CacheProvider.get(cache, "ttl_gs_key")
  end

  # ---------------------------------------------------------------------------
  # get_or_store/4 — concurrent
  #
  # The computation runs in the caller process, so a gated computation (see
  # gated_computation/2) reports the lock winner's pid in {:started, pid} and
  # blocks there until the test sends it :release. The test releases it only
  # after every other caller has hit the lock (await_polling/1), so the tests
  # do not depend on sleeps being long enough.
  # ---------------------------------------------------------------------------

  test "only one computation runs when the same key is requested concurrently", %{cache: cache} do
    test_pid = self()
    compute = gated_computation(test_pid, fn -> {:ok, "result"} end)
    pids = spawn_callers(10, cache, :dedup_key, compute)

    assert_receive {:started, winner}, 5000
    await_polling(pids -- [winner])
    send(winner, :release)

    assert collect_results(10) == List.duplicate({:ok, "result"}, 10)
    assert count_received(:computed) == 1
  end

  test "a caller that arrives mid-computation is deduplicated rather than spawning a new computation",
       %{cache: cache} do
    test_pid = self()
    compute = gated_computation(test_pid, fn -> {:ok, "result"} end)
    [first] = spawn_callers(1, cache, :mid_key, compute)

    assert_receive {:started, ^first}, 5000

    # The second caller arrives while the first computation is in flight. Its
    # computation would report :computed if it ran.
    [second] = spawn_callers(1, cache, :mid_key, compute)
    await_polling([second])
    send(first, :release)

    assert collect_results(2) == [{:ok, "result"}, {:ok, "result"}]
    assert count_received(:computed) == 1
  end

  test "computations for different keys run in parallel without blocking each other", %{
    cache: cache
  } do
    test_pid = self()

    [a] =
      spawn_callers(1, cache, :parallel_key_a, gated_computation(test_pid, fn -> {:ok, :a} end))

    [b] =
      spawn_callers(1, cache, :parallel_key_b, gated_computation(test_pid, fn -> {:ok, :b} end))

    # Both computations start before either is released: they run at the same time
    assert_receive {:started, ^a}, 5000
    assert_receive {:started, ^b}, 5000
    send(a, :release)
    send(b, :release)

    assert Enum.sort(collect_results(2)) == [{:ok, :a}, {:ok, :b}]
  end

  # ---------------------------------------------------------------------------
  # get_or_store/4 — concurrent: error, nocache and exception paths
  #
  # Nothing is cached, so each caller waiting on the lock takes it in turn,
  # finds no value and computes again: n callers run the computation n times.
  # ---------------------------------------------------------------------------

  test "when the computation errors, all concurrent callers receive the error", %{cache: cache} do
    test_pid = self()
    n = 5
    compute = gated_computation(test_pid, fn -> {:error, "transient failure"} end)
    pids = spawn_callers(n, cache, :concurrent_error_key, compute)

    assert_receive {:started, winner}, 5000
    await_polling(pids -- [winner])
    send(winner, :release)

    # The waiters get the holder's error instead of computing one after another
    assert collect_results(n) == List.duplicate({:error, "transient failure"}, n)
    assert count_received(:computed) == 1
    assert nil == CacheProvider.get(cache, :concurrent_error_key)
  end

  test "an error result is not cached — the next call retries the computation", %{cache: cache} do
    test_pid = self()
    n = 3
    compute = gated_computation(test_pid, fn -> {:error, "down"} end)
    pids = spawn_callers(n, cache, :retry_after_error_key, compute)

    assert_receive {:started, winner}, 5000
    await_polling(pids -- [winner])
    send(winner, :release)
    assert collect_results(n) == List.duplicate({:error, "down"}, n)

    # Fresh call after the error wave — must trigger a new computation
    result =
      CacheProvider.get_or_store(
        cache,
        :retry_after_error_key,
        fn ->
          send(test_pid, :retried)
          {:ok, "recovered"}
        end,
        & &1
      )

    assert_received :retried
    assert {:ok, "recovered"} == result
  end

  test "when the computation returns nocache, all concurrent callers get {:ok, value} but nothing is cached",
       %{cache: cache} do
    test_pid = self()
    n = 5
    compute = gated_computation(test_pid, fn -> {:nocache, {:ok, "ephemeral"}} end)
    pids = spawn_callers(n, cache, :concurrent_nocache_key, compute)

    assert_receive {:started, winner}, 5000
    await_polling(pids -- [winner])
    send(winner, :release)

    assert collect_results(n) == List.duplicate({:ok, "ephemeral"}, n)
    assert count_received(:computed) == n
    assert nil == CacheProvider.get(cache, :concurrent_nocache_key)
  end

  test "a nocache result is not cached — the next call retries the computation", %{cache: cache} do
    test_pid = self()
    n = 3
    compute = gated_computation(test_pid, fn -> {:nocache, {:ok, "skip me"}} end)
    pids = spawn_callers(n, cache, :retry_after_nocache_key, compute)

    assert_receive {:started, winner}, 5000
    await_polling(pids -- [winner])
    send(winner, :release)
    assert collect_results(n) == List.duplicate({:ok, "skip me"}, n)

    result =
      CacheProvider.get_or_store(
        cache,
        :retry_after_nocache_key,
        fn ->
          send(test_pid, :retried)
          {:ok, "now cached"}
        end,
        & &1
      )

    assert_received :retried
    assert {:ok, "now cached"} == result
    assert {:ok, "now cached"} == CacheProvider.get(cache, :retry_after_nocache_key)
  end

  test "when the computation raises, all concurrent callers receive an error tuple", %{
    cache: cache
  } do
    test_pid = self()
    n = 5
    compute = gated_computation(test_pid, fn -> raise "something went wrong" end)
    pids = spawn_callers(n, cache, :concurrent_raise_key, compute)

    assert_receive {:started, winner}, 5000
    await_polling(pids -- [winner])
    send(winner, :release)

    # An exception message is not shared with the waiters (it may contain
    # the caller's data), so each of them computes and fails on its own
    assert collect_results(n) == List.duplicate({:error, "something went wrong"}, n)
    assert count_received(:computed) == n
    assert nil == CacheProvider.get(cache, :concurrent_raise_key)
  end

  test "after a raised exception, the next call retries the computation", %{cache: cache} do
    test_pid = self()

    assert {:error, "crash"} ==
             CacheProvider.get_or_store(
               cache,
               :raise_then_retry_key,
               fn -> raise "crash" end,
               & &1
             )

    result =
      CacheProvider.get_or_store(
        cache,
        :raise_then_retry_key,
        fn ->
          send(test_pid, :retried)
          {:ok, "success after crash"}
        end,
        & &1
      )

    assert_received :retried
    assert {:ok, "success after crash"} == result
  end

  test "a value that is too big to cache is computed once for all concurrent callers", %{
    cache: cache
  } do
    test_pid = self()
    n = 5
    # Incompressible and over the size cap
    value = {:ok, :crypto.strong_rand_bytes(600_000)}
    compute = gated_computation(test_pid, fn -> value end)
    pids = spawn_callers(n, cache, :concurrent_oversized_key, compute)

    assert_receive {:started, winner}, 5000
    await_polling(pids -- [winner])
    send(winner, :release)

    assert collect_results(n) == List.duplicate(value, n)
    assert count_received(:computed) == 1
    assert nil == CacheProvider.get(cache, :concurrent_oversized_key)
  end

  test "waiting for the holder leaves nothing in the caller's mailbox", %{cache: cache} do
    test_pid = self()

    for {result, key} <- [
          {{:ok, "cached"}, :mailbox_ok_key},
          {{:error, "failed"}, :mailbox_error_key},
          {{:nocache, {:ok, "not cached"}}, :mailbox_nocache_key}
        ] do
      compute = gated_computation(test_pid, fn -> result end)
      [winner_or_waiter_1, winner_or_waiter_2] = spawn_mailbox_reporters(2, cache, key, compute)

      assert_receive {:started, winner}, 5000
      [waiter] = [winner_or_waiter_1, winner_or_waiter_2] -- [winner]
      await_polling([waiter])
      send(winner, :release)

      assert_receive {:mailbox, ^waiter, 0}, 5000
      assert_receive {:mailbox, ^winner, 0}, 5000
    end
  end

  test "when the holder is killed, a waiter takes over and computes the value", %{cache: cache} do
    test_pid = self()
    compute = gated_computation(test_pid, fn -> {:ok, "from the survivor"} end)
    pids = spawn_callers(2, cache, :holder_killed_key, compute)

    assert_receive {:started, winner}, 5000
    [waiter] = pids -- [winner]
    await_polling([waiter])

    ref = Process.monitor(winner)
    Process.exit(winner, :kill)
    assert_receive {:DOWN, ^ref, :process, ^winner, :killed}

    # No message comes from a dead holder: the waiter finds the lock free on
    # its next periodic check
    assert_receive {:result, {:ok, "from the survivor"}}, 5000
    assert {:ok, "from the survivor"} == CacheProvider.get(cache, :holder_killed_key)
  end

  test "stopping the cache also stops the registry of its waiters" do
    cache = :"graphql_cache_test_stop_#{System.unique_integer([:positive])}"
    {:ok, supervisor} = start_supervised({CacheProvider, name: cache, id: cache})

    assert supervisor == Process.whereis(CacheProvider.supervisor_name(cache))
    assert is_pid(Process.whereis(:"#{cache}_waiters"))

    stop_supervised!(cache)

    assert nil == Process.whereis(cache)
    assert nil == Process.whereis(:"#{cache}_waiters")
  end

  # ---------------------------------------------------------------------------
  # get_or_store/4 — fallback execution context
  #
  # These tests guard against regressing back to `Cachex.fetch`, where the
  # fallback runs inside the Courier worker process instead of the caller.
  # That breaks Absinthe.Dataloader batching (loader is process-scoped) and
  # any process-dict signals the caller has set.
  # ---------------------------------------------------------------------------

  test "get_or_store runs the fallback in the caller process (not a Cachex worker)", %{
    cache: cache
  } do
    caller_pid = self()

    CacheProvider.get_or_store(
      cache,
      "fallback_caller_pid_key",
      fn ->
        send(caller_pid, {:fallback_ran_in, self()})
        {:ok, "v"}
      end,
      & &1
    )

    assert_receive {:fallback_ran_in, fallback_pid}, 1000

    assert fallback_pid == caller_pid,
           "fallback ran in #{inspect(fallback_pid)} but caller is #{inspect(caller_pid)} — " <>
             "Cachex.fetch would dispatch through Courier and break Dataloader batching"
  end

  test "get_or_store fallback observes the caller's process dictionary", %{cache: cache} do
    Process.put(:caller_marker, :i_was_set_by_caller)

    result =
      CacheProvider.get_or_store(
        cache,
        "fallback_pdict_key",
        fn -> {:ok, Process.get(:caller_marker)} end,
        & &1
      )

    assert {:ok, :i_was_set_by_caller} == result
  end

  # ---------------------------------------------------------------------------
  # configuration: default_ttl_seconds, reclaim, max_entries, limit_check_interval_ms
  # ---------------------------------------------------------------------------

  describe "configuration" do
    test "uses custom default_ttl_seconds when provided and entry expires after TTL" do
      name = :cachex_config_ttl_test
      id = :cachex_config_ttl_id

      start_supervised!({CacheProvider, name: name, id: id, default_ttl_seconds: 1})

      CacheProvider.store(name, "expiring_key", {:ok, "v"})
      assert {:ok, "v"} == CacheProvider.get(name, "expiring_key")

      assert eventually(fn -> CacheProvider.get(name, "expiring_key") == nil end)
    end

    test "uses custom reclaim when provided and limit hook prunes to max_entries minus reclaim" do
      name = :cachex_config_reclaim_test
      id = :cachex_config_reclaim_id

      start_supervised!({CacheProvider, name: name, id: id, max_entries: 5, reclaim: 0.4})

      for i <- 1..15 do
        CacheProvider.store(name, "key_#{i}", {:ok, i})
      end

      # Bound enforcement prunes in a spawned single-flight process; poll
      # until it brings the count within the bound. Depending on how the
      # pruner interleaves with the writes the final count lands anywhere
      # between max_entries - reclaim (3) and max_entries (5).
      assert eventually(fn -> CacheProvider.count(name) <= 5 end),
             "expected count <= 5 after pruning, got #{CacheProvider.count(name)}"
    end

    test "uses defaults when no config params are provided", %{cache: cache} do
      CacheProvider.store(cache, "default_ttl_key", {:ok, "v"})
      assert {:ok, "v"} == CacheProvider.get(cache, "default_ttl_key")
    end
  end

  # A computation for get_or_store/4. Every run sends :computed to the test
  # and returns `result_fun.()`. The first run first sends {:started, pid} and
  # blocks until it receives :release, holding the key's lock; later runs
  # (callers retrying after an uncached result) go straight through.
  defp gated_computation(test_pid, result_fun) do
    first? = :atomics.new(1, [])

    fn ->
      if :atomics.compare_exchange(first?, 1, 0, 1) == :ok do
        send(test_pid, {:started, self()})
        receive do: (:release -> :ok)
      end

      send(test_pid, :computed)
      result_fun.()
    end
  end

  # `n` processes that call get_or_store/4 and send {:result, result} to the test
  defp spawn_callers(n, cache, key, compute) do
    test_pid = self()

    for _ <- 1..n do
      spawn(fn ->
        send(test_pid, {:result, CacheProvider.get_or_store(cache, key, compute, & &1)})
      end)
    end
  end

  # Like spawn_callers/4, but each process reports how many messages are left
  # in its mailbox after get_or_store/4 returned
  defp spawn_mailbox_reporters(n, cache, key, compute) do
    test_pid = self()

    for _ <- 1..n do
      spawn(fn ->
        CacheProvider.get_or_store(cache, key, compute, & &1)
        {:message_queue_len, len} = Process.info(self(), :message_queue_len)
        send(test_pid, {:mailbox, self(), len})
      end)
    end
  end

  defp collect_results(n) do
    for _ <- 1..n do
      assert_receive {:result, result}, 5000
      result
    end
  end

  # Waits until each of `pids` lost the lock and waits for the holder's
  # message (see receive_outcome/2 in CachexProvider)
  defp await_polling(pids) do
    assert eventually(fn ->
             Enum.all?(pids, fn pid ->
               Process.info(pid, [:current_function, :status]) == [
                 current_function: {CacheProvider, :receive_outcome, 2},
                 status: :waiting
               ]
             end)
           end),
           "callers did not reach the lock: " <>
             inspect(Enum.map(pids, &Process.info(&1, :current_function)))
  end

  # How many `message`s are in the mailbox, without waiting
  defp count_received(message) do
    receive do
      ^message -> 1 + count_received(message)
    after
      0 -> 0
    end
  end

  # ---------------------------------------------------------------------------
  # observability
  # ---------------------------------------------------------------------------

  describe "payload_bytes/1" do
    test "sums the compressed byte size of all stored values", %{cache: cache} do
      assert 0 == CacheProvider.payload_bytes(cache)

      CacheProvider.store(cache, "pb_1", {:ok, "some value"})
      CacheProvider.store(cache, "pb_2", {:ok, %{a: 1, b: [2, 3]}})

      bytes = CacheProvider.payload_bytes(cache)
      # Exactly the sum of the two encoded values — small but non-zero,
      # and strictly smaller than what a 1kb payload would produce
      assert bytes > 0 and bytes < 1000
    end
  end

  # ---------------------------------------------------------------------------
  # oversized values — entries whose compressed size exceeds the cap are not
  # cached, protecting the memory bound that max_entries alone cannot express
  # ---------------------------------------------------------------------------

  describe "oversized values" do
    # ~1MB of random bytes; random data does not compress below the 500kb cap
    defp oversized_value(), do: {:ok, :crypto.strong_rand_bytes(1_000_000)}

    test "store does not cache values whose compressed size exceeds the cap", %{cache: cache} do
      CacheProvider.store(cache, "huge_key", oversized_value())
      assert nil == CacheProvider.get(cache, "huge_key")
    end

    test "get_or_store returns an oversized value without caching it", %{cache: cache} do
      value = oversized_value()
      counter = :counters.new(1, [])

      compute = fn ->
        :counters.add(counter, 1, 1)
        value
      end

      assert value == CacheProvider.get_or_store(cache, "huge_gos_key", compute, & &1)
      assert nil == CacheProvider.get(cache, "huge_gos_key")

      # Not cached, so a second call computes again
      assert value == CacheProvider.get_or_store(cache, "huge_gos_key", compute, & &1)
      assert 2 == :counters.get(counter, 1)
    end
  end
end

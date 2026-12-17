defmodule Sanbase.Cache.RehydratingCacheTest do
  # `Sanbase.Cache.RehydratingCache` registers itself under a fixed name
  # (`:__rehydrating_cache__`), and its store/task supervisor are similarly
  # fixed-named. Two instances cannot coexist, so this file runs serially.
  use ExUnit.Case, async: false

  import Sanbase.TestHelpers, only: [eventually: 1]

  alias Sanbase.Cache.RehydratingCache

  @task_supervisor Sanbase.Cache.RehydratingCache.TaskSupervisor

  setup context do
    # Fresh supervisor per test. No manual `stop_supervised` needed: ExUnit tracks
    # everything started via `start_supervised!/1` under a test-owned supervisor
    # and shuts them down in reverse start order when the test exits (pass, fail,
    # or crash). That tears down the RC GenServer, its ConCache store, and the
    # Task.Supervisor — so no state (or in-progress task child) survives into the
    # next test.
    #
    # Tests tune timing/limits via tags (e.g. `@tag run_interval: 20`,
    # `@tag unused_key_pause_ms: 0`); anything untagged uses the production
    # defaults baked into the module.
    opts =
      context
      |> Map.take([
        :run_interval,
        :function_runtime_timeout,
        :unused_key_pause_ms,
        :unused_key_drop_ms,
        :max_spawns_per_run
      ])
      |> Enum.to_list()

    # `@tag fake_clock: true` gives the cache a clock that only moves when the
    # test calls advance/2, so tests of second-granularity timings (refresh,
    # backoff, pause, drop) do not sleep through real seconds.
    {opts, clock_context} =
      if context[:fake_clock] do
        clock = :atomics.new(1, signed: true)
        :atomics.put(clock, 1, System.system_time(:second))
        {[clock: fn -> :atomics.get(clock, 1) end] ++ opts, %{clock: clock}}
      else
        {opts, %{}}
      end

    start_supervised!({Sanbase.Cache.RehydratingCache.Supervisor, opts})
    clock_context
  end

  describe "register_function/5 + get/2" do
    test "happy path: registered function result is returned" do
      key = {:rc_test, :happy_path}
      :ok = RehydratingCache.register_function(fn -> {:ok, 42} end, key, 60, 30)

      assert {:ok, 42} = RehydratingCache.get(key, 2_000)
    end

    test "returns :not_registered when key is missing" do
      assert {:error, :not_registered} =
               RehydratingCache.get({:rc_test, :missing}, 500)
    end

    test "duplicate registration returns {:error, :already_registered}" do
      key = {:rc_test, :dup}
      :ok = RehydratingCache.register_function(fn -> {:ok, 1} end, key, 60, 30)

      assert {:error, :already_registered} =
               RehydratingCache.register_function(fn -> {:ok, 2} end, key, 60, 30)
    end
  end

  describe "refresh" do
    @tag fake_clock: true
    test "re-evaluates the function after refresh_time_delta when :run fires", %{clock: clock} do
      key = {:rc_test, :refresh}
      counter = :counters.new(1, [])

      fun = fn ->
        :ok = :counters.add(counter, 1, 1)
        {:ok, :counters.get(counter, 1)}
      end

      # refresh_time_delta = 1s (smallest allowed by the guard `delta < ttl`)
      :ok = RehydratingCache.register_function(fun, key, 60, 1)

      assert {:ok, 1} = RehydratingCache.get(key, 2_000)

      # Not due yet
      tick()
      assert :counters.get(counter, 1) == 1

      # Move past refresh_time_delta, then run a tick so the test does not
      # depend on the 20s internal interval
      advance(clock, 1)
      tick()
      assert RehydratingCache.get(key, 100) == {:ok, 2}
    end
  end

  describe "failure handling" do
    @tag capture_log: true
    test "task crash transitions progress to :failed and the function reruns on next :run" do
      key = {:rc_test, :fail_then_succeed}
      # Flip after the first crash so the retry succeeds.
      agent = start_supervised!({Agent, fn -> :crash end})

      fun = fn ->
        case Agent.get_and_update(agent, fn
               :crash -> {:crash, :ok}
               :ok -> {:ok, :ok}
             end) do
          :crash -> raise "boom"
          :ok -> {:ok, :recovered}
        end
      end

      :ok = RehydratingCache.register_function(fun, key, 60, 30)

      # First attempt dies. The waiting caller is freed with an error — either
      # the crash reply (if it was already parked) or a plain timeout (if it
      # arrived after the crash was recorded). Both are acceptable here.
      assert {:error, _} = RehydratingCache.get(key, 300)

      # Trigger a manual :run so the retry fires without waiting for the 20s tick.
      send(RehydratingCache.name(), :run)

      assert eventually(fn ->
               RehydratingCache.get(key, 200) == {:ok, :recovered}
             end)
    end
  end

  describe "concurrent get while computation is in progress" do
    test "multiple callers are served the same result" do
      key = {:rc_test, :concurrent}
      parent = self()

      fun = fn ->
        # Signal that the task started, then sleep so both gets land in the
        # waiting list before the result is produced.
        send(parent, :task_started)
        Process.sleep(200)
        {:ok, :shared_value}
      end

      :ok = RehydratingCache.register_function(fun, key, 60, 30)
      assert_receive :task_started, 1_000

      t1 = Task.async(fn -> RehydratingCache.get(key, 2_000) end)
      t2 = Task.async(fn -> RehydratingCache.get(key, 2_000) end)

      assert Task.await(t1, 3_000) == {:ok, :shared_value}
      assert Task.await(t2, 3_000) == {:ok, :shared_value}
    end
  end

  describe "waiting-list timeout" do
    test "get/2 returns {:error, :timeout} when the task stalls past the caller timeout" do
      key = {:rc_test, :stalled}

      fun = fn ->
        Process.sleep(:infinity)
      end

      :ok = RehydratingCache.register_function(fun, key, 60, 30)

      assert {:error, :timeout} = RehydratingCache.get(key, 150)
    end
  end

  describe ":nocache passthrough" do
    test "{:nocache, {:ok, value}} is exposed when return_nocache: true" do
      key = {:rc_test, :nocache}
      :ok = RehydratingCache.register_function(fn -> {:nocache, {:ok, :fresh}} end, key, 60, 30)

      assert {:nocache, {:ok, :fresh}} =
               RehydratingCache.get(key, 2_000, return_nocache: true)
    end

    test "{:nocache, {:ok, value}} collapses to {:ok, value} by default" do
      key = {:rc_test, :nocache_default}
      :ok = RehydratingCache.register_function(fn -> {:nocache, {:ok, :fresh}} end, key, 60, 30)

      assert {:ok, :fresh} = RehydratingCache.get(key, 2_000)
    end
  end

  describe "no duplicate spawns" do
    @tag run_interval: 20
    test "a slow function is not re-spawned while it is still in progress" do
      # Register several functions whose in-progress markers used to be dropped
      # by the do_run accumulator bug, causing a fresh task to be spawned on
      # every tick while the previous one was still running. Each function blocks
      # until released, so many 20ms ticks fire while it is in progress; each
      # function must still start exactly once.
      test_pid = self()
      keys = for i <- 1..3, do: {:rc_test, :no_dup, i}
      counters = Map.new(keys, fn key -> {key, :counters.new(1, [])} end)

      Enum.each(keys, fn key ->
        counter = counters[key]

        fun = fn ->
          :ok = :counters.add(counter, 1, 1)
          send(test_pid, {:started, key, self()})
          receive do: (:release -> :ok)
          {:ok, key}
        end

        # Large refresh_time_delta so no legitimate refresh happens during the test.
        :ok = RehydratingCache.register_function(fun, key, 300, 250)
      end)

      pids =
        for key <- keys do
          assert_receive {:started, ^key, pid}, 1_000
          pid
        end

      # Under the bug each key would be spawned again on every one of these ticks
      Process.sleep(200)
      Enum.each(pids, &send(&1, :release))

      Enum.each(keys, fn key ->
        assert {:ok, ^key} = RehydratingCache.get(key, 1_000)
        assert :counters.get(counters[key], 1) == 1
      end)
    end
  end

  describe "error result delivery" do
    test "an error result is delivered to a waiting caller promptly" do
      key = {:rc_test, :error_reply}

      fun = fn ->
        Process.sleep(100)
        {:error, :boom}
      end

      :ok = RehydratingCache.register_function(fun, key, 60, 30)

      # Before the fix this blocked until the caller's own timeout (returning
      # {:error, :timeout}); now the error is forwarded as soon as it is produced.
      assert {:error, :boom} = RehydratingCache.get(key, 2_000)
    end
  end

  describe "retry cadence" do
    @tag run_interval: 20
    test "a persistently :nocache function is re-run on every tick" do
      key = {:rc_test, :nocache_every_tick}
      counter = :counters.new(1, [])

      fun = fn ->
        :ok = :counters.add(counter, 1, 1)
        {:nocache, {:ok, :partial}}
      end

      :ok = RehydratingCache.register_function(fun, key, 60, 30)

      # :nocache means "retry on the next tick" with no backoff, so with a 20ms
      # run interval the fun keeps rerunning. The stored partial keeps being
      # served meanwhile.
      assert eventually(fn -> :counters.get(counter, 1) >= 10 end),
             "expected :nocache to retry on every tick, got only #{:counters.get(counter, 1)} runs"

      assert {:nocache, {:ok, :partial}} = RehydratingCache.get(key, 200, return_nocache: true)
    end

    # The backoff starts from one run interval, at least 1s: with a 1s run
    # interval the delays are 1s, 2s, 4s, ... capped at refresh_time_delta. The
    # test drives the ticks itself and finishes before the first automatic one.
    @tag run_interval: 1_000
    @tag fake_clock: true
    @tag capture_log: true
    test "a persistently failing function is retried with backoff", %{clock: clock} do
      key = {:rc_test, :error_backoff}
      counter = :counters.new(1, [])

      fun = fn ->
        :ok = :counters.add(counter, 1, 1)
        {:error, :boom}
      end

      :ok = RehydratingCache.register_function(fun, key, 60, 5)
      tick()
      assert :counters.get(counter, 1) == 1

      # For each delay: one second short of it nothing runs, at the delay the
      # function runs again. The 4th delay (8s) is capped at refresh_time_delta (5s).
      for {delay, runs} <- [{1, 2}, {2, 3}, {4, 4}, {5, 5}, {5, 6}] do
        advance(clock, delay - 1)
        tick()
        assert :counters.get(counter, 1) == runs - 1, "ran before the #{delay}s backoff"

        advance(clock, 1)
        tick()
        assert :counters.get(counter, 1) == runs, "did not run after the #{delay}s backoff"
      end
    end

    @tag run_interval: 1_000
    @tag fake_clock: true
    @tag capture_log: true
    test "a :nocache result resets the error backoff", %{clock: clock} do
      key = {:rc_test, :backoff_reset}
      # Runs: 1st -> error, 2nd -> error, 3rd -> nocache (resets), 4th+ -> error.
      counter = :counters.new(1, [])

      fun = fn ->
        :ok = :counters.add(counter, 1, 1)

        case :counters.get(counter, 1) do
          3 -> {:nocache, {:ok, :partial}}
          _ -> {:error, :boom}
        end
      end

      # refresh_time_delta = 60 so the backoff cap does not mask growth
      :ok = RehydratingCache.register_function(fun, key, 120, 60)
      tick()
      assert :counters.get(counter, 1) == 1

      # Run 2 after a 1s backoff, run 3 after a 2s one
      advance(clock, 1)
      tick()
      assert :counters.get(counter, 1) == 2
      advance(clock, 2)
      tick()
      assert :counters.get(counter, 1) == 3

      # Run 3 returned :nocache, so run 4 comes on the next tick, with no delay
      tick()
      assert :counters.get(counter, 1) == 4

      # Run 4 failed, and the backoff starts over at 1s (without the reset it
      # would be 8s: the 3rd consecutive failure)
      tick()
      assert :counters.get(counter, 1) == 4
      advance(clock, 1)
      tick()
      assert :counters.get(counter, 1) == 5
    end
  end

  describe "unused key lifecycle" do
    @tag fake_clock: true
    @tag unused_key_pause_ms: 0
    test "stops refreshing a key that is no longer read", %{clock: clock} do
      key = {:rc_test, :pause_unused}
      counter = :counters.new(1, [])

      fun = fn ->
        :ok = :counters.add(counter, 1, 1)
        {:ok, :ran}
      end

      # Refresh every 1s, but the key counts as unused the moment it is not read.
      # It runs once at registration and, since the test never reads it again,
      # never refreshes.
      :ok = RehydratingCache.register_function(fun, key, 60, 1)
      tick()

      for _ <- 1..3 do
        advance(clock, 1)
        tick()
      end

      assert :counters.get(counter, 1) == 1
    end

    @tag fake_clock: true
    @tag unused_key_pause_ms: 0
    test "a read resumes a paused key and it recomputes promptly", %{clock: clock} do
      key = {:rc_test, :resume_paused}
      counter = :counters.new(1, [])

      fun = fn ->
        :ok = :counters.add(counter, 1, 1)
        {:ok, :counters.get(counter, 1)}
      end

      :ok = RehydratingCache.register_function(fun, key, 60, 1)
      tick()

      # Due again, but unread past the 0ms threshold, so it pauses instead
      advance(clock, 2)
      tick()
      assert :counters.get(counter, 1) == 1

      # A read serves the stored value AND resumes the key as immediately due,
      # so the recompute happens on the next tick rather than after a whole
      # refresh window. The clock does not move, so the read is still fresh
      # when the tick runs.
      assert {:ok, 1} = RehydratingCache.get(key, 200)
      tick()
      assert :counters.get(counter, 1) == 2
      assert {:ok, 2} = RehydratingCache.get(key, 200)
    end

    @tag fake_clock: true
    @tag unused_key_drop_ms: 0
    test "forgets a key that has been unread past the drop threshold", %{clock: clock} do
      key = {:rc_test, :drop_unused}
      # ttl 60 so the stored value would long outlive the drop if it were not
      # evicted - the read below must miss because of the drop, not a TTL lapse.
      :ok = RehydratingCache.register_function(fn -> {:ok, :v} end, key, 60, 30)
      tick()

      # Unread for a second, past the 0ms drop threshold
      advance(clock, 1)
      tick()

      # Dropping evicts the stored value too, so the read cannot be served from
      # the store and falls through to :not_registered.
      assert {:error, :not_registered} = RehydratingCache.get(key, 300)
    end
  end

  describe "spawn cap" do
    # Large run interval so ticks only fire when the test sends them manually.
    @tag run_interval: 3_600_000
    @tag fake_clock: true
    @tag max_spawns_per_run: 3
    test "caps the number of tasks started in a single run tick", %{clock: clock} do
      starts = :counters.new(1, [])
      keys = for i <- 1..6, do: {:rc_test, :cap, i}

      Enum.each(keys, fn key ->
        fun = fn ->
          :ok = :counters.add(starts, 1, 1)
          {:ok, :v}
        end

        # refresh_time_delta = 1 so every key becomes due 1s after registration.
        :ok = RehydratingCache.register_function(fun, key, 60, 1)
      end)

      # Each function runs once on registration.
      await_tasks()
      assert :counters.get(starts, 1) == 6

      # Make all six keys due, then drive exactly one run tick.
      advance(clock, 1)
      tick()

      # Only max_spawns_per_run (3) additional tasks may start in that tick.
      assert :counters.get(starts, 1) == 9
    end

    # Large run interval so ticks only fire manually; 0 runtime timeout makes
    # every in-progress task look "stuck" so restarts go through the cap.
    @tag run_interval: 3_600_000
    @tag fake_clock: true
    @tag function_runtime_timeout: 0
    @tag max_spawns_per_run: 3
    test "restarts of stuck tasks respect the spawn cap", %{clock: clock} do
      starts = :counters.new(1, [])
      keys = for i <- 1..6, do: {:rc_test, :stuck_cap, i}

      Enum.each(keys, fn key ->
        fun = fn ->
          :ok = :counters.add(starts, 1, 1)
          Process.sleep(60_000)
          {:ok, :v}
        end

        :ok = RehydratingCache.register_function(fun, key, 60, 30)
      end)

      # Each task starts once on registration and then blocks (stuck).
      assert eventually(fn -> :counters.get(starts, 1) == 6 end)

      # Advance a second so the 0ms runtime timeout marks them stuck, then drive
      # one tick. Without cap gating on the restart path all six would be killed
      # and respawned; with it only max_spawns_per_run (3) restart. The tick
      # starts its tasks before :sys.get_state returns.
      advance(clock, 1)
      send(RehydratingCache.name(), :run)
      _ = :sys.get_state(RehydratingCache.name())

      assert eventually(fn -> :counters.get(starts, 1) == 9 end)
      assert eventually(fn -> length(Task.Supervisor.children(@task_supervisor)) == 3 end)
      assert :counters.get(starts, 1) == 9
    end
  end

  describe "task results" do
    # A blocking function: reports {:started, run_number, task_pid} and returns
    # {:ok, run_number} once the test sends the task :release
    defp blocking_fun(test_pid) do
      counter = :counters.new(1, [])

      fn ->
        :ok = :counters.add(counter, 1, 1)
        n = :counters.get(counter, 1)
        send(test_pid, {:started, n, self()})
        receive do: (:release -> :ok)
        {:ok, n}
      end
    end

    @tag run_interval: 3_600_000
    test "a tick queued before a finished task's result does not run the function again" do
      key = {:rc_test, :tick_before_result}
      :ok = RehydratingCache.register_function(blocking_fun(self()), key, 600, 300)
      assert_receive {:started, 1, task}, 1_000

      # Queue a tick, then let the task send its result (behind the tick) and
      # exit, so the tick sees a dead task that is still marked :running
      cache = Process.whereis(RehydratingCache.name())
      :ok = :sys.suspend(cache)
      send(cache, :run)
      ref = Process.monitor(task)
      send(task, :release)
      assert_receive {:DOWN, ^ref, :process, ^task, :normal}, 1_000
      :ok = :sys.resume(cache)

      assert {:ok, 1} = RehydratingCache.get(key, 1_000)
      refute_received {:started, 2, _}
      assert %{status: :scheduled} = :sys.get_state(cache).entries[key].progress
    end

    @tag run_interval: 3_600_000
    test "a result from a task that is no longer tracked is ignored" do
      key = {:rc_test, :untracked_result}
      :ok = RehydratingCache.register_function(blocking_fun(self()), key, 600, 300)
      assert_receive {:started, 1, task}, 1_000

      # E.g. a task killed as stuck that sent its result just before the kill
      other_pid = spawn(fn -> :ok end)
      send(RehydratingCache.name(), {:store_result, key, other_pid, {:ok, :stale}})

      progress = :sys.get_state(RehydratingCache.name()).entries[key].progress
      assert %{status: :running, pid: ^task} = progress

      # The tracked task's result is the one stored
      send(task, :release)
      assert {:ok, 1} = RehydratingCache.get(key, 1_000)
    end

    test "supports {term, int} keys and TTLs above 86_400 seconds" do
      tuple_key = {:rc_tuple_key, 42}
      long_ttl_key = {:rc_long_ttl_key, :v1}

      :ok =
        RehydratingCache.register_function(fn -> {:ok, :from_tuple_key} end, tuple_key, 60, 30)

      assert {:ok, :from_tuple_key} = RehydratingCache.get(tuple_key, 2_000)

      :ok =
        RehydratingCache.register_function(
          fn -> {:ok, :from_long_ttl} end,
          long_ttl_key,
          100_000,
          50_000
        )

      assert {:ok, :from_long_ttl} = RehydratingCache.get(long_ttl_key, 2_000)
    end
  end

  # --- helpers ---

  # Move the fake clock (see the `fake_clock` tag in setup) forward
  defp advance(clock, seconds), do: :atomics.add(clock, 1, seconds)

  # Run one :run tick and wait until the tasks it started have finished and
  # their results are stored. Earlier tasks are awaited first, so the tick
  # starts from a settled state.
  defp tick() do
    await_tasks()
    send(RehydratingCache.name(), :run)
    _ = :sys.get_state(RehydratingCache.name())
    await_tasks()
  end

  # Wait until no computation task is running, then until the cache has handled
  # the results they sent before exiting
  defp await_tasks() do
    assert eventually(fn -> Task.Supervisor.children(@task_supervisor) == [] end)
    _ = :sys.get_state(RehydratingCache.name())
  end
end

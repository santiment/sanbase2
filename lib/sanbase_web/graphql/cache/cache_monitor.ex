defmodule SanbaseWeb.Graphql.CacheMonitor do
  @moduledoc """
  Periodically logs GraphQL cache statistics and enforces a byte-size bound.

  Every tick it logs:

      GraphQL cache stats: entries=152340 table_memory_mb=27.4 payload_mb=214.8
      hits=9120 misses=2210 hit_ratio=0.805 get_hits=310 get_misses=95
      lock_waits=42 lock_timeouts=0 writes=2150 writes_shed=0 writes_oversized=3

  (one line; the counters are the events since the previous tick, see
  `SanbaseWeb.Graphql.CacheStats`) and when the payload exceeds `:max_payload_mb`, it triggers an LRW sweep
  (`Cachex.prune/3`) that removes the oldest entries until the payload is
  back under the bound (with a margin), logging a warning with the
  before/after numbers.

  This complements `SanbaseWeb.Graphql.CachexBoundEnforcer`, which bounds the
  **entry count** synchronously on every write: a count bound alone cannot
  express a memory bound when entry sizes vary. Computing the payload size
  requires an O(n) table walk (~40ms per 200k entries; the compressed values are
  refc binaries invisible to `:ets.info(:memory)`), which is why this check
  is periodic rather than per-write.

  ## How much is swept per clean

  The sweep is proportional to the overshoot, not a fixed count:

      removed = entries - trunc(entries × max_bytes/payload_bytes × 0.9)

  i.e. the removed fraction is `1 - 0.9 × bound/payload`:

    * payload just over the bound  -> ~10% of entries (the 0.9 margin)
    * payload 1.1× over            -> ~18%
    * payload 2× over              -> ~55%

  Since the check runs every tick, the first trigger normally happens "just
  over" the bound, so a typical sweep removes 10-20% of entries, oldest
  first (LRW — entries are written once, so `:modified` order is insertion
  order). `Cachex.prune/3` purges expired entries first and credits them
  against the eviction quota, so live evictions are often fewer.

  Two deliberate properties:

    * The proportional target assumes roughly uniform entry sizes. When a
      few huge entries dominate the payload a single sweep may under- or
      over-shoot; the next tick corrects.
    * The sweep is uncapped on purpose: it restores the bound within one
      tick. A capped, gentler sweep would let the payload stay above the
      bound for several minutes during a spike — the wrong trade-off for an
      OOM guard.
  """

  use GenServer

  require Logger

  alias SanbaseWeb.Graphql.CacheStats
  alias SanbaseWeb.Graphql.CachexProvider

  @default_interval :timer.minutes(1)
  # Sweep below the bound by this margin so sweeps don't re-trigger every tick
  @sweep_margin 0.9

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl GenServer
  def init(opts) do
    state = %{
      cache: Keyword.get(opts, :cache, :graphql_cache),
      interval: Keyword.get(opts, :interval, @default_interval),
      max_payload_bytes:
        Keyword.get(opts, :max_payload_mb, CachexProvider.max_payload_mb()) * 1024 * 1024,
      counters: nil
    }

    state = %{state | counters: CacheStats.snapshot(state.cache)}

    schedule(state.interval)
    {:ok, state}
  end

  @impl GenServer
  def handle_info(:check, state) do
    # A failed check must not take the monitor down: it is the only thing
    # enforcing the byte-size bound, and the next tick can succeed.
    state =
      try do
        check(state)
      rescue
        e ->
          Logger.warning("GraphQL cache monitor check failed: #{Exception.message(e)}")
          state
      catch
        :exit, reason ->
          Logger.warning("GraphQL cache monitor check failed: #{inspect(reason)}")
          state
      end

    schedule(state.interval)
    {:noreply, state}
  end

  defp check(state) do
    case :ets.info(state.cache, :size) do
      :undefined ->
        state

      _entries ->
        payload_bytes = CachexProvider.payload_bytes(state.cache)
        # Read after the walk above (tens of ms on a big table), so the two
        # numbers describe the same moment as closely as possible.
        entries = :ets.info(state.cache, :size)
        counters = CacheStats.snapshot(state.cache)

        Logger.info(
          "GraphQL cache stats: entries=#{entries} " <>
            "table_memory_mb=#{CachexProvider.size(state.cache)} " <>
            "payload_mb=#{mb(payload_bytes)} " <>
            format_counters(CacheStats.diff(counters, state.counters))
        )

        # The counters are logged: remember that before the sweep, so a
        # failing sweep cannot make the next tick count them twice.
        state = %{state | counters: counters}

        if is_integer(entries) and payload_bytes > state.max_payload_bytes do
          sweep(state, entries, payload_bytes)
        end

        state
    end
  end

  # `hit_ratio` is of the resolver cache (hits / (hits + misses)); it is
  # left out of a tick without lookups.
  defp format_counters(counters) do
    Enum.map_join(CacheStats.events(), " ", fn
      :misses ->
        lookups = counters.hits + counters.misses

        ratio =
          if lookups > 0, do: " hit_ratio=#{Float.round(counters.hits / lookups, 3)}", else: ""

        "misses=#{counters.misses}" <> ratio

      event ->
        "#{event}=#{counters[event]}"
    end)
  end

  defp sweep(state, entries, payload_bytes) do
    keep_ratio = state.max_payload_bytes / payload_bytes * @sweep_margin
    # Cachex.prune/3 accepts only a positive size
    target_entries = max(trunc(entries * keep_ratio), 1)

    outcome =
      try do
        Cachex.prune(state.cache, target_entries, reclaim: 0.0)
      rescue
        e -> {:error, Exception.message(e)}
      catch
        :exit, reason -> {:error, reason}
      end

    case outcome do
      {:ok, _} ->
        # The payload after the sweep is not measured here: it needs a second
        # walk of the whole table, and the next tick logs it anyway.
        Logger.warning(
          "GraphQL cache payload #{mb(payload_bytes)} MB exceeded the " <>
            "#{mb(state.max_payload_bytes)} MB bound — swept the oldest entries: " <>
            "entries #{entries} -> #{:ets.info(state.cache, :size)}"
        )

      error ->
        Logger.warning(
          "GraphQL cache payload #{mb(payload_bytes)} MB exceeded the " <>
            "#{mb(state.max_payload_bytes)} MB bound, but the sweep failed: #{inspect(error)}"
        )
    end
  end

  defp mb(bytes), do: Float.round(bytes / (1024 * 1024), 2)

  defp schedule(interval) do
    Process.send_after(self(), :check, interval)
  end
end

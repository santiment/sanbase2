defmodule SanbaseWeb.Graphql.CachexProvider do
  @moduledoc """
  Cachex 4.x backed implementation of `SanbaseWeb.Graphql.CacheProvider`.

  Two hard-earned constraints shape this module (both caused production
  incidents when violated):

  1. The cache MUST be bounded. Cachex 4 removed the v3 `:limit`/`:policy`/
     `:reclaim` start options and silently ignores them, so passing them (as the
     first 4.x upgrade did) leaves the cache unbounded and OOM-kills the web
     pods. Neither built-in `Cachex.Limit.*` hook survives burst writes either —
     bound enforcement is done inline on the write path by
     `SanbaseWeb.Graphql.CachexBoundEnforcer` (see its moduledoc for details).
     A low-frequency `Cachex.Limit.Scheduled` hook remains as a backstop only.

  2. The `get_or_store/4` cache-miss function MUST run in the caller process.
     `Cachex.fetch/3` runs its fallback in a Courier-spawned worker, which
     breaks Absinthe Dataloader batching (`Dataloader.Ecto` batch keys embed
     the calling process pid) and loses process-dictionary signals like
     `:do_not_cache_query`. Stampede protection is instead done with per-key
     locks on Cachex's own Locksmith service via
     `SanbaseWeb.Graphql.CachexKeyLock` — no other caching library is involved.

  ## Concurrent callers of one missing key

  One caller takes the key's lock and computes the value. The others wait and
  are told the outcome by the holder (they register in a per-cache `Registry`
  and the holder messages them once it is done):

  | Holder's outcome | Cached | Waiters |
  | --- | --- | --- |
  | `{:ok, _}`, stored | yes | read it from the cache |
  | `{:ok, _}`, not stored (over the size cap, or the write was shed) | no | get the holder's value |
  | `{:error, _}` | no | get the holder's error |
  | unexpected exception | no | compute it themselves, one at a time |
  | `{:nocache, _}` | no | compute it themselves, one at a time |
  | `{:middleware, _, _}` | no | build their own, one at a time |

  So N concurrent callers cost one execution also when the result cannot be
  cached. Only the callers waiting at that moment share an uncached outcome: a
  later call starts from scratch, so an error is never remembered.
  `:nocache` values are not shared, because such a value may depend on the
  caller and every caller has to set `:do_not_cache_query` itself. Middleware
  tuples are per-request. The message of an unexpected exception may contain
  the caller's data, so it is not shared either.

  The message is an optimization, never a requirement: a waiter also wakes up
  every 100ms to re-check, which covers a holder that died.

  Full rationale, evidence and the testing guide: `docs/graphql-caching.md`.
  """
  @behaviour SanbaseWeb.Graphql.CacheProvider

  import Cachex.Spec

  require Logger

  alias SanbaseWeb.Graphql.CacheCodec
  alias SanbaseWeb.Graphql.CacheStats
  alias SanbaseWeb.Graphql.CachexBoundEnforcer
  alias SanbaseWeb.Graphql.CachexKeyLock

  @default_max_entries 50_000
  @default_reclaim_ratio 0.3
  @default_ttl_seconds 300
  @default_expiration_interval_seconds 10

  # Values whose encoded (compressed) size exceeds this are not cached. A handful of huge
  # results can dominate the memory bound that max_entries alone cannot express.
  @max_compressed_bytes 500_000

  # The byte-size bound of the whole cache, enforced periodically by
  # SanbaseWeb.Graphql.CacheMonitor
  @max_payload_mb 1024

  @doc "The byte-size bound of the cache payload, in megabytes."
  @spec max_payload_mb() :: pos_integer()
  def max_payload_mb(), do: @max_payload_mb

  # Lock losers wait for the holder's message (see the moduledoc). The poll
  # interval is only the safety net for a holder that died or a message that
  # was never sent. On timeout a waiter recomputes instead of erroring. The
  # wait must outlast the ClickHouse budget bounding the holder. See
  # docs/timeouts.md.
  @lock_poll_ms 100
  @lock_wait_timeout_ms 102_000

  @waiter_tag :__graphql_cache_waiter__

  # The cache and the registry of its waiters live and die together.
  @impl SanbaseWeb.Graphql.CacheProvider
  def start_link(opts) do
    name = Keyword.fetch!(opts, :name)

    children = [
      # One partition: a duplicate registry looks a key up in every
      # partition, and the holder does that on every cache miss.
      {Registry, keys: :duplicate, name: elem(waiters(name), 0)},
      {Cachex, opts(opts)}
    ]

    Supervisor.start_link(children, strategy: :one_for_all, name: supervisor_name(name))
  end

  @impl SanbaseWeb.Graphql.CacheProvider
  def child_spec(opts) do
    %{
      id: Keyword.fetch!(opts, :id),
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor
    }
  end

  @doc "The registered name of the supervisor started by `start_link/1`."
  @spec supervisor_name(atom()) :: atom()
  def supervisor_name(cache), do: :"#{cache}_supervisor"

  # The registry of a cache's waiters and the number of processes waiting
  # right now. The count lets a holder skip the registry when nobody waits,
  # which is the case for almost every miss.
  defp waiters(cache) do
    case :persistent_term.get({__MODULE__, :waiters, cache}, nil) do
      nil ->
        waiters = {:"#{cache}_waiters", :counters.new(1, [:write_concurrency])}
        :persistent_term.put({__MODULE__, :waiters, cache}, waiters)
        waiters

      waiters ->
        waiters
    end
  end

  defp opts(opts) do
    name = Keyword.fetch!(opts, :name)
    max_entries = Keyword.get(opts, :max_entries, @default_max_entries)
    reclaim = Keyword.get(opts, :reclaim, @default_reclaim_ratio)
    default_ttl = Keyword.get(opts, :default_ttl_seconds, @default_ttl_seconds)

    expiration_interval =
      Keyword.get(opts, :expiration_interval_seconds, @default_expiration_interval_seconds)

    CachexBoundEnforcer.register(name, max_entries, reclaim)
    CacheStats.register(name)

    [
      name: name,
      # Backstop pruning only — the main bound enforcement is done inline on
      # every write (see CachexBoundEnforcer), which survives write bursts that
      # overwhelm the hook-based Cachex.Limit.* implementations.
      hooks: [
        hook(
          module: Cachex.Limit.Scheduled,
          args: {max_entries, [reclaim: reclaim], [frequency: :timer.seconds(30)]}
        )
      ],
      expiration:
        expiration(
          default: :timer.seconds(default_ttl),
          interval: :timer.seconds(expiration_interval),
          lazy: true
        )
    ]
  end

  @impl SanbaseWeb.Graphql.CacheProvider
  def size(cache) do
    {:ok, bytes_size} = Cachex.inspect(cache, {:memory, :bytes})
    (bytes_size / (1024 * 1024)) |> Float.round(2)
  end

  @impl SanbaseWeb.Graphql.CacheProvider
  def count(cache) do
    {:ok, count} = Cachex.size(cache)
    count
  end

  @impl SanbaseWeb.Graphql.CacheProvider
  def clear_all(cache) do
    clear_entries(cache)
    :ok
  end

  @impl SanbaseWeb.Graphql.CacheProvider
  def get(cache, key) do
    case lookup(cache, true_key(cache, key)) do
      {:hit, value} ->
        CacheStats.increment(cache, :get_hits)
        value

      :miss ->
        CacheStats.increment(cache, :get_misses)
        nil
    end
  end

  @doc """
  The total byte size of the compressed values stored in the cache.

  Unlike `size/1` (the ETS table memory, which counts only per-entry overhead
  because the compressed values are refc binaries stored off-table), this walks
  the whole table — O(n), ~40ms per 200k entries. Meant for periodic
  monitoring, never for hot paths.

  A maintained O(1) counter is not possible: puts could increment it, but the
  Cachex janitor removes expired entries with `:ets.select_delete/2` — a
  native batch delete where the removed entries never surface in Elixir, so
  there is nothing to decrement from.
  """
  @spec payload_bytes(atom()) :: non_neg_integer()
  def payload_bytes(cache) do
    query = Cachex.Query.build(output: :value)
    {:ok, stream} = Cachex.stream(cache, query)

    Enum.reduce(stream, 0, fn
      value, acc when is_binary(value) -> acc + byte_size(value)
      _value, acc -> acc
    end)
  end

  @impl SanbaseWeb.Graphql.CacheProvider
  def store(cache, key, value) do
    case value do
      {:error, _} ->
        :ok

      {:nocache, _} ->
        Process.put(:do_not_cache_query, true)
        :ok

      _ ->
        put_compressed(cache, true_key(cache, key), value, put_opts(key))
        :ok
    end
  end

  @impl SanbaseWeb.Graphql.CacheProvider
  def get_or_store(cache, key, func, cache_modify_middleware) do
    true_key = true_key(cache, key)

    case lookup(cache, true_key) do
      {:hit, value} ->
        CacheStats.increment(cache, :hits)
        value

      :miss ->
        CacheStats.increment(cache, :misses)

        # The function runs in the caller process (see moduledoc), guarded by
        # a per-key lock.
        execute = fn ->
          execute_and_maybe_cache(cache, key, true_key, func, cache_modify_middleware)
        end

        case try_execute(cache, true_key, execute) do
          {:executed, result} -> result
          :locked -> wait_for_holder(cache, true_key, execute)
        end
    end
  end

  # Takes the lock and computes the value, unless a previous holder cached it
  # in the meantime.
  #
  # When the waiters are told matters. An outcome they can use as it is
  # (:ready, {:result, _}) is sent while the lock is still held: a waiter that
  # wakes up meanwhile finds either the lock taken or the message in its
  # mailbox, never a free lock and a reason to compute again. :retry asks
  # them to take the lock, so it is sent after the release.
  defp try_execute(cache, true_key, execute) do
    locked_result =
      CachexKeyLock.try_with_lock(cache, true_key, fn ->
        case lookup(cache, true_key) do
          {:hit, value} ->
            {value, :none}

          :miss ->
            case execute.() do
              {result, :retry} ->
                {result, :retry}

              {result, notice} ->
                notify_waiters(cache, true_key, notice)
                {result, :none}
            end
        end
      end)

    case locked_result do
      {:executed, {result, notice}} ->
        notify_waiters(cache, true_key, notice)
        {:executed, result}

      :locked ->
        :locked
    end
  end

  # The caller is the Absinthe resolution process: whatever happens, nothing
  # may be left behind in its mailbox. Messages are sent to a process alias
  # created for this one wait, so they cannot be mistaken for those of
  # another call, none can arrive after `Process.unalias/1`, and the ones
  # that already did are flushed.
  defp wait_for_holder(cache, true_key, execute) do
    CacheStats.increment(cache, :lock_waits)

    {registry, waiting} = waiters(cache)
    waiter = Process.alias()
    # Counted before registering: a holder that reads zero must be able to
    # rely on nobody being registered.
    :counters.add(waiting, 1, 1)

    try do
      {:ok, _} = Registry.register(registry, true_key, waiter)
      deadline = System.monotonic_time(:millisecond) + @lock_wait_timeout_ms
      wait_loop(cache, true_key, execute, waiter, deadline)
    after
      Registry.unregister_match(registry, true_key, waiter)
      :counters.sub(waiting, 1, 1)
      Process.unalias(waiter)
      flush_waiter_messages(waiter)
    end
  end

  # The waiter is registered before the first lookup here, so an outcome
  # published in between is not missed: it is in the cache or in the mailbox.
  # The mailbox is checked before the lock is tried for the same reason - a
  # free lock with a {:result, _} waiting means the holder is done and its
  # outcome is ours.
  defp wait_loop(cache, true_key, execute, waiter, deadline) do
    with :miss <- lookup(cache, true_key),
         :continue <- receive_outcome(waiter, 0),
         :locked <- try_execute(cache, true_key, execute) do
      if System.monotonic_time(:millisecond) >= deadline do
        # The holder outlasted a whole CH query budget, so it's anomalous.
        # Recompute rather than raise (the old provider raised here — top
        # Sentry error for years). Web callers are usually cut off before this
        # lands; it's a best-effort net, correct for MCP/background callers.
        # See docs/timeouts.md.
        CacheStats.increment(cache, :lock_timeouts)

        Logger.warning(
          "Cache lock for key #{inspect(true_key)} held longer than " <>
            "#{@lock_wait_timeout_ms}ms — computing without the lock"
        )

        # The other waiters are close to their own timeout: telling them the
        # outcome keeps them from all computing at once.
        {result, notice} = execute.()
        notify_waiters(cache, true_key, notice)
        result
      else
        case receive_outcome(waiter, @lock_poll_ms) do
          {:result, result} -> result
          :continue -> wait_loop(cache, true_key, execute, waiter, deadline)
        end
      end
    else
      {:hit, value} -> value
      {:result, result} -> result
      {:executed, result} -> result
    end
  end

  # {:result, result} when the holder shared its outcome, :continue otherwise
  # (:ready, :retry or nothing within `timeout` - look again in all of them)
  defp receive_outcome(waiter, timeout) do
    receive do
      {@waiter_tag, ^waiter, {:result, _} = outcome} -> outcome
      {@waiter_tag, ^waiter, _ready_or_retry} -> :continue
    after
      timeout -> :continue
    end
  end

  defp flush_waiter_messages(waiter) do
    receive do
      {@waiter_tag, ^waiter, _} -> flush_waiter_messages(waiter)
    after
      0 -> :ok
    end
  end

  defp notify_waiters(_cache, _true_key, :none), do: :ok

  defp notify_waiters(cache, true_key, notice) do
    {registry, waiting} = waiters(cache)

    if :counters.get(waiting, 1) > 0 do
      me = self()

      # A waiter that ended up computing the value is still registered: it
      # has the result already.
      Registry.dispatch(registry, true_key, fn waiters ->
        for {pid, waiter} <- waiters, pid != me, do: send(waiter, {@waiter_tag, waiter, notice})
      end)
    end

    :ok
  end

  # Returns the result for the caller and what to tell the waiters:
  #   :ready             - the value is in the cache, read it there
  #   {:result, result}  - not cached, but the same for every waiter
  #   :retry             - not shareable, take the lock and compute
  defp execute_and_maybe_cache(cache, key, true_key, func, cache_modify_middleware) do
    case safe_invoke(func) do
      {:ok, _} = ok_tuple ->
        case put_compressed(cache, true_key, ok_tuple, put_opts(key)) do
          :stored -> {ok_tuple, :ready}
          :skipped -> {ok_tuple, {:result, ok_tuple}}
        end

      {:error, _} = error ->
        {error, {:result, error}}

      # The message of an unexpected exception can contain anything the
      # resolver had at hand, the caller's data included. It goes to the
      # caller that hit it and to nobody else.
      {:exception, error} ->
        {error, :retry}

      {:nocache, value} ->
        Process.put(:do_not_cache_query, true)
        {value, :retry}

      {:middleware, _, _} = tuple ->
        {cache_modify_middleware.(cache, key, tuple), :retry}
    end
  end

  # Match Cachex.fetch's behavior: a raise in the fallback fn becomes an
  # `{:error, message}` tuple so concurrent callers don't all crash. The
  # resolver layer treats errors as uncached. The exception is a bug in the
  # resolver, so it is reported. A CatchableError is an expected error with a
  # message for the user.
  defp safe_invoke(func) do
    func.()
  rescue
    e in [Sanbase.Metric.CatchableError] ->
      {:error, Exception.message(e)}

    e ->
      Logger.error("""
      [CachexProvider] Exception in a cached resolver: #{Exception.message(e)}

      #{Exception.format_stacktrace(__STACKTRACE__)}
      """)

      report_exception(e, __STACKTRACE__)

      {:exception, {:error, Exception.message(e)}}
  end

  defp report_exception(exception, stacktrace) do
    ctx = Sanbase.RequestContext.current()

    if Sanbase.Accounts.ActivityTracesConfig.hidden?(:hide_logger, ctx) do
      Sanbase.Sentry.HiddenException.capture(exception, stacktrace,
        title: "Exception in a cached resolver",
        tags: %{area: "graphql_cache"}
      )
    else
      Sentry.capture_exception(exception, stacktrace: stacktrace, tags: %{area: "graphql_cache"})
    end
  end

  defp put_compressed(cache, true_key, value, put_opts) do
    # The bound is checked before encoding: a write that is going to be shed
    # must not pay for serialization and compression first.
    if CachexBoundEnforcer.enforce(cache) == :over_hard_limit do
      CacheStats.increment(cache, :writes_shed)
      :skipped
    else
      encoded = CacheCodec.encode(value)

      if byte_size(encoded) < @max_compressed_bytes do
        case Cachex.put(cache, true_key, encoded, put_opts) do
          {:ok, true} ->
            CacheStats.increment(cache, :writes)
            # Both enforce calls are needed: the one above sheds writes when far
            # over the bound, this one triggers pruning if this write crossed it
            CachexBoundEnforcer.enforce(cache)
            :stored

          # The cache is stopping or restarting
          _ ->
            :skipped
        end
      else
        CacheStats.increment(cache, :writes_oversized)
        :skipped
      end
    end
  end

  # All cached values are encoded binaries; anything else is a miss.
  defp lookup(cache, true_key) do
    case Cachex.get(cache, true_key) do
      {:ok, encoded} when is_binary(encoded) -> {:hit, CacheCodec.decode(encoded)}
      _ -> :miss
    end
  end

  defp put_opts({_key, ttl}) when is_integer(ttl), do: [expire: :timer.seconds(ttl)]
  defp put_opts(_key), do: []

  defp true_key(cache, {key, ttl}) when is_integer(ttl), do: scoped_key(cache, key)
  defp true_key(cache, key), do: scoped_key(cache, key)

  # In the test build the app-wide :graphql_cache is namespaced per async test,
  # so concurrent tests cannot read or clear each other's entries. See
  # Sanbase.TestCacheScope (test/support). Other builds use the key as is.
  if Application.compile_env(:sanbase, :env) == :test do
    defp scoped_key(cache, key), do: Sanbase.TestCacheScope.scoped_key(cache, key)

    # In a test's scope, clear only that test's entries
    defp clear_entries(cache) do
      if Sanbase.TestCacheScope.scoped?(cache) do
        for key <- Sanbase.TestCacheScope.scoped_keys(cache, :cachex), do: Cachex.del(cache, key)
      else
        {:ok, _} = Cachex.clear(cache)
      end
    end
  else
    @compile {:inline, scoped_key: 2}
    defp scoped_key(_cache, key), do: key
    defp clear_entries(cache), do: {:ok, _} = Cachex.clear(cache)
  end
end

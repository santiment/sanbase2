defmodule SanbaseWeb.Graphql.CacheStats do
  @moduledoc """
  Lock-free event counters for a GraphQL cache.

  The counters answer the questions the entry count and payload size cannot:
  how often the cache hits, how often callers wait for another process to
  compute a value, and how many writes are dropped.

  `register/1` creates the counters at cache start and keeps the reference in
  `:persistent_term`. `increment/2` is called on the hot path — it costs one
  `:persistent_term` read and one `:counters.add/3`, tens of nanoseconds, and
  is a no-op for a cache that was never registered.
  `SanbaseWeb.Graphql.CacheMonitor` logs the change between two ticks.

  ## Events

    * `:hits` / `:misses` — first lookup of `get_or_store/4` (resolver cache).
    * `:get_hits` / `:get_misses` — `get/2` (whole-document cache).
    * `:lock_waits` — a caller found the key locked and started polling for
      the holder's value. Counted once per call.
    * `:lock_timeouts` — a caller waited the full lock timeout and computed
      the value without the lock.
    * `:writes` — values stored.
    * `:writes_shed` — writes dropped because the cache is over the hard
      entry limit.
    * `:writes_oversized` — writes dropped because the encoded value is over
      the per-value size cap.
  """

  @events [
    :hits,
    :misses,
    :get_hits,
    :get_misses,
    :lock_waits,
    :lock_timeouts,
    :writes,
    :writes_shed,
    :writes_oversized
  ]

  @indexes @events |> Enum.with_index(1) |> Map.new()

  @type event ::
          :hits
          | :misses
          | :get_hits
          | :get_misses
          | :lock_waits
          | :lock_timeouts
          | :writes
          | :writes_shed
          | :writes_oversized

  @doc "The counted events, in the order they are logged."
  @spec events() :: [event()]
  def events(), do: @events

  @doc """
  Creates the counters of a cache, starting from zero. Called when the cache's
  supervisor starts; the reference lives in `:persistent_term`.
  """
  @spec register(atom()) :: :ok
  def register(cache) do
    counters = :counters.new(length(@events), [:write_concurrency])
    :persistent_term.put({__MODULE__, cache}, counters)
  end

  @doc "Adds one to an event counter. A no-op for an unregistered cache."
  @spec increment(atom(), event()) :: :ok
  def increment(cache, event) do
    case :persistent_term.get({__MODULE__, cache}, nil) do
      nil -> :ok
      counters -> :counters.add(counters, Map.fetch!(@indexes, event), 1)
    end
  end

  @doc """
  The totals since the cache started, as a map with every event as a key.
  All zeros for an unregistered cache.
  """
  @spec snapshot(atom()) :: %{event() => non_neg_integer()}
  def snapshot(cache) do
    case :persistent_term.get({__MODULE__, cache}, nil) do
      nil ->
        Map.new(@events, &{&1, 0})

      counters ->
        Map.new(@indexes, fn {event, index} -> {event, :counters.get(counters, index)} end)
    end
  end

  @doc """
  What happened between two snapshots. A cache restart resets the counters,
  which would make a difference negative — the current totals are returned
  in that case.
  """
  @spec diff(%{event() => non_neg_integer()}, %{event() => non_neg_integer()}) ::
          %{event() => non_neg_integer()}
  def diff(current, previous) do
    if Enum.any?(@events, &(current[&1] < previous[&1])) do
      current
    else
      Map.new(@events, &{&1, current[&1] - previous[&1]})
    end
  end
end

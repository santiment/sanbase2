defmodule Sanbase.TestCacheScope do
  @moduledoc ~s"""
  Per-test namespaces for the app-wide caches, so async tests cannot read or
  clear each other's entries.

  `:sanbase_cache`, `:alerts_evaluator_cache` and `:graphql_cache` are
  singletons keyed only by the call args. Two async tests that make the same
  call (e.g. the same slug and metric) would otherwise share one entry, and a
  `clear_all/0` in one test's setup would wipe the other test's entries.

  An async DataCase/ConnCase test calls `start/0` in its setup. In the test
  build, `Sanbase.Cache` and `SanbaseWeb.Graphql.CachexProvider` pass every key
  of those caches through `scoped_key/2`, which wraps it in the scope of the test
  that owns the calling process (found through `self()` and `$callers`, like the
  Ecto sandbox does). Processes that no test owns, and every sync test, use the
  `:global` scope, so they behave exactly as before.

  Private caches (other names, e.g. the ones `cachex_provider_test.exs` starts)
  are never scoped: those tests spawn raw processes on purpose.

  Only compiled into the test build's call sites: `lib/` calls this module
  behind `Application.compile_env(:sanbase, :env) == :test`.
  """

  @table :__sanbase_test_cache_scopes__
  @terms :__sanbase_test_cache_scope_terms__
  @scoped_caches [:sanbase_cache, :alerts_evaluator_cache, :graphql_cache, :queries_result_cache]

  @doc "Create the registry. Called once from test_helper.exs."
  def init() do
    :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])
    :ets.new(@terms, [:set, :public, :named_table, read_concurrency: true])
    :ok
  end

  @doc ~s"""
  Give `owner` (and every process that has it in `$callers`) a fresh cache
  namespace. Cleans the namespace up when the test exits.
  """
  def start(owner \\ self()) do
    scope = register(owner)

    ExUnit.Callbacks.on_exit(fn ->
      # Unregister first: anything the test's leftover processes write from now on
      # lands in the shared scope instead of a scope that was just cleared.
      unregister(owner)
      clear_scope(scope)
    end)

    scope
  end

  @doc ~s"""
  Give `pid` a fresh namespace without registering cleanup. `start/0` is the
  version for tests; this one is for processes that are not the test process.
  """
  def register(pid) do
    scope = {:test, System.unique_integer([:positive])}
    true = :ets.insert(@table, {pid, scope})
    scope
  end

  def unregister(pid) do
    :ets.delete(@table, pid)
    :ok
  end

  @doc "The pid of the async test that owns the calling process, or nil."
  def owner() do
    case :ets.whereis(@table) do
      :undefined ->
        nil

      _ ->
        Enum.find([self() | Process.get(:"$callers", [])], fn pid ->
          :ets.member(@table, pid)
        end)
    end
  end

  @doc "The scope of the calling process: its owning test's, or `:global`."
  def current() do
    case :ets.whereis(@table) do
      :undefined -> :global
      _ -> Enum.find_value([self() | Process.get(:"$callers", [])], :global, &lookup/1)
    end
  end

  @doc "Whether keys of `cache` are namespaced for the calling process."
  def scoped?(cache), do: cache in @scoped_caches and current() != :global

  @doc "Wrap `key` in the caller's scope when `cache` is one of the scoped caches."
  def scoped_key(cache, key) when cache in @scoped_caches do
    case current() do
      :global -> key
      scope -> {__MODULE__, scope, key}
    end
  end

  def scoped_key(_cache, key), do: key

  @doc ~s"""
  `:persistent_term`-like storage for caches of DB or ClickHouse data
  (VersionAlias, MetricAdapter). In an async test the value lives in an ETS table
  under the test's scope, so the test computes its own value instead of reading
  one another test stored (or a stub answered), and nothing is left behind or
  triggers a global GC (as `:persistent_term` updates do). Sync tests and
  unowned processes use `:persistent_term` as before.
  """
  def term_get(key, default) do
    case current() do
      :global ->
        :persistent_term.get(key, default)

      scope ->
        case :ets.lookup(@terms, {scope, key}) do
          [{_, value}] -> value
          [] -> default
        end
    end
  end

  def term_put(key, value) do
    case current() do
      :global -> :persistent_term.put(key, value)
      scope -> true = :ets.insert(@terms, {{scope, key}, value})
    end

    :ok
  end

  def term_erase(key) do
    case current() do
      :global -> :persistent_term.erase(key)
      scope -> :ets.delete(@terms, {scope, key})
    end
  end

  @doc ~s"""
  The keys of `cache` that belong to the calling process's scope, selected
  directly from the cache's ETS table (no copy of other tests' entries).
  `kind` is `:con_cache` (Sanbase.Cache) or `:cachex` (the GraphQL cache, whose
  table is named after the cache).
  """
  def scoped_keys(cache, kind) do
    scope = current()
    key = {__MODULE__, {:const, scope}, :"$1"}

    {table, head} =
      case kind do
        :con_cache -> {ConCache.ets(cache), {{__MODULE__, scope, :"$1"}, :_}}
        :cachex -> {cache, {:entry, {__MODULE__, scope, :"$1"}, :_, :_, :_}}
      end

    :ets.select(table, [{head, [], [{key}]}])
  end

  defp lookup(pid) do
    case :ets.lookup(@table, pid) do
      [{^pid, scope}] -> scope
      [] -> nil
    end
  end

  # on_exit runs in a separate process, so register it under the scope while it
  # clears, then drop the registration.
  defp clear_scope(scope) do
    true = :ets.insert(@table, {self(), scope})

    try do
      if Process.whereis(:sanbase_cache), do: Sanbase.Cache.clear_all(:sanbase_cache)

      if Process.whereis(:alerts_evaluator_cache),
        do: Sanbase.Cache.clear_all(:alerts_evaluator_cache)

      if Process.whereis(:graphql_cache),
        do: SanbaseWeb.Graphql.CachexProvider.clear_all(:graphql_cache)

      :ets.match_delete(@terms, {{scope, :_}, :_})
    after
      :ets.delete(@table, self())
    end
  end
end

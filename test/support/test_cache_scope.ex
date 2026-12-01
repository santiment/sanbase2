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
  @scoped_caches [:sanbase_cache, :alerts_evaluator_cache, :graphql_cache]

  @doc "Create the registry. Called once from test_helper.exs."
  def init() do
    :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])
    :ok
  end

  @doc ~s"""
  Give `owner` (and every process that has it in `$callers`) a fresh cache
  namespace. Cleans the namespace up when the test exits.
  """
  def start(owner \\ self()) do
    scope = register(owner)

    ExUnit.Callbacks.on_exit(fn ->
      clear_scope(scope)
      unregister(owner)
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
  Namespace a `:persistent_term` key that caches DB or ClickHouse data, so an
  async test computes its own value instead of reading one that another test
  stored (or a stub answered). Sync tests and unowned processes keep the shared
  key, as before.
  """
  def scoped_term_key(key) do
    case current() do
      :global -> key
      scope -> {__MODULE__, scope, key}
    end
  end

  @doc ~s"""
  Whether `clear_all/1` on `cache`, called from the current process, should
  delete `key`. In a test scope it deletes only that scope's entries; elsewhere
  it deletes everything, as before.
  """
  def clear_key?(cache, key) when cache in @scoped_caches do
    case current() do
      :global -> true
      scope -> match?({__MODULE__, ^scope, _}, key)
    end
  end

  def clear_key?(_cache, _key), do: true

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

      if Process.whereis(:graphql_cache), do: SanbaseWeb.Graphql.Cache.clear_all()
    after
      :ets.delete(@table, self())
    end
  end
end

defmodule Sanbase.TestCacheScopeTest do
  use ExUnit.Case, async: true

  alias Sanbase.TestCacheScope

  # The helper processes answer at once, but on a loaded machine (several test
  # partitions) the default 100ms of assert_receive is not always enough
  @timeout 2_000

  # Runs `fun` in a fresh process that a different "test" owns.
  defp in_other_scope(fun) do
    parent = self()

    spawn_link(fn ->
      TestCacheScope.register(self())
      result = fun.()
      TestCacheScope.unregister(self())
      send(parent, {:result, result})
    end)

    assert_receive {:result, result}, @timeout
    result
  end

  # A process that a different "test" owns, kept alive to run several funs in
  # the same scope. Stop it with stop_other_scope/1.
  defp start_other_scope() do
    spawn_link(fn ->
      TestCacheScope.register(self())
      other_scope_loop()
    end)
  end

  defp other_scope_loop() do
    receive do
      {:run, from, fun} ->
        send(from, {:result, fun.()})
        other_scope_loop()

      {:stop, from} ->
        TestCacheScope.unregister(self())
        send(from, :stopped)
    end
  end

  defp run_in(pid, fun) do
    send(pid, {:run, self(), fun})
    assert_receive {:result, result}, @timeout
    result
  end

  defp stop_other_scope(pid) do
    send(pid, {:stop, self()})
    assert_receive :stopped, @timeout
  end

  defp in_unowned_process(fun) do
    parent = self()
    spawn_link(fn -> send(parent, {:result, fun.()}) end)
    assert_receive {:result, result}, @timeout
    result
  end

  setup do
    %{
      scope: TestCacheScope.start(),
      key: "test_cache_scope_#{System.unique_integer([:positive])}"
    }
  end

  test "a test sees only its own Sanbase.Cache entries", %{key: key} do
    Sanbase.Cache.store(key, :mine)

    assert Sanbase.Cache.get(key) == :mine
    assert in_other_scope(fn -> Sanbase.Cache.get(key) end) == nil
    assert in_unowned_process(fn -> Sanbase.Cache.get(key) end) == nil
  end

  test "tasks started by the test share its scope", %{key: key} do
    Sanbase.Cache.store({key, 60}, :mine)

    assert Task.async(fn -> Sanbase.Cache.get(key) end) |> Task.await() == :mine

    assert Task.async(fn -> Sanbase.Cache.get_or_store(key, fn -> :other end) end) |> Task.await() ==
             :mine
  end

  test "clear_all in a test clears only that test's entries", %{key: key} do
    other_key = key <> "_other"
    other_scope = start_other_scope()
    run_in(other_scope, fn -> Sanbase.Cache.store(other_key, :theirs) end)
    in_unowned_process(fn -> Sanbase.Cache.store(other_key, :global) end)
    Sanbase.Cache.store(key, :mine)

    Sanbase.Cache.clear_all()

    assert Sanbase.Cache.get(key) == nil
    assert run_in(other_scope, fn -> Sanbase.Cache.get(other_key) end) == :theirs
    assert in_unowned_process(fn -> Sanbase.Cache.get(other_key) end) == :global

    run_in(other_scope, fn -> Sanbase.Cache.clear(other_key) end)
    stop_other_scope(other_scope)
    in_unowned_process(fn -> Sanbase.Cache.clear(other_key) end)
  end

  test "the graphql cache is scoped too", %{key: key} do
    SanbaseWeb.Graphql.Cache.store(key, {:ok, :mine})

    assert SanbaseWeb.Graphql.Cache.get(key) == {:ok, :mine}
    assert in_other_scope(fn -> SanbaseWeb.Graphql.Cache.get(key) end) == nil

    SanbaseWeb.Graphql.Cache.clear_all()
    assert SanbaseWeb.Graphql.Cache.get(key) == nil
  end

  test "private caches are not scoped" do
    assert TestCacheScope.scoped_key(:some_private_cache, :k) == :k
    refute TestCacheScope.scoped?(:some_private_cache)
    assert TestCacheScope.scoped?(:sanbase_cache)
  end

  test "term storage is per test and falls back to :persistent_term outside tests", %{
    key: key
  } do
    term_key = {__MODULE__, key}

    :ok = TestCacheScope.term_put(term_key, :mine)
    assert TestCacheScope.term_get(term_key, :none) == :mine
    assert in_other_scope(fn -> TestCacheScope.term_get(term_key, :none) end) == :none

    # Unowned processes use the real :persistent_term, which this test never wrote
    assert in_unowned_process(fn -> TestCacheScope.term_get(term_key, :none) end) == :none
    assert :persistent_term.get(term_key, :none) == :none

    TestCacheScope.term_erase(term_key)
    assert TestCacheScope.term_get(term_key, :none) == :none
  end

  test "a scoped clear_all removes only this test's keys", %{key: key, scope: scope} do
    Sanbase.Cache.store(key, :mine)
    in_other_scope(fn -> Sanbase.Cache.store(key, :theirs) end)

    # The stored keys, wrapped in this test's scope
    assert TestCacheScope.scoped_keys(:sanbase_cache, :con_cache) == [
             {TestCacheScope, scope, key}
           ]

    Sanbase.Cache.clear_all()
    assert TestCacheScope.scoped_keys(:sanbase_cache, :con_cache) == []

    SanbaseWeb.Graphql.Cache.store(key, {:ok, :mine})
    assert TestCacheScope.scoped_keys(:graphql_cache, :cachex) == [{TestCacheScope, scope, key}]
  end
end

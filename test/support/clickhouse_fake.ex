defmodule Sanbase.ClickhouseFake do
  @moduledoc ~s"""
  Per-test answers for ClickHouse queries, without meck.

  In the test build, `Sanbase.ClickhouseRepo` sends every query (all 3 places
  that call `query/3`) to `dispatch/4`. If the test that owns the calling process
  registered a handler, the handler answers the query; otherwise the query goes
  to `Sanbase.ClickhouseRepo.query/3` as before (which meck may still mock).

  Answers belong to a test, not to the VM, so async tests can stub ClickHouse
  at the same time, and there is no module recompilation (a meck cycle on
  `Sanbase.ClickhouseRepo` costs ~165ms).

  ## Ownership

  * Async DataCase/ConnCase tests own their answers. Processes started by the
    test find them through `$callers` (Task, Absinthe, Dataloader, ConnTest,
    LiveView). Other processes need `allow/2`.
  * Sync DataCase/ConnCase tests switch the server to shared mode (see
    `setup/1`), so every process sees the test's answers, like meck.
  * Other tests (plain `ExUnit.Case`) are not registered: `Sanbase.Mock` keeps
    using meck for them.

  ## Usage

  Most tests need nothing new: `Sanbase.Mock.run_with_mocks/2` routes mocks of
  `Sanbase.ClickhouseRepo.query/3` here. Directly:

      Sanbase.ClickhouseFake.with_stub(fn _sql, _args, _opts -> {:ok, %{rows: rows}} end, fn ->
        ...
        assert Sanbase.ClickhouseFake.called?(fn call -> call.args["slug"] == "bitcoin" end)
      end)

  Handlers run in the process that executes the query, so `Process.get/1`,
  `send/2` and `raise` inside them behave as they do under meck.
  """

  @server __MODULE__.Server
  @key :clickhouse
  # Owners with at least one handler block running. When it is empty (most of the
  # time), dispatch/4 skips the NimbleOwnership calls, which go through a single
  # GenServer shared by all async tests.
  @active __MODULE__.Active

  @doc "Start the ownership server. Called once from test_helper.exs."
  def start() do
    {:ok, _} = NimbleOwnership.start_link(name: @server)
    :ets.new(@active, [:set, :public, :named_table, write_concurrency: true])
    :ok
  end

  @doc ~s"""
  Hook for DataCase/ConnCase setup. Sync tests switch the server to shared mode
  with the test as owner. Async tests stay private and are owned through
  `Sanbase.TestCacheScope`.
  """
  def setup(tags) do
    if not tags[:async] do
      :ok = NimbleOwnership.set_mode_to_shared(@server, self())
      ExUnit.Callbacks.on_exit(fn -> NimbleOwnership.set_mode_to_private(@server) end)
    end

    :ok
  end

  @doc ~s"""
  The pid that owns answers registered from the calling process, or nil when the
  calling test is not registered with the fake (then callers should use meck).
  """
  def registration_owner() do
    callers = [self() | Process.get(:"$callers", [])]

    case NimbleOwnership.fetch_owner(@server, callers, @key) do
      {:shared_owner, owner} -> if owner in callers, do: owner
      {:ok, owner} -> owner
      :error -> Sanbase.TestCacheScope.owner()
    end
  end

  @doc ~s"""
  Answer the queries made while `fun` runs with `handlers` (functions of
  `sql, args, opts`). When several are given, the last one answers, like
  repeated meck expectations. The call record starts empty for the outermost
  block, like a fresh meck mock.

  Each block pops the frame it pushed, so blocks that overlap without nesting
  (e.g. a Task that outlives the block it started in) restore the right handler.
  """
  def with_handlers(owner, handlers, fun) when is_pid(owner) and is_list(handlers) do
    frame_ref = make_ref()

    update!(owner, fn meta ->
      calls = if meta.stack == [], do: [], else: meta.calls
      %{meta | stack: [{frame_ref, Enum.reverse(handlers)} | meta.stack], calls: calls}
    end)

    :ets.update_counter(@active, owner, 1, {owner, 0})

    try do
      fun.()
    after
      update!(owner, fn meta -> %{meta | stack: List.keydelete(meta.stack, frame_ref, 0)} end)

      if :ets.update_counter(@active, owner, -1) <= 0, do: :ets.delete(@active, owner)
    end
  end

  @doc "`with_handlers/3` for the calling test."
  def with_stub(handler, fun) when is_function(handler, 3) do
    owner = registration_owner() || raise "this test is not registered with ClickhouseFake"
    with_handlers(owner, [handler], fun)
  end

  @doc ~s"""
  Answer the calling test's queries with `handler` until the test ends, e.g.
  from a `setup` block. A `with_handlers/3` block (or `Sanbase.Mock`) inside the
  test answers instead while it runs.
  """
  def stub(handler) when is_function(handler, 3) do
    owner = registration_owner() || raise "this test is not registered with ClickhouseFake"
    frame_ref = make_ref()

    # At the bottom of the stack, so blocks pushed later answer first
    update!(owner, fn meta -> %{meta | stack: meta.stack ++ [{frame_ref, [handler]}]} end)
    :ets.update_counter(@active, owner, 1, {owner, 0})

    # The owner's answers go away with it; only the active count is left to undo
    ExUnit.Callbacks.on_exit(fn ->
      if :ets.update_counter(@active, owner, -1) <= 0, do: :ets.delete(@active, owner)
    end)

    :ok
  end

  @doc "Let `pid` (e.g. a GenServer) use the calling test's answers."
  def allow(pid_or_fun, owner \\ registration_owner()) do
    # NimbleOwnership only allows access to keys the owner already holds
    update!(owner, & &1)
    NimbleOwnership.allow(@server, owner, pid_or_fun, @key)
  end

  @doc "The queries answered for the calling test, oldest first."
  def calls() do
    case registration_owner() do
      nil -> []
      owner -> owner |> meta() |> Map.fetch!(:calls) |> Enum.reverse()
    end
  end

  @doc ~s"""
  Whether a query matching `matcher` (a function of the call map with `:sql`,
  `:args`, `:opts`, `:repo` and `:pid`) was answered for the calling test.
  """
  def called?(matcher) when is_function(matcher, 1), do: Enum.any?(calls(), matcher)

  @doc false
  # Called by Sanbase.ClickhouseRepo in the test build instead of query/3.
  def dispatch(module, sql, args, opts) do
    case handler_for_caller(sql, args, opts) do
      nil -> module.query(sql, args, opts)
      handler -> handler.(sql, args, opts)
    end
  end

  defp handler_for_caller(sql, args, opts) do
    with server when is_pid(server) <- Process.whereis(@server),
         true <- :ets.info(@active, :size) > 0,
         {_, owner} <- NimbleOwnership.fetch_owner(@server, owner_callers(), @key) do
      call = %{
        sql: sql,
        args: args,
        opts: opts,
        repo: Sanbase.ClickhouseRepo.get_dynamic_repo(),
        pid: self()
      }

      result =
        NimbleOwnership.get_and_update(@server, owner, @key, fn
          %{stack: [{_frame_ref, [handler | _]} | _]} = meta ->
            {handler, %{meta | calls: [call | meta.calls]}}

          meta ->
            {nil, meta}
        end)

      case result do
        {:ok, handler} -> handler
        {:error, _} -> nil
      end
    else
      _ -> nil
    end
  end

  defp owner_callers(), do: [self() | Process.get(:"$callers", [])]

  defp meta(owner) do
    case NimbleOwnership.get_owned(@server, owner, %{}) do
      %{@key => meta} -> meta
      _ -> %{stack: [], calls: []}
    end
  end

  defp update!(owner, fun) do
    {:ok, :ok} =
      NimbleOwnership.get_and_update(@server, owner, @key, fn meta ->
        {:ok, fun.(meta || %{stack: [], calls: []})}
      end)

    :ok
  end
end

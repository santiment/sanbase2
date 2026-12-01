defmodule Sanbase.ClickhouseFakeTest do
  use Sanbase.DataCase, async: true

  alias Sanbase.ClickhouseFake
  alias Sanbase.ClickhouseRepo

  defp query(slug) do
    ClickhouseRepo.query_transform("SELECT {{slug}}", %{"slug" => slug}, & &1)
  end

  test "a stub answers the test's queries, including from tasks" do
    ClickhouseFake.with_stub(fn _sql, _args, _opts -> {:ok, %{rows: [[1], [2]]}} end, fn ->
      assert {:ok, [[1], [2]]} = query("bitcoin")
      assert {:ok, [[1], [2]]} = Task.async(fn -> query("bitcoin") end) |> Task.await()
    end)
  end

  test "without a stub the query goes to the repo as before" do
    # The ClickHouse repos are not started in test, so the real query/3 fails
    assert {:error, _} = query("bitcoin")
  end

  test "the last stub wins and nested blocks restore the outer one" do
    outer = fn _, _, _ -> {:ok, %{rows: [[:outer]]}} end
    inner = fn _, _, _ -> {:ok, %{rows: [[:inner]]}} end

    ClickhouseFake.with_stub(outer, fn ->
      ClickhouseFake.with_stub(inner, fn -> assert {:ok, [[:inner]]} = query("a") end)
      assert {:ok, [[:outer]]} = query("a")
    end)
  end

  test "blocks that overlap without nesting each remove their own handler" do
    parent = self()
    a = fn _, _, _ -> {:ok, %{rows: [[:a]]}} end
    b = fn _, _, _ -> {:ok, %{rows: [[:b]]}} end

    task =
      ClickhouseFake.with_stub(a, fn ->
        task =
          Task.async(fn ->
            ClickhouseFake.with_stub(b, fn ->
              send(parent, :b_entered)

              receive do
                :query -> query("bitcoin")
              end
            end)
          end)

        assert_receive :b_entered
        task
      end)

    # Block A has exited, block B is still running in the task
    send(task.pid, :query)
    assert {:ok, [[:b]]} = Task.await(task)
  end

  test "records the answered queries" do
    ClickhouseFake.with_stub(fn _, _, _ -> {:ok, %{rows: []}} end, fn ->
      query("bitcoin")
      query("ethereum")

      assert [%{args: %{"slug" => "bitcoin"}}, %{args: %{"slug" => "ethereum"}}] =
               ClickhouseFake.calls()

      assert ClickhouseFake.called?(&(&1.args["slug"] == "ethereum"))
      refute ClickhouseFake.called?(&(&1.args["slug"] == "santiment"))
    end)
  end

  test "another async test's stub is not visible here" do
    parent = self()

    # A process that is not started by this test, standing in for another test
    other_test =
      spawn(fn ->
        Sanbase.TestCacheScope.register(self())

        ClickhouseFake.with_handlers(
          self(),
          [fn _, _, _ -> {:ok, %{rows: [[:theirs]]}} end],
          fn ->
            send(parent, :stubbed)

            receive do
              :done -> :ok
            end
          end
        )

        Sanbase.TestCacheScope.unregister(self())
      end)

    # Let it unregister even when an assertion below fails. Killing it (e.g. as a
    # start_supervised! child) would skip with_handlers' cleanup.
    on_exit(fn ->
      ref = Process.monitor(other_test)
      send(other_test, :done)
      assert_receive {:DOWN, ^ref, :process, ^other_test, _}
    end)

    assert_receive :stubbed
    assert {:error, _} = query("bitcoin")
    send(other_test, :done)
  end

  test "Sanbase.Mock routes ClickhouseRepo.query mocks to the fake" do
    Sanbase.Mock.prepare_mock2(&ClickhouseRepo.query/3, {:ok, %{rows: [[42]]}})
    |> Sanbase.Mock.run_with_mocks(fn ->
      assert {:ok, [[42]]} = query("bitcoin")
      assert ClickhouseFake.called?(&(&1.args["slug"] == "bitcoin"))
      # meck is not involved: while meck mocks a module, it keeps the original
      # under <Module>_meck_original
      refute Code.loaded?(:"Elixir.Sanbase.ClickhouseRepo_meck_original")
    end)
  end

  test "allow/1 works before the first stub" do
    parent = self()

    # Not started by the test, so it has no $callers link to it
    worker =
      spawn(fn ->
        receive do
          :go -> send(parent, {:result, query("bitcoin")})
        end
      end)

    assert :ok = ClickhouseFake.allow(worker)

    ClickhouseFake.with_stub(fn _, _, _ -> {:ok, %{rows: [[7]]}} end, fn ->
      send(worker, :go)
      assert_receive {:result, {:ok, [[7]]}}
    end)
  end
end

defmodule Sanbase.TestHelpers do
  @moduledoc false

  @doc ~s"""
  Calls `fun` until it returns a truthy value, sleeping `interval_ms` (10)
  between calls. Returns `true` when it does, `false` once `timeout_ms` (5000)
  has passed without it, so the usual use is

      assert eventually(fn -> Cache.count(cache) == 0 end)
  """
  def eventually(fun, opts \\ []) when is_function(fun, 0) do
    timeout_ms = Keyword.get(opts, :timeout_ms, 5_000)
    interval_ms = Keyword.get(opts, :interval_ms, 10)
    do_eventually(fun, System.monotonic_time(:millisecond) + timeout_ms, interval_ms)
  end

  defp do_eventually(fun, deadline, interval_ms) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(interval_ms)
        do_eventually(fun, deadline, interval_ms)
    end
  end

  def wait_for_mcp_initialization(attempts \\ 10) do
    if Sanbase.MCP.Client.get_server_capabilities() do
      :ok
    else
      if attempts > 0 do
        Process.sleep(100)
        wait_for_mcp_initialization(attempts - 1)
      else
        raise "MCP client did not initialize in time"
      end
    end
  end

  @doc "Creates a Boruta OAuth client and access token for the given user, returning the token string."
  @spec setup_mcp_oauth_client(map(), String.t()) :: String.t()
  def setup_mcp_oauth_client(user, scope \\ "") do
    {:ok, oauth_client} =
      %Boruta.Ecto.Client{}
      |> Boruta.Ecto.Client.create_changeset(%{
        redirect_uris: ["http://localhost:4000/callback"]
      })
      |> Sanbase.Repo.insert()

    {:ok, token} =
      %Boruta.Ecto.Token{}
      |> Boruta.Ecto.Token.changeset(%{
        client_id: oauth_client.id,
        sub: to_string(user.id),
        scope: scope,
        access_token_ttl: oauth_client.access_token_ttl
      })
      |> Sanbase.Repo.insert()

    token.value
  end

  @doc ~s"""
  `function/0` should return either {:ok, result} or {:error, reason}.

  If the function returns an error, it will be retried `attempts` times, sleeping
  for `sleep` ms in between attempts.
  In case of success, it is immedately returned.
  In case of `attempts` number of errors, the error is returned.
  """

  def try_few_times(function, opts) when is_function(function, 0) do
    attempts = Keyword.fetch!(opts, :attempts)
    sleep = Keyword.fetch!(opts, :sleep)

    case function.() do
      {:ok, result} ->
        {:ok, result}

      {:error, _} = error ->
        if attempts > 1 do
          Process.sleep(sleep)
          try_few_times(function, Keyword.put(opts, :attempts, attempts - 1))
        else
          error
        end
    end
  end

  def wait_event_bus_subscriber(topic) do
    case Sanbase.EventBusTest.EventBusTestSubscriber in EventBus.subscribers(topic) do
      true ->
        :ok

      false ->
        Process.sleep(50)
        wait_event_bus_subscriber(topic)
    end
  end

  defmacro supress_test_console_logging() do
    quote do
      Logger.remove_backend(:console)
      on_exit(fn -> Logger.add_backend(:console) end)
    end
  end

  @doc ~s"""
  Stop the `Sanbase.TaskSupervisor` children when the test exits. Call it from
  `setup`. Sync tests stop every child. Async tests share the supervisor with
  the other tests that run at the same time, so they stop only the tasks they
  started (the ones that have the test in `$callers`).
  """
  defmacro clean_task_supervisor_children() do
    quote do
      test_pid = self()
      # Async DataCase/ConnCase tests own a cache scope (see Sanbase.TestCacheScope)
      async? = Sanbase.TestCacheScope.owner() == test_pid

      on_exit(fn ->
        Sanbase.TestHelpers.terminate_task_supervisor_children(test_pid, async?)
      end)
    end
  end

  @doc false
  def terminate_task_supervisor_children(test_pid, only_own?) do
    Sanbase.TaskSupervisor
    |> Task.Supervisor.children()
    |> Enum.filter(fn child -> not only_own? or started_by?(child, test_pid) end)
    |> Enum.each(&Task.Supervisor.terminate_child(Sanbase.TaskSupervisor, &1))
  end

  defp started_by?(pid, test_pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dict} -> test_pid in Keyword.get(dict, :"$callers", [])
      nil -> false
    end
  end

  def generate_datetimes(from, interval, count) when count >= 1 do
    interval_sec = Sanbase.Utils.DateTime.str_to_sec(interval)

    0..(count - 1) |> Enum.map(fn offset -> Timex.shift(from, seconds: interval_sec * offset) end)
  end
end

defmodule Sanbase.Mock do
  import Mock

  @doc ~s"""
  Return a function of the specified arity that on its N-th call returns the
  result of executing the length(list) % N
  """
  def wrap_consecutives(list, opts) do
    arity = Keyword.fetch!(opts, :arity)
    cycle? = Keyword.get(opts, :cycle?, true)
    do_wrap_consecutives(list, arity, cycle?)
  end

  for arity <- 0..16 do
    @arity arity

    defp do_wrap_consecutives(list, unquote(arity), cycle?) do
      ets_table = Sanbase.TestSetupService.get_ets_table_name()

      # unique_integer cannot collide between concurrently running tests, rand can
      key = {:wrap_consecutive_key, :erlang.unique_integer([:positive])}
      list_length = list |> length()

      fn unquote_splicing(Macro.generate_arguments(@arity, __MODULE__)) ->
        # Start from -1 as the returned position is the one after the applied counter
        # so the first fetched position is 0
        position = :ets.update_counter(ets_table, key, {2, 1}, {key, -1})

        fun =
          case cycle? do
            true ->
              list |> Stream.cycle() |> Enum.at(position)

            false ->
              if(position >= list_length) do
                raise(
                  "Mocked function with wrap_consecutive is called more than #{list_length} times with `cycle?: false`"
                )
              else
                list |> Enum.at(position)
              end
          end

        fun.()
      end
    end
  end

  def init(), do: MapSet.new()

  def prepare_mock(state \\ MapSet.new(), module, fun_name, fun_body, opts \\ [])

  def prepare_mock(state, module, fun_name, fun_body, opts)
      when is_atom(module) and is_atom(fun_name) and is_function(fun_body) do
    passthrough = if Keyword.get(opts, :passthrough, true), do: [:passthrough], else: []
    MapSet.put(state, {module, passthrough, [{fun_name, fun_body}]})
  end

  def prepare_mock2(state \\ MapSet.new(), captured_fun, data, opts \\ [])

  for arity <- 0..16 do
    @arity arity

    def prepare_mock2(state, captured_fun, data, opts)
        when is_function(captured_fun, unquote(arity)) do
      {:name, name} = Function.info(captured_fun, :name)
      {:module, module} = Function.info(captured_fun, :module)
      passthrough = if Keyword.get(opts, :passthrough, true), do: [:passthrough], else: []

      fun = fn unquote_splicing(Macro.generate_arguments(@arity, __MODULE__)) ->
        data
      end

      MapSet.put(state, {module, passthrough, [{name, fun}]})
    end
  end

  def prepare_mocks2(state \\ MapSet.new(), list, opts \\ [])

  def prepare_mocks2(state, list, opts) when is_list(list) do
    Enum.reduce(list, state, fn {captured_fun, data}, acc ->
      prepare_mock2(acc, captured_fun, data, opts)
    end)
  end

  @doc ~s"""
  Run `assert_fun` with the prepared mocks.

  Mocks of `Sanbase.ClickhouseRepo.query/3` go to `Sanbase.ClickhouseFake` when
  the running test is registered with it (DataCase/ConnCase tests), which avoids
  a ~165ms meck recompilation of `Sanbase.ClickhouseRepo` per call and does not
  block async tests. Everything else goes to meck, as before.
  """
  def run_with_mocks(state, assert_fun) do
    entries = Enum.to_list(state)
    {clickhouse_entries, meck_entries} = Enum.split_with(entries, &clickhouse_query_mock?/1)

    owner = if clickhouse_entries != [], do: Sanbase.ClickhouseFake.registration_owner()

    if is_pid(owner) do
      handlers = Enum.map(clickhouse_entries, fn {_, _, [{:query, body}]} -> body end)

      Sanbase.ClickhouseFake.with_handlers(owner, handlers, fn ->
        run_with_meck(meck_entries, assert_fun)
      end)
    else
      run_with_meck(entries, assert_fun)
    end
  end

  defp clickhouse_query_mock?({Sanbase.ClickhouseRepo, _opts, [{:query, body}]}),
    do: is_function(body, 3)

  defp clickhouse_query_mock?(_), do: false

  defp run_with_meck([], assert_fun), do: assert_fun.()

  defp run_with_meck(entries, assert_fun) do
    for {module, _, _} <- entries, Sanbase.MimicHelpers.copied?(module) do
      raise ArgumentError, """
      #{inspect(module)} is stubbed with Mimic in tests (see Sanbase.MimicHelpers), so it must
      not be mocked with meck: meck would silently undo Mimic's copy for the rest of
      the run. Use Mimic.stub(#{inspect(module)}, :function, fn ... end) instead.
      """
    end

    entries
    |> Enum.group_by(fn {module, opts, [{fun, _}]} -> {module, fun, opts} end)
    |> Enum.map(fn {{module, fun, opts}, list} ->
      fun_mocks =
        Enum.map(list, fn {_, _, [{_, body}]} ->
          {fun, body}
        end)

      {module, opts, fun_mocks}
    end)
    |> with_mocks(do: assert_fun.())
  end
end

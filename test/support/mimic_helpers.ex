defmodule Sanbase.MimicHelpers do
  @moduledoc ~s"""
  Call assertions for functions stubbed with Mimic, matching like meck's
  `called/1` (used through Mock's `called/assert_called`).

  `Mimic.calls/3` removes the calls it returns from Mimic's history, but a test
  often checks the same history several times. `calls/3` therefore keeps
  everything it has read in the test process, so `called?/3` sees every call
  made so far in the test.

  `called?/3` matches the arguments with an ETS match spec, as meck does: `:_`
  matches anything and a map pattern matches maps that contain its keys.

      assert called?(Sanbase.Metric, :timeseries_data, [metric, :_, from, to, :_, :_])

  Caveats:

    * Mimic records calls only for stubbed functions; a function that is not
      stubbed in the test is never seen as called.
    * Call it from the test process: the history read is kept in the calling
      process's dictionary.
    * As in any match spec, atoms like `:"$1"` in the pattern are variables.
  """

  # Modules tests stub with Mimic instead of meck. A module listed here must not
  # also be mocked with meck: meck's unload reloads the original module and
  # silently undoes Mimic's copy for the rest of the run. Sanbase.Mock refuses to
  # meck these.
  @copied_modules [Sanbase.Metric]

  @doc "Copy every module in the list with Mimic. Called once from test_helper.exs."
  def copy_modules() do
    Enum.each(@copied_modules, fn module ->
      Mimic.copy(module)

      # Mimic copies a module on its first stub, which would swap the module's code
      # while async tests are running it. Copy it now instead, before any test starts.
      # (Mimic 2.5 API; without it the lazy copy still works.)
      if function_exported?(Mimic.Coordinator, :ensure_copied, 1),
        do: Mimic.Coordinator.ensure_copied(module)
    end)
  end

  @doc "Whether `module` is copied by Mimic and must not be mocked with meck."
  def copied?(module), do: module in @copied_modules

  @doc "Whether `module.fun` was called with arguments matching `args_pattern`."
  def called?(module, fun, args_pattern) when is_list(args_pattern) do
    match_spec = :ets.match_spec_compile([{args_pattern, [], [true]}])
    calls = calls(module, fun, length(args_pattern))
    :ets.match_spec_run(calls, match_spec) != []
  end

  @doc "All argument lists `module.fun/arity` was called with so far in this test."
  def calls(module, fun, arity) do
    key = {__MODULE__, module, fun, arity}
    calls = Process.get(key, []) ++ Mimic.calls(module, fun, arity)
    Process.put(key, calls)
    calls
  end
end

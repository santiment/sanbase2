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
  @copied_modules [
    Sanbase.Metric,
    # The metric adapters (Sanbase.Metric.Helper.metric_modules/0). meck swapped their
    # code globally on every mock, racing processes still running it (fan-out tasks
    # of an earlier test): under load a module was left half restored or unloaded.
    Sanbase.Clickhouse.MetricAdapter,
    Sanbase.Hyperliquid.Bbo.MetricAdapter,
    Sanbase.PricePair.MetricAdapter,
    Sanbase.Price.MetricAdapter,
    Sanbase.Clickhouse.Github.MetricAdapter,
    Sanbase.SocialData.MetricAdapter,
    Sanbase.Twitter.MetricAdapter,
    Sanbase.Clickhouse.TopHolders.MetricAdapter,
    Sanbase.Clickhouse.Uniswap.MetricAdapter,
    Sanbase.BlockchainAddress.MetricAdapter,
    Sanbase.Contract.MetricAdapter,
    # Modules meck swapped globally while other processes call them all the time
    # (every request, log line or query), with the same race as the adapters.
    # A copied module goes through Mimic's GenServer only in a test that stubs
    # it; in the other tests a call costs a couple of ETS lookups.
    DateTime,
    Guardian,
    Req,
    Sentry,
    Sanbase.Repo,
    Sanbase.Utils.Config,
    Sanbase.ApiCallLimit,
    Sanbase.Parallel,
    Sanbase.KafkaExporter,
    Sanbase.Clickhouse.MetricAdapter.Registry,
    Sanbase.PricePair,
    Sanbase.Signal.SignalAdapter,
    Sanbase.Transfers,
    Sanbase.Clickhouse.TopHolders,
    Sanbase.Alert.UserTrigger,
    # The most mocked of the rest: each meck cycle recompiled the module twice
    Sanbase.InternalServices.Ethauth,
    Sanbase.SmartContracts.UniswapPair,
    Sanbase.AI.Embedding,
    Sanbase.RepoReader.Utils,
    Sanbase.Balance,
    Sanbase.Accounts.Turnstile,
    Sanbase.Clickhouse.Label,
    Sanbase.PresignedS3Url.S3,
    Sanbase.SmartContracts.Utils,
    Sanbase.Queries,
    Sanbase.SocialData.TrendingStories,
    Sanbase.AI.AcademyAIService,
    Sanbase.Billing.BusinessClients.Report,
    Sanbase.Billing.BusinessClients.ClientUsage,
    Sanbase.Billing.InvoiceMirror,
    Sanbase.Billing.InvoiceMirror.SyncJob,
    HTTPoison,
    Sanbase.StripeApi,
    Sanbase.TemplateMailer,
    Sanbase.Messaging.Discord,
    Sanbase.SocialData.TrendingWords,
    Sanbase.Telegram,
    Sanbase.Clickhouse.HistoricalBalance,
    Sanbase.Price,
    Sanbase.Signal
  ]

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

  @doc ~s"""
  Stub with Mimic from Mock-style `{module, opts, [function: impl]}` tuples, so
  `with_mocks(mocks) do ... end` becomes `stub_mocks(mocks)` followed by the
  body. `opts` are ignored: functions without a stub stay real, like meck's
  `:passthrough`. The stubs last until the end of the test.
  """
  def stub_mocks(mocks) when is_list(mocks) do
    for {module, _opts, functions} <- mocks do
      record_all_calls(module)
      for {name, impl} <- functions, do: stub(module, name, impl)
    end

    :ok
  end

  @doc ~s"""
  Like meck's `with_mocks`: the stubs apply only while `fun` runs. Afterwards
  each stubbed function goes back to what it was: the stub an earlier
  `stub_mocks/1` or `with_stubs/2` set, or its real implementation. (A stub set
  with `Mimic.stub/3` directly is not tracked, so it is not restored.)

      with_stubs([{StripeApi, [], [create_customer: fn _ -> {:ok, customer} end]}], fn ->
        ...
      end)
  """
  def with_stubs(mocks, fun) when is_list(mocks) and is_function(fun, 0) do
    previous = Process.get({__MODULE__, :stubs}, %{})
    stub_mocks(mocks)

    try do
      fun.()
    after
      for {module, _opts, functions} <- mocks, {name, impl} <- functions do
        key = {module, name, arity(impl)}

        case Map.fetch(previous, key) do
          {:ok, earlier} -> stub(module, name, earlier)
          :error -> stub_original(module, name, arity(impl))
        end
      end

      Process.put({__MODULE__, :stubs}, previous)
    end
  end

  # Mimic.stub/3 that remembers the stub, so with_stubs/2 can restore it
  defp stub(module, name, impl) do
    Mimic.stub(module, name, impl)
    stubs = Process.get({__MODULE__, :stubs}, %{})
    Process.put({__MODULE__, :stubs}, Map.put(stubs, {module, name, arity(impl)}, impl))
  end

  defp arity(fun), do: :erlang.fun_info(fun)[:arity]

  # meck's :passthrough history has every call to the mocked module, so tests
  # assert `called`/`assert_not_called` on functions they never stubbed. Mimic
  # records only stubbed functions: stub all of them once per test as
  # passthroughs (the explicit stubs replace them).
  defp record_all_calls(module) do
    key = {__MODULE__, :recording, module}

    if not Process.get(key, false) do
      for {name, arity} <- module.__info__(:functions),
          not String.starts_with?(Atom.to_string(name), "__") do
        Mimic.stub(module, name, passthrough(module, name, arity))
      end

      Process.put(key, true)
    end
  end

  for arity <- 0..12 do
    args = Macro.generate_arguments(arity, __MODULE__)

    defp passthrough(module, name, unquote(arity)) do
      fn unquote_splicing(args) -> Mimic.call_original(module, name, unquote(args)) end
    end
  end

  @doc "Whether `module.fun` was called with arguments matching `args_pattern`."
  def called?(module, fun, args_pattern) when is_list(args_pattern) do
    match_spec = :ets.match_spec_compile([{args_pattern, [], [true]}])
    calls = calls(module, fun, length(args_pattern))
    :ets.match_spec_run(calls, match_spec) != []
  end

  @doc ~s"""
  Make `module.name/arity` run its real implementation again (still recording
  calls), undoing an earlier stub in the test.
  """
  def stub_original(module, name, arity) do
    Mimic.stub(module, name, passthrough(module, name, arity))
  end

  @doc "How many calls to `module.fun` matched `args_pattern` (see `called?/3`)."
  def call_count(module, fun, args_pattern) when is_list(args_pattern) do
    match_spec = :ets.match_spec_compile([{args_pattern, [], [true]}])
    module |> calls(fun, length(args_pattern)) |> :ets.match_spec_run(match_spec) |> length()
  end

  @doc ~s"""
  Every recorded call to `module` in this test, shaped like Mock's
  `call_history/1`: `{pid, {module, function, args}, result}`. Mimic keeps no
  pid or result (both are nil here), and calls are grouped by function rather
  than ordered across functions.
  """
  def call_history(module) do
    for {name, arity} <- module.__info__(:functions),
        not String.starts_with?(Atom.to_string(name), "__"),
        args <- calls(module, name, arity) do
      {nil, {module, name, args}, nil}
    end
  end

  @doc "All argument lists `module.fun/arity` was called with so far in this test."
  def calls(module, fun, arity) do
    key = {__MODULE__, module, fun, arity}
    calls = Process.get(key, []) ++ Mimic.calls(module, fun, arity)
    Process.put(key, calls)
    calls
  end
end

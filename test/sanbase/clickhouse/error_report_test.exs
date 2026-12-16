defmodule Sanbase.Clickhouse.ErrorReportTest do
  use Sanbase.DataCase, async: false

  import ExUnit.CaptureLog

  alias Sanbase.ClickhouseRepo
  alias Sanbase.Clickhouse.ErrorReport
  alias Sanbase.MimicHelpers

  @illegal_aggregation "Code: 184. DB::Exception: Aggregate function sum(events) is found " <>
                         "inside another aggregate function in query: While processing " <>
                         "sum(events) AS events. (ILLEGAL_AGGREGATION) (version 26.3.62.3 (official build))"

  @memory_limit "Code: 241. DB::Exception: Memory limit (total) exceeded: would use 56.00 GiB. " <>
                  "(MEMORY_LIMIT_EXCEEDED) (version 26.3.62.3 (official build))"

  setup do
    MimicHelpers.stub_mocks([
      {Sentry, [],
       [
         capture_message: fn _, _ -> {:ok, ""} end,
         capture_exception: fn _, _ -> {:ok, ""} end
       ]}
    ])
  end

  test "an error in one of our queries is reported, grouped by its code and message" do
    run_with_query_error(@illegal_aggregation, fn ->
      assert {:error, _} = ClickhouseRepo.query_transform("SELECT 1", [], & &1)
    end)

    assert [["ClickHouse query error: ILLEGAL_AGGREGATION", opts]] =
             MimicHelpers.calls(Sentry, :capture_message, 2)

    assert ["clickhouse_query_error", "ILLEGAL_AGGREGATION", message_key] = opts[:fingerprint]
    assert message_key =~ "Aggregate function sum(events) is found inside another"
    assert opts[:tags] == %{clickhouse_error_code: "ILLEGAL_AGGREGATION"}
    assert opts[:extra].function == "query_transform/3"
    assert opts[:extra].reason =~ "Aggregate function sum(events)"
  end

  test "a syntax error with an uppercase token in parentheses is reported by its code" do
    error =
      "Code: 62. DB::Exception: Syntax error: failed at position 30 (BY) (line 2, col 7): " <>
        "BY dt. Expected one of: token sequence, Dot, token. " <>
        "(SYNTAX_ERROR) (version 26.3.62.3 (official build))"

    run_with_query_error(error, fn ->
      assert {:error, _} = ClickhouseRepo.query_transform("SELECT 1", [], & &1)
    end)

    refute MimicHelpers.called?(Sentry, :capture_exception, [:_, :_])

    assert [["ClickHouse query error: SYNTAX_ERROR", opts]] =
             MimicHelpers.calls(Sentry, :capture_message, 2)

    assert opts[:extra].reason =~ "failed at position 30 (BY) (line 2, col 7)"
  end

  test "an error without a code is returned as an error" do
    run_with_query_error("Code: 62. DB::Exception: Something failed", fn ->
      assert {:error, error} =
               ClickhouseRepo.query_transform("SELECT 1", [], & &1, propagate_error: true)

      assert error =~ "Something failed"
      refute error =~ "no match of right hand side"
    end)

    refute MimicHelpers.called?(Sentry, :capture_exception, [:_, :_])
  end

  test "memory-limit errors are not reported" do
    run_with_query_error(@memory_limit, fn ->
      assert {:error, _} = ClickhouseRepo.query_transform("SELECT 1", [], & &1)
    end)

    refute MimicHelpers.called?(Sentry, :capture_message, [:_, :_])
  end

  test "errors in SQL written by users are not reported" do
    run_with_query_error(@illegal_aggregation, fn ->
      assert {:error, _} = ClickhouseRepo.query_transform_with_metadata("SELECT 1", [], & &1)
    end)

    refute MimicHelpers.called?(Sentry, :capture_message, [:_, :_])
  end

  test "an exception in the transform function is reported" do
    Sanbase.Mock.prepare_mock2(
      &ClickhouseRepo.query/3,
      {:ok, %{rows: [[~U[2026-12-03 00:00:00Z]]]}}
    )
    |> Sanbase.Mock.run_with_mocks(fn ->
      capture_log(fn ->
        assert {:error, _} =
                 ClickhouseRepo.query_transform("SELECT max(dt)", [], fn [timestamp] ->
                   DateTime.from_unix!(timestamp)
                 end)
      end)
    end)

    assert [[%FunctionClauseError{}, opts]] = MimicHelpers.calls(Sentry, :capture_exception, 2)
    assert opts[:extra].function == "query_transform/3"
  end

  test "a dropped connection is not reported" do
    error = %DBConnection.ConnectionError{message: "connection closed"}
    ErrorReport.report_exception(error, error.message, [], "query_transform/3", [])

    refute MimicHelpers.called?(Sentry, :capture_exception, [:_, :_])
  end

  test "for users whose activity traces are hidden the message is left out" do
    error = "(ILLEGAL_AGGREGATION) Aggregate function sum(events) is found"
    ErrorReport.report_error(error, "query_transform/3", activity_traces_hidden: true)

    assert [[_, opts]] = MimicHelpers.calls(Sentry, :capture_message, 2)
    assert opts[:fingerprint] == ["clickhouse_query_error", "ILLEGAL_AGGREGATION"]
    assert opts[:extra] == %{function: "query_transform/3"}
  end

  test "the same error for different values and an echoed query is one group" do
    bitcoin =
      "(UNKNOWN_IDENTIFIER) Missing columns: 'value' while processing query: " <>
        "'SELECT value FROM t WHERE slug = 'bitcoin''"

    ethereum = "(UNKNOWN_IDENTIFIER) Missing columns: 'value' in query: SELECT 1"
    other = "(UNKNOWN_IDENTIFIER) Unknown function sumz"

    assert ErrorReport.group_message(bitcoin) == ErrorReport.group_message(ethereum)
    refute ErrorReport.group_message(bitcoin) == ErrorReport.group_message(other)
    refute ErrorReport.group_message(bitcoin) =~ "bitcoin"
  end

  test "for users whose activity traces are hidden an exception is sent without its data" do
    exception = %MatchError{term: {:error, "secret value"}}
    stacktrace = [{Mod, :fun, [:secret_arg], [file: ~c"lib/mod.ex", line: 1]}]

    ErrorReport.report_exception(exception, Exception.message(exception), stacktrace, "f/3",
      activity_traces_hidden: true
    )

    refute MimicHelpers.called?(Sentry, :capture_exception, [:_, :_])
    assert [[title, opts]] = MimicHelpers.calls(Sentry, :capture_message, 2)
    assert title =~ "MatchError"
    refute inspect({title, opts}) =~ "secret"
    assert opts[:stacktrace] == [{Mod, :fun, 1, [file: ~c"lib/mod.ex", line: 1]}]
  end

  defp run_with_query_error(error, fun) do
    Sanbase.Mock.prepare_mock2(&ClickhouseRepo.query/3, {:error, error})
    |> Sanbase.Mock.run_with_mocks(fn -> capture_log(fun) end)
  end
end

defmodule Sanbase.Clickhouse.ErrorReport do
  @moduledoc ~s"""
  Send to Sentry the ClickHouse errors that point to a bug in our own queries.

  `Sanbase.ClickhouseRepo` logs every failed query at warning level. Most of them
  are expected (timeouts, memory limits, quota, dropped connections), but some
  mean that a query we wrote is broken: an unknown column, an aggregate inside
  an aggregate, a wrong type. Those are only seen in Sentry if they are sent
  explicitly.

  Reported:
  - errors with one of the codes in `reported_error_codes/0`;
  - exceptions that are not a ClickHouse or connection error, such as a
    `FunctionClauseError` raised by the transform function of a query.

  Not reported:
  - queries run with `propagate_error: true`. These are the SQL queries written
    by users (`Sanbase.Queries.Executor`), whose errors are their own;
  - timeouts, memory-limit, quota and every other code not in the list.

  Errors are grouped by their code and their message, without the echoed query,
  quoted values, ids and numbers. For users whose activity traces are hidden the
  message is left out, and an exception is sent only by its type, see
  `Sanbase.Sentry.HiddenException`.
  """

  alias Sanbase.Sentry.Throttle

  @reported_error_codes ~w(
    UNKNOWN_IDENTIFIER
    ILLEGAL_AGGREGATION
    NOT_AN_AGGREGATE
    SYNTAX_ERROR
    UNKNOWN_FUNCTION
    UNKNOWN_AGGREGATE_FUNCTION
    UNKNOWN_TABLE
    UNKNOWN_DATABASE
    UNKNOWN_SETTING
    THERE_IS_NO_COLUMN
    NOT_FOUND_COLUMN_IN_BLOCK
    AMBIGUOUS_COLUMN_NAME
    ILLEGAL_COLUMN
    ILLEGAL_PREWHERE
    ILLEGAL_TYPE_OF_ARGUMENT
    NUMBER_OF_ARGUMENTS_DOESNT_MATCH
    NO_COMMON_TYPE
    TYPE_MISMATCH
    CANNOT_CONVERT_TYPE
  )

  # Errors of the database and of the connection. A ClickHouse error with a code
  # is judged by its code before this list is checked.
  @database_exceptions [
    Ch.Error,
    DBConnection.ConnectionError,
    DBConnection.OwnershipError,
    Mint.TransportError,
    Mint.HTTPError
  ]

  @doc false
  def reported_error_codes(), do: @reported_error_codes

  @doc ~s"""
  Report a query that returned an error.
  """
  @spec report_error(String.t(), String.t(), Keyword.t()) :: :ok
  def report_error(error_message, function_executed, opts) do
    code = Sanbase.ClickhouseRepo.error_code(error_message)

    if report?(opts) and code in @reported_error_codes do
      hidden? = Keyword.get(opts, :activity_traces_hidden, false)
      reason = strip_code(error_message)

      Sentry.capture_message("ClickHouse query error: #{code}",
        level: :error,
        stacktrace: caller_stacktrace(),
        tags: %{clickhouse_error_code: code},
        extra: extra(function_executed, reason, hidden?),
        fingerprint: ["clickhouse_query_error", code | message_key(reason, hidden?)]
      )
    end

    :ok
  end

  @doc ~s"""
  Report an exception raised while a query was run or its rows transformed.
  """
  @spec report_exception(
          Exception.t(),
          String.t(),
          Exception.stacktrace(),
          String.t(),
          Keyword.t()
        ) ::
          :ok
  def report_exception(exception, error_message, stacktrace, function_executed, opts) do
    cond do
      not report?(opts) ->
        :ok

      Sanbase.ClickhouseRepo.error_code(error_message) != nil ->
        report_error(error_message, function_executed, opts)

      exception.__struct__ in @database_exceptions or
          Sanbase.ClickhouseRepo.timeout_error?(error_message) ->
        :ok

      Keyword.get(opts, :activity_traces_hidden, false) ->
        Sanbase.Sentry.HiddenException.capture(exception, stacktrace,
          title: "Exception in ClickHouse #{function_executed}",
          tags: %{clickhouse_error_code: "exception"},
          extra: %{function: function_executed}
        )

      true ->
        Sentry.capture_exception(exception,
          stacktrace: stacktrace,
          tags: %{clickhouse_error_code: "exception"},
          extra: %{function: function_executed}
        )

        :ok
    end
  end

  defp report?(opts), do: not Keyword.get(opts, :propagate_error, false)

  defp extra(function_executed, reason, hidden?) do
    if hidden? or is_nil(reason) do
      %{function: function_executed}
    else
      %{function: function_executed, reason: String.slice(reason, 0, 1000)}
    end
  end

  defp message_key(_reason, true = _hidden?), do: []
  defp message_key(reason, false), do: [group_message(reason)]

  @query_echo_regex ~r/\s*(while processing query|in query):.*/is

  # The same broken query run for different assets must be one issue. Drop the
  # echoed query and quoted values such as slugs, then ids and numbers.
  @doc false
  def group_message(reason) do
    reason
    |> String.replace(@query_echo_regex, "")
    |> String.replace(~r/'[^']*'|"[^"]*"|`[^`]*`/, "?")
    |> Throttle.normalize()
    |> String.slice(0, 200)
  end

  # "[log id] (CODE) message" becomes "message"
  defp strip_code(error_message) do
    String.replace(error_message, ~r/^(?:\[[^\]]*\]\s*)?\([A-Z][A-Z0-9_]*\)\s*/, "")
  end

  # Where in our code the query was run. Drop the frames of this module and of
  # the repo, so Sentry shows the caller.
  defp caller_stacktrace() do
    {:current_stacktrace, stacktrace} = Process.info(self(), :current_stacktrace)

    Enum.drop_while(stacktrace, fn {module, _fun, _arity, _location} ->
      module in [__MODULE__, Sanbase.ClickhouseRepo, Process]
    end)
  end
end

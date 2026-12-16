defmodule Sanbase.ClickhouseRepo do
  @moduledoc ~s"""
  Module for interacting with the Clickhouse database.

  In case a read-only user is needed (as when the query to be executed
  is provided by an external user), dynamically switch the pool of
  connections with the one of a user with RO permissions:
  `Sanbase.ClickhouseRepo.put_dynamic_repo(Sanbase.ClickhouseRepo.ReadOnly)`
  """

  env = Application.compile_env(:sanbase, :env)
  @adapter if env == :test, do: Ecto.Adapters.Postgres, else: Ecto.Adapters.ClickHouse

  use Ecto.Repo, otp_app: :sanbase, adapter: @adapter

  alias Sanbase.Utils.Config
  alias Sanbase.Accounts.ActivityTracesConfig
  require Logger

  def enabled?() do
    case Config.module_get(__MODULE__, :clickhouse_repo_enabled?) do
      true -> true
      false -> false
      nil -> System.get_env("CLICKHOUSE_REPO_ENABLED", "true") |> String.to_existing_atom()
    end
  end

  @doc """
  Dynamically loads the repository url from the
  CLICKHOUSE_DATABASE_URL environment variable.
  """
  def init(_, opts) do
    pool_size = Config.module_get(__MODULE__, :pool_size) |> Sanbase.Math.to_integer()

    opts =
      opts
      |> Keyword.put(:pool_size, pool_size)
      |> Keyword.put(:url, System.get_env("CLICKHOUSE_DATABASE_URL"))

    {:ok, opts}
  end

  @doc ~s"""
  Execute a query and apply `transform_fn/1` on each row of the result.

  ## Example

      query = Sanbase.Clickhouse.Query.new(
        "SELECT slug, price FROM metrics WHERE slug = {{slug}}",
        %{slug: "bitcoin"}
      )

      {:ok, results} = ClickhouseRepo.query_transform(query, fn [slug, price] -> {slug, price} end)
  """
  @spec query_transform(Sanbase.Clickhouse.Query.t(), (list() -> any())) ::
          {:ok, any()} | {:error, String.t()}
  @spec query_transform(String.t(), list() | map(), (list() -> any())) ::
          {:ok, any()} | {:error, String.t()}
  def query_transform(%Sanbase.Clickhouse.Query{} = query, transform_fn) do
    query = add_metadata_to_query(query)
    ctx = query.context

    with {:ok, %{sql: sql, args: args}} <- Sanbase.Clickhouse.Query.get_sql_args(query) do
      query_transform(sql, args, transform_fn, ctx: ctx)
    end
  end

  defp add_metadata_to_query(query) do
    type = System.get_env("CONTAINER_TYPE") || "all"

    request_id = (Process.get(:"$logger_metadata$") || %{}) |> Map.get(:request_id)
    {_, [_process_info_call | rest_stacktrace]} = Process.info(self(), :current_stacktrace)

    stacktrace =
      Enum.take(rest_stacktrace, 5) |> :erlang.term_to_binary() |> :zlib.gzip() |> Base.encode64()

    query
    |> Sanbase.Clickhouse.Query.add_leading_comment("sanbase_container_type #{type}")
    |> Sanbase.Clickhouse.Query.extend_log_comment(%{
      sanbase_container_type: type,
      owner: "backend",
      team: "backend",
      repo: "sanbase2",
      graphql_request_log_id: request_id,
      stacktrace: stacktrace
    })
  end

  def query_transform(query, args, transform_fn, opts \\ []) do
    case execute_query_transform(query, args, opts) do
      {:ok, result} ->
        {:ok, Enum.map(result.rows, transform_fn)}

      {:error, error} ->
        {:error, error}
    end
  rescue
    e ->
      log_and_return_error_from_exception(e, "query_transform/3", __STACKTRACE__, opts)
  end

  @doc ~s"""
  Execute a query and apply the transform_fn on every row the result.
  Return a map with the transformed rows alongside some metadata -
  the query id, column names and a short summary of the used resources
  """
  @spec query_transform_with_metadata(Sanbase.Clickhouse.Query.t(), (list() -> list())) ::
          {:ok, Map.t()} | {:error, String.t()}
  @spec query_transform_with_metadata(String.t(), list() | map(), (list() -> list())) ::
          {:ok, Map.t()} | {:error, String.t()}
  def query_transform_with_metadata(%Sanbase.Clickhouse.Query{} = query, transform_fn) do
    query = add_metadata_to_query(query)
    ctx = query.context

    with {:ok, %{sql: sql, args: args}} <- Sanbase.Clickhouse.Query.get_sql_args(query) do
      query_transform_with_metadata(sql, args, transform_fn, ctx: ctx)
    end
  end

  def query_transform_with_metadata(query, args, transform_fn, opts \\ []) do
    case execute_query_transform_with_metadata(query, args, [propagate_error: true] ++ opts) do
      {:ok, metadata} ->
        {:ok,
         %{
           rows: Enum.map(metadata.rows, transform_fn),
           column_names: metadata.column_names,
           column_types: metadata.column_types,
           query_id: metadata.query_id,
           summary: metadata.summary
         }}

      {:error, error} ->
        {:error, error}
    end
  rescue
    e ->
      log_and_return_error_from_exception(
        e,
        "query_transform_with_metadata/3",
        __STACKTRACE__,
        [propagate_error: true] ++ opts
      )
  end

  @doc ~s"""
  Execute a query and reduce all the rows, starting with `init` as initial accumulator
  and using `reducer` for every row.

  ## Example

      query = Sanbase.Clickhouse.Query.new(
        "SELECT price FROM metrics WHERE slug = {{slug}}",
        %{slug: "bitcoin"}
      )

      {:ok, sum} = ClickhouseRepo.query_reduce(query, 0, fn [price], acc -> acc + price end)
  """
  @spec query_reduce(Sanbase.Clickhouse.Query.t(), acc, (list(), acc -> acc)) ::
          {:ok, Map.t()} | {:error, String.t()}
        when acc: any
  @spec query_reduce(String.t(), list() | map(), acc, (list(), acc -> acc)) ::
          {:ok, Map.t()} | {:error, String.t()}
        when acc: any
  def query_reduce(%Sanbase.Clickhouse.Query{} = query, init, reducer) do
    query = add_metadata_to_query(query)
    ctx = query.context

    with {:ok, %{sql: sql, args: args}} <- Sanbase.Clickhouse.Query.get_sql_args(query) do
      query_reduce(sql, args, init, reducer, ctx: ctx)
    end
  end

  def query_reduce(query, args, init, reducer, opts \\ []) do
    maybe_store_executed_clickhouse_sql(query, args)
    maybe_print_interpolated_query(query, args, Keyword.get(opts, :ctx))

    case run_query(query, args, []) do
      {:ok, result} ->
        {:ok, Enum.reduce(result.rows, init, reducer)}

      {:error, error} ->
        log_and_return_error(error, "query_reduce/4", opts)
    end
  rescue
    e ->
      log_and_return_error_from_exception(e, "query_reduce/4", __STACKTRACE__, opts)
  end

  defp execute_query_transform(query, args, opts) do
    maybe_store_executed_clickhouse_sql(query, args)
    maybe_print_interpolated_query(query, args, Keyword.get(opts, :ctx))

    case run_query(query, args, []) do
      {:ok, result} ->
        {:ok, result}

      {:error, error} ->
        log_and_return_error(error, "query_transform/3", opts)
    end
  end

  defp execute_query_transform_with_metadata(query, args, opts) do
    maybe_store_executed_clickhouse_sql(query, args)
    maybe_print_interpolated_query(query, args, Keyword.get(opts, :ctx))

    # decode: false returns the raw RowBinary response (data + HTTP headers) instead of
    # decoded rows, so decode_result_with_metadata/1 can keep the column_types, query_id
    # and summary the driver's decode discards.
    case run_query(query, args, decode: false) do
      {:ok, result} ->
        {:ok, decode_result_with_metadata(result)}

      {:error, error} ->
        log_and_return_error(error, "query_transform_with_metadata/3", opts)
    end
  end

  # Every query goes through here. In the test build, Sanbase.ClickhouseFake
  # (test/support) answers it when the running test registered a handler, and
  # otherwise passes it to query/3. Other builds call query/3 directly.
  if Application.compile_env(:sanbase, :env) == :test do
    defp run_query(query, args, opts),
      do: Sanbase.ClickhouseFake.dispatch(__MODULE__, query, args, opts)
  else
    @compile {:inline, run_query: 3}
    defp run_query(query, args, opts), do: __MODULE__.query(query, args, opts)
  end

  @masked_error_message "Cannot execute database query. If issue persists please contact Santiment Support."

  @timeout_error_message """
  The query took too long to complete. An API call that requests many \
  fields or subqueries executes many database queries whose runtimes add up — \
  try requesting fewer fields per call, narrowing the from/to range, using a \
  bigger interval, or splitting the call into several smaller ones. If the \
  issue persists please contact Santiment Support.\
  """

  # Mint's bare "timeout", DBConnection's "timed out"/"dropped from queue", ClickHouse's
  # TIMEOUT_EXCEEDED (docs/timeouts.md). The word boundaries keep `timeout_ms` from reading
  # as a timeout, hence the separate TIMEOUT_EXCEEDED branch.
  @timeout_error_regex ~r/\btimed?\s*out\b|\btimeout_exceeded\b|\bdropped\s+from\s+queue\b/i

  # ClickHouse echoes the offending SQL back; drop it, or a query containing "timeout" is
  # misclassified.
  @query_echo_regex ~r/while processing query:/i

  @doc false
  def timeout_error?(message) when is_binary(message) do
    message
    |> String.split(@query_echo_regex, parts: 2)
    |> hd()
    |> String.match?(@timeout_error_regex)
  end

  def timeout_error?(_), do: false

  # transform_error_string/1 puts the code first, so a "(CODE)" inside echoed SQL is ignored
  @error_code_regex ~r/^(?:\[[^\]]*\]\s*)?\(([A-Z][A-Z0-9_]*)\)/

  @doc false
  def error_code(message) when is_binary(message) do
    case Regex.run(@error_code_regex, message, capture: :all_but_first) do
      [code] -> code
      nil -> nil
    end
  end

  def error_code(_), do: nil

  defp log_and_return_error_from_exception(
         %{} = exception,
         function_executed,
         stacktrace,
         opts
       ) do
    propagate_error = Keyword.get(opts, :propagate_error, false)

    log_id = UUID.uuid4()
    error_message = extract_error_from_stacktrace(stacktrace) || Exception.message(exception)

    # ClickHouse errors and stacktraces can embed the user's params/SQL, so for
    # activity_traces_hidden users the logs keep only a correlatable breadcrumb. The
    # returned error keeps the real message - it goes to the user who ran the query.
    if activity_traces_hidden?(opts) do
      Logger.warning(
        "[#{log_id}] Cannot execute ClickHouse #{function_executed}. Reason hidden (activity_traces_hidden)"
      )
    else
      Logger.warning("""
      [#{log_id}] Cannot execute ClickHouse #{function_executed}. Reason: #{error_message}

      Stacktrace:
      #{Exception.format_stacktrace()}
      """)
    end

    Sanbase.Clickhouse.ErrorReport.report_exception(
      exception,
      error_message,
      stacktrace,
      function_executed,
      report_opts(opts)
    )

    {:error, "[#{log_id}] #{user_facing_error_message(error_message, propagate_error)}"}
  end

  defp log_and_return_error(error, function_executed, opts) do
    propagate_error = Keyword.get(opts, :propagate_error, false)
    log_id = UUID.uuid4()

    error_message = extract_error_from_error(error)

    if activity_traces_hidden?(opts) do
      Logger.warning(
        "[#{log_id}] Cannot execute ClickHouse #{function_executed}. Reason hidden (activity_traces_hidden)"
      )
    else
      Logger.warning(
        "[#{log_id}] Cannot execute ClickHouse #{function_executed}. Reason: #{error_message}"
      )
    end

    Sanbase.Clickhouse.ErrorReport.report_error(
      error_message,
      function_executed,
      report_opts(opts)
    )

    {:error, "[#{log_id}] #{user_facing_error_message(error_message, propagate_error)}"}
  end

  defp report_opts(opts) do
    [
      propagate_error: Keyword.get(opts, :propagate_error, false),
      activity_traces_hidden: activity_traces_hidden?(opts)
    ]
  end

  defp user_facing_error_message(error_message, propagate_error) do
    cond do
      propagate_error -> error_message
      timeout_error?(error_message) -> @timeout_error_message
      true -> @masked_error_message
    end
  end

  # The ctx threaded through `opts` by the Query-struct entry points, falling back to the
  # ambient context for bare-SQL callers that carry none.
  defp activity_traces_hidden?(opts) do
    ctx = Keyword.get(opts, :ctx) || Sanbase.RequestContext.current()
    ActivityTracesConfig.hidden?(:hide_ch_error_logs, ctx)
  end

  defp extract_error_from_stacktrace(stacktrace) do
    line_with_exception =
      Enum.find_value(stacktrace, fn
        {_, _, [<<_::binary>> = line | _], _} ->
          if String.contains?(line, "DB::Exception"), do: line

        _ ->
          nil
      end)

    case line_with_exception do
      nil -> nil
      line -> transform_error_string(line)
    end
  end

  defp extract_error_from_error(%{message: message}) do
    transform_error_string(message)
  end

  defp extract_error_from_error(error) when is_list(error) do
    Enum.join(error) |> transform_error_string()
  end

  defp extract_error_from_error(error) when is_binary(error), do: transform_error_string(error)
  defp extract_error_from_error(error), do: inspect(error)

  defp transform_error_string(error_str) do
    case String.split(error_str, "DB::Exception: ") do
      [error_str] ->
        error_str

      [_ | _] = split_error ->
        error = List.last(split_error)

        {error_code, error_msg} = split_error_code(error)

        error_msg =
          case String.split(error_msg, "SETTINGS log_comment", parts: 2) do
            [_] ->
              error_msg

            [stripped_error_msg, _] ->
              # Drop the SETTINGS fragment: backend preprocessing appends it, the user did
              # not write it.
              stripped_error_msg
          end

        "#{error_code} #{error_msg}" |> String.trim()
    end
  end

  # ClickHouse puts the code at the end: "<message> (CODE) (version ...)". The message can
  # have uppercase words in parentheses too, like the failing token of a syntax error, so
  # the code is the last match.
  defp split_error_code(error) do
    case Regex.run(~r/\A(.*)(\([A-Z][A-Z0-9_]*\))/s, error, capture: :all_but_first) do
      [error_msg, error_code] -> {error_code, error_msg}
      nil -> {"", error}
    end
  end

  # With `__store_executed_clickhouse_sql__` set by MetricResolver, store the executed SQL
  # with its parameters interpolated.
  defp maybe_store_executed_clickhouse_sql(query, params) do
    if Process.get(:__store_executed_clickhouse_sql__, false) do
      list = Process.get(:__executed_clickhouse_sql_list__, [])

      # Interpolated so the query can be copy-pasted
      interpolated_query = get_interpolated_query(query, params)
      Process.put(:__executed_clickhouse_sql_list__, [interpolated_query | list])

      :ok
    end
  rescue
    _ -> :ok
  end

  case Mix.env() do
    :dev ->
      # In dev with PRINT_CLICKHOUSE_SQL, the interpolated query is printed ready to run -
      # never for `activity_traces_hidden` users. The ctx comes from the Query-struct entry
      # points, falling back to `RequestContext.current/0` for callers without one.
      defp maybe_print_interpolated_query(query, params, ctx) do
        ctx = ctx || Sanbase.RequestContext.current()

        if System.get_env("PRINT_INTERPOLATED_CLICKHOUSE_SQL") in ["true", "1"] and
             not ActivityTracesConfig.hidden?(:hide_interpolated_sql, ctx) do
          IO.puts(
            IO.ANSI.format([
              :light_blue,
              "---\n",
              get_interpolated_query(query, params),
              "\n---"
            ])
          )
        end
      end

    _ ->
      defp maybe_print_interpolated_query(_query, _params, _ctx), do: :ok
  end

  defp get_interpolated_query(query, params) do
    Sanbase.Clickhouse.Query.interpolate(query, params)
  end

  defp decode_result_with_metadata(result) do
    base_metadata = %{
      query_id: extract_query_id(result),
      summary: extract_summary(result)
    }

    case decode_row_binary_result(result) do
      {:ok, decoded} ->
        Map.merge(base_metadata, decoded)

      :error ->
        %{
          rows: Map.get(result, :rows, []),
          column_names: Map.get(result, :columns),
          column_types: extract_column_types(result)
        }
        |> Map.merge(base_metadata)
    end
  end

  defp decode_row_binary_result(result) do
    with "RowBinaryWithNamesAndTypes" <- get_header(result, "x-clickhouse-format"),
         data when not is_nil(data) <- Map.get(result, :data),
         {:ok, column_names, column_types, rows_binary} <-
           Ch.RowBinary.decode_header(IO.iodata_to_binary(data)) do
      {:ok,
       %{
         rows: Ch.RowBinary.decode_rows(rows_binary, column_types),
         column_names: column_names,
         column_types: normalize_column_types(column_types)
       }}
    else
      _ -> :error
    end
  end

  defp extract_query_id(result) do
    Map.get(result, :query_id) || get_header(result, "x-clickhouse-query-id")
  end

  defp extract_summary(result) do
    case Map.get(result, :summary) do
      nil ->
        case get_header(result, "x-clickhouse-summary") do
          nil ->
            %{}

          json_str ->
            case Jason.decode(json_str) do
              {:ok, summary} ->
                summary

              {:error, error} ->
                Logger.error("Failed to decode x-clickhouse-summary header: #{inspect(error)}")
                %{}
            end
        end

      summary ->
        summary
    end
  end

  defp extract_column_types(result) do
    case Map.get(result, :column_types) do
      nil -> nil
      column_types -> normalize_column_types(column_types)
    end
  end

  defp normalize_column_types(column_types) do
    Enum.map(column_types, &normalize_column_type/1)
  end

  defp normalize_column_type(type) when is_binary(type), do: type
  # Ch.Types.encode handles {:datetime, tz} only for a binary tz, but
  # RowBinary.decode_header returns {:datetime, nil} for a plain DateTime. Same for
  # {:datetime64, precision, nil}.
  defp normalize_column_type({:datetime, nil}), do: "DateTime"
  defp normalize_column_type({:datetime64, p, nil}), do: "DateTime64(#{p})"

  defp normalize_column_type(type) do
    Ch.Types.encode(type) |> IO.iodata_to_binary()
  rescue
    _ -> inspect(type)
  end

  defp get_header(result, header_name) do
    case Map.get(result, :headers) do
      headers when is_list(headers) ->
        downcased = String.downcase(header_name)

        Enum.find_value(headers, fn
          {name, value} -> if String.downcase(name) == downcased, do: value
          _ -> nil
        end)

      _ ->
        nil
    end
  end
end

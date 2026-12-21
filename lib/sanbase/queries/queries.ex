defmodule Sanbase.Queries do
  @moduledoc ~s"""
  Boundary module for Santiment Queries.

  Handles query CRUD, execution against Clickhouse, and association with dashboards.
  Use `run_query/4` to execute a query, `get_query/2` and `create_query/2` for lookup and creation,
  and the dashboard-related functions for mapping queries to dashboards.
  """
  alias Sanbase.Repo
  alias Sanbase.Queries
  alias Sanbase.Queries.Query
  alias Sanbase.Queries.QueryMetadata
  alias Sanbase.Queries.QueryExecution
  alias Sanbase.Dashboards.Dashboard
  alias Sanbase.Dashboards.DashboardQueryMapping
  alias Sanbase.Accounts.User
  alias Sanbase.Clickhouse.Query.Environment
  alias SanbaseWeb.Graphql.CachexProvider

  import Sanbase.Utils.ErrorHandling, only: [changeset_errors_string: 1]

  @type user_id :: non_neg_integer()
  @type query_id :: Query.query_id()
  @type dashboard_id :: Dashboard.dashboard_id()
  @type dashboard_query_mapping_id :: DashboardQueryMapping.dashboard_query_mapping_id()

  @type create_query_args :: %{
          optional(:name) => String.t(),
          optional(:description) => String.t(),
          optional(:is_public) => boolean(),
          optional(:settings) => map(),
          optional(:sql_query_text) => String.t(),
          optional(:sql_query_parameters) => Map.t(),
          optional(:origin_id) => non_neg_integer()
        }

  @type update_query_args :: %{
          optional(:name) => String.t(),
          optional(:description) => String.t(),
          optional(:is_public) => boolean(),
          optional(:settings) => map(),
          optional(:sql_query_text) => String.t(),
          optional(:sql_query_parameters) => Map.t(),
          optional(:origin_id) => non_neg_integer(),
          # updatable by moderators only
          optional(:is_deleted) => boolean(),
          optional(:is_hidden) => boolean()
        }

  @typedoc ~s"""
  Preload options
  """
  @type preload_option :: {:preload?, boolean()} | {:preload, [atom()]}
  @type preload_opts :: [preload_option]

  @typedoc ~s"""
  Pagination options
  """
  @type pagination_option ::
          {:page, non_neg_integer()} | {:page_size, non_neg_integer()}
  @type pagination_opts :: [pagination_option]

  @typedoc ~s"""
  Union of both the pagination and preload opttions
  """
  @type pagination_and_preload_option :: pagination_option | preload_option
  @type pagination_and_preload_opts :: [pagination_and_preload_option]

  @typedoc ~s"""
  Control the storing of the query execution details.
  After a query is executed, an additional query is made in order
  to fetch the execution details (they are not part of the query result).
  """
  @type run_query_option ::
          {:clickhouse_settings, Keyword.t()}
          | {:store_execution_details, boolean()}
          | {:wait_fetching_details_ms, non_neg_integer()}

  @type run_query_opts :: [run_query_option]

  @doc ~s"""
  Execute the query and return the result.

  The query is executed synchronously. This means that the function will block
  until the query is executed and the result is returned. The query execution stats
  are computed asynchronously due to the way Clickhouse works -- it buffers in memory
  the execution stats for 7500ms before flushing them to the disk.

  The function accepts 3 arguments:
    - The query that is being executed
    - Query metadata - additional information about the execution - is it executed via the
    web app or via the API, is it coming from production or dev/test environment.
    - user_id is the id of the user that is executing the query.
  """
  @spec run_query(Query.t(), User.t(), QueryMetadata.t(), Keyword.t()) ::
          {:ok, Executor.Result.t()} | {:error, String.t()}
  def run_query(%Query{} = query, user, query_metadata, opts \\ []) do
    query_metadata = Map.put_new(query_metadata, :sanbase_user_id, user.id)

    executor_opts = [settings: Keyword.get(opts, :clickhouse_settings, [])]

    with {:ok, environment} <- Environment.new(query, user),
         {:ok, result} <- Queries.Executor.run(query, query_metadata, environment, executor_opts) do
      maybe_store_execution_data_async(result, user.id, opts)

      {:ok, result}
    end
  end

  # The query results cache, a Cachex cache (see SanbaseWeb.Graphql.CachexProvider)
  # that holds at most @max_cache_entries entries: when it is full the oldest ones
  # are evicted. Results whose rows are over @max_cached_rows_bytes are not cached.
  # Entries are stored compressed; the provider's own size limit is set above any
  # result this module caches, so it never drops one silently.
  @result_cache :queries_result_cache
  @max_cache_entries 200
  @max_cached_rows_bytes 1024 * 1024
  @max_compressed_entry_bytes 2 * @max_cached_rows_bytes
  # Upper bounds for the client-provided caching params.
  @max_cache_base_ttl 900
  @max_cache_ttl_offset 300
  @default_cache_base_ttl 60
  @default_cache_ttl_offset 30
  # How long a failed run is shared with identical requests.
  @failed_run_ttl 5

  @doc "The name of the cache that holds the results of run_query_maybe_cached/5."
  def result_cache_name(), do: @result_cache

  @doc "The child spec of the cache that holds the results of run_query_maybe_cached/5."
  def result_cache_child_spec() do
    CachexProvider.child_spec(
      id: @result_cache,
      name: @result_cache,
      max_entries: @max_cache_entries,
      max_compressed_bytes: @max_compressed_entry_bytes,
      default_ttl_seconds: @max_cache_base_ttl + @max_cache_ttl_offset
    )
  end

  @doc ~s"""
  Run the query like run_query/4, serving the result from an in-memory cache
  when `caching_params` (`%{base_ttl: seconds, max_ttl_offset: seconds}`) are given.
  With `nil` caching params the query is always executed.

  The cache is shared between users. The key is built from the Clickhouse repo
  (which is chosen by the user's plan), the SQL text, the parameters and the
  caching params, so users whose plans give the same database access share entries.
  Identical requests that arrive together wait for one run.

  Queries with `{% ... %}` code templates are never cached: they can read per-user
  environment bindings like `@me`, `@owner` and `@executor`, so the same SQL text
  can return different data for different users.

  The cache holds at most #{@max_cache_entries} entries and evicts the oldest ones
  when it is full. Results whose rows are over #{@max_cached_rows_bytes} bytes are
  returned but not cached. A failed run is returned to the identical requests made
  in the next #{@failed_run_ttl} seconds.

  A cache hit does not execute the query, so it stores no execution data and costs
  no credits. The returned `clickhouse_query_id` is the one of the run that filled
  the cache, which may belong to another user.
  """
  @spec run_query_maybe_cached(Query.t(), User.t(), QueryMetadata.t(), map() | nil, Keyword.t()) ::
          {:ok, Queries.Executor.Result.t()} | {:error, String.t()}
  def run_query_maybe_cached(query, user, query_metadata, caching_params, opts \\ [])

  def run_query_maybe_cached(%Query{} = query, user, query_metadata, nil, opts) do
    run_query(query, user, query_metadata, opts)
  end

  def run_query_maybe_cached(%Query{} = query, user, query_metadata, %{} = caching_params, opts) do
    if cacheable_query?(query) do
      {key, ttl} = cache_key = run_query_cache_key(query, caching_params, opts)
      # A run whose result is not cached (failed or too large) leaves a small marker
      # under this key. Without it the requests waiting on the key's lock would each
      # run the query in turn while holding the lock.
      marker_key = {:run_query_marker, key}
      run = fn -> run_query(query, user, query_metadata, opts) end

      result =
        case CachexProvider.get(@result_cache, marker_key) do
          nil ->
            CachexProvider.get_or_store(
              @result_cache,
              cache_key,
              fn ->
                case CachexProvider.get(@result_cache, marker_key) do
                  nil -> run.() |> mark_uncached_run(marker_key, ttl)
                  marker -> {:error, {:run_query_marker, marker}}
                end
              end,
              fn _cache, _key, _middleware -> raise "run_query does not return middleware" end
            )
            |> case do
              {:error, {:run_query_marker, marker}} -> run_for_marker(marker, run)
              {:error, {:run_query_uncached, result}} -> result
              result -> result
            end

          marker ->
            run_for_marker(marker, run)
        end

      # Another saved query with the same SQL and parameters may have filled the entry.
      put_requested_query_id(result, query)
    else
      run_query(query, user, query_metadata, opts)
    end
  end

  def user_executions_summary(user_id) do
    query = QueryExecution.executions_summary(user_id)

    {:ok, Sanbase.Repo.one(query)}
  end

  @doc ~s"""
  Check if the user has credits left to run a computation.

  Each query has a cost in credits. The cost is computed based on the query
  profiling details - how much RAM memory it used, how much data it read from
  the disk, how big is the result, etc.
  """
  @spec user_can_execute_query(%User{}, String.t(), String.t()) :: :ok | {:error, String.t()}
  def user_can_execute_query(user, product_code, plan_name) do
    Queries.Authorization.user_can_execute_query(user, product_code, plan_name)
  end

  def max_access_dynamic_repo() do
    Queries.Authorization.max_access_dynamic_repo()
  end

  def user_plan_to_dynamic_repo(product_code, plan_name) do
    Queries.Authorization.user_plan_to_dynamic_repo(product_code, plan_name)
  end

  def process_put_dynamic_repo(product_code, plan_name) do
    Process.put(:queries_dynamic_repo, user_plan_to_dynamic_repo(product_code, plan_name))

    :ok
  end

  def best_dynamic_repo_for_user(user_id) do
    Queries.Authorization.best_dynamic_repo_for_user(user_id)
  end

  def process_put_best_dynamic_repo(user_id) do
    Process.put(:queries_dynamic_repo, best_dynamic_repo_for_user(user_id))
    :ok
  end

  @doc ~s"""
  Get a query in order to read or run it.
  This can be done by owner or by anyone if the query is public.
  """
  @spec get_query(query_id, user_id, Keyword.t()) :: {:ok, Query.t()} | {:error, String.t()}
  def get_query(query_id, querying_user_id, opts \\ []) do
    query = Query.get_for_read(query_id, querying_user_id, opts)

    case Repo.one(query) do
      %Query{} = query -> {:ok, query}
      nil -> {:error, "Query does not exist or you don't have access to it."}
    end
  end

  @doc ~s"""
  Get a query in the context of a dashboard in order to read or run it.

  The query is identified by the dashboard_query_mapping_id. This can be
  done by owner or by anyone if the dashboard is public.

  The function also applies the global parameters to the query.
  The global parameters are the dashboard parameters that explicitly override the
  query parameters.
  The `parameters_override` argument is a map of parameters that will override the
  dashboard parameter values.
  If `force_parameters_override_to_query` is set to true, the parameters_override will be
  applied even to the query parameters that are not explicitly overriden by a dashboard
  global parameter.
  """
  @spec get_dashboard_query(
          dashboard_id,
          dashboard_query_mapping_id,
          user_id,
          parameters_override :: map(),
          force_parameters_override_to_query :: boolean()
        ) ::
          {:ok, Query.t()} | {:error, String.t()}
  def get_dashboard_query(
        dashboard_id,
        mapping_id,
        querying_user_id,
        parameters_override \\ %{},
        force_parameters_override_to_query \\ false
      ) do
    with {:ok, _} <- Ecto.UUID.cast(mapping_id),
         %DashboardQueryMapping{dashboard: dashboard, query: query} <-
           Repo.one(DashboardQueryMapping.by_id(mapping_id)),
         %Dashboard{id: ^dashboard_id} <- dashboard,
         true <- dashboard.is_public or dashboard.user_id == querying_user_id,
         {:ok, query} <-
           Sanbase.Dashboards.apply_global_parameters(
             query,
             dashboard,
             mapping_id,
             parameters_override,
             force_parameters_override_to_query
           ) do
      {:ok, query}
    else
      _ ->
        {:error,
         """
         Dashboard query mapping with id #{mapping_id} does not exist, \
         it is not part of dashboard #{dashboard_id}, or the dashboard is not public.
         """}
    end
  end

  @doc ~s"""
  Construct a in-memory query struct representing a query that is not persisted
  in the database. This is used for ephemeral queries that are provided directly
  to the API as a string and a map of parameters.
  """
  @spec get_ephemeral_query_struct(String.t(), Map.t(), User.t()) :: Query.t()
  def get_ephemeral_query_struct(sql_query_text, sql_query_parameters, user) do
    %Query{
      sql_query_text: sql_query_text,
      sql_query_parameters: sql_query_parameters,
      user_id: user.id,
      user: user
    }
  end

  @doc ~s"""
  Get a list of queries that belong to a user ordered by last updated.
  The owner of the queries can see all of them, but other users can only see
  public queries.

  `opts` can contain:
    - `:page` and `:page_size` keys to control the pagination;
    - `:preload?` and `:preload` keys to control the preloads.
  """
  @spec get_user_queries(query_id, user_id, pagination_and_preload_opts) :: {:ok, [Query.t()]}
  def get_user_queries(user_id, querying_user_id, opts) do
    query = Query.get_user_queries(user_id, querying_user_id, opts)

    {:ok, Repo.all(query)}
  end

  @doc ~s"""
  Get a list of public queries.

  `opts` can contain:
    - `:page` and `:page_size` keys to control the pagination;
    - `:preload?` and `:preload` keys to control the preloads.
  """
  @spec get_public_queries(pagination_and_preload_opts()) :: {:ok, [Query.t()]}
  def get_public_queries(opts) do
    query = Query.get_public_queries(opts)

    {:ok, Repo.all(query)}
  end

  @doc ~s"""
  Return a list of the executed queries for a user.
  The options' list can contain `:page` and `:page_size` keys
  to control the pagination.

  This function presumes that the user themself are fetching the list
  of query executions.

  `opts` can contain:
    - `:page` and `:page_size` keys to control the pagination;
    - `:preload?` and `:preload` keys to control the preloads.
  """
  @spec get_query(user_id, pagination_and_preload_opts()) :: {:ok, [QueryExecution.t()]}
  def get_user_query_executions(user_id, opts) do
    query = QueryExecution.get_user_query_executions(user_id, opts)

    {:ok, Repo.all(query)}
  end

  def get_query_execution(clickhouse_query_id, querying_user_id) do
    query =
      QueryExecution.get_query_execution_by_clickhouse_query_id(
        clickhouse_query_id,
        querying_user_id
      )

    case Repo.one(query) do
      %QueryExecution{} = execution -> {:ok, execution}
      nil -> {:error, "Query execution does not exist, or it is owned by another user"}
    end
  end

  @doc ~s"""
  Create a new query.

  When creating a query, the following parameters can be provided:
  - name: The name of the query
  - description: The description of the query
  - is_public: Whether the query is public or not
  - settings: The settings of the query. This is an arbitrary map (JSON object)
  - sql_query_text: The SQL query itself
  - sql_query_parameters: The parameters of the SQL query.
  - origin_id: The id of the original query if this query is a duplicate of another query.
    This is used to track changes.
  - user_id: The id of the user that created the query.

  The SQL query must be valid Clickhouse SQL. It can access only some of the tables in the database.
  The system tables are not accessible.

  Parametrization of the query is done via templating - the places that need to be filled
  are indicated by the syntax {{<key>}}. Example: WHERE address = {{address}}
  The parameters are provided as a map in the `sql_query_parameters` parameter.
  """
  @spec create_query(create_query_args(), user_id) ::
          {:ok, Query.t()} | {:error, String.t()} | {:error, Ecto.Changeset.t()}
  def create_query(args, user_id) do
    args = args |> Map.merge(%{user_id: user_id, uuid: generate_uuid()})

    changeset = Query.create_changeset(%Query{}, args)

    case Repo.insert(changeset) do
      {:ok, %Query{} = query} ->
        query = query |> Repo.preload([:user])
        {:ok, query}

      {:error, changeset} ->
        {:error, changeset_errors_string(changeset)}
    end
  end

  def generate_uuid(), do: "query_" <> UUID.uuid4()

  @doc ~s"""
  Update a query.
  Updating can be done only by the owner of the query.

  Check the create_query/2 documentation for description of the parameters.
  By updating the query **cannot** change:
  - user_id - The query ownership cannot be changed/
  In addition, updating the query can change:
  - is_hidden - Hide the query from the getMost* APIs (getMostRecent, getMostUsed, getMostRecent)
  - is_deleted - Soft-delete the query by setting a flag in the table. The actual record
    is not deleted. This is done by moderators when some inappropriate content is shown on
    a public page.
  """
  @spec update_query(query_id, update_query_args(), user_id) ::
          {:ok, Query.t()} | {:error, String.t()} | {:error, Ecto.Changeset.t()}
  def update_query(query_id, attrs, querying_user_id) do
    Ecto.Multi.new()
    |> Ecto.Multi.run(:get_for_mutation, fn _repo, _changes ->
      get_for_mutation(query_id, querying_user_id)
    end)
    |> Ecto.Multi.run(:update, fn _repo, %{get_for_mutation: struct} ->
      Query.update_changeset(struct, attrs) |> Repo.update()
    end)
    |> Repo.transaction()
    |> process_transaction_result(:update)
  end

  @doc ~s"""
  Delete a query.
  Deleting can be done only by the owner of the query.
  """
  @spec delete_query(query_id, user_id) ::
          {:ok, Query.t()} | {:error, String.t()}
  def delete_query(query_id, querying_user_id) do
    Ecto.Multi.new()
    |> Ecto.Multi.run(:get_for_mutation, fn _repo, _changes ->
      get_for_mutation(query_id, querying_user_id)
    end)
    |> Ecto.Multi.run(:delete, fn _repo, %{get_for_mutation: struct} ->
      Repo.delete(struct)
    end)
    |> Repo.transaction()
    |> process_transaction_result(:delete)
  end

  # Private functions

  defp cacheable_query?(%Query{sql_query_text: sql}), do: not String.contains?(sql, "{%")

  defp run_query_cache_key(%Query{} = query, caching_params, opts) do
    base_ttl =
      clamp(caching_params[:base_ttl], @default_cache_base_ttl, @max_cache_base_ttl)

    ttl_offset =
      clamp(caching_params[:max_ttl_offset], @default_cache_ttl_offset, @max_cache_ttl_offset)

    # The same default as Sanbase.Queries.Executor uses when no repo is put.
    dynamic_repo = Process.get(:queries_dynamic_repo, Sanbase.ClickhouseRepo.ReadOnly)

    key =
      {__MODULE__, :run_query, dynamic_repo, query.sql_query_text, query.sql_query_parameters,
       Keyword.get(opts, :clickhouse_settings, []), base_ttl, ttl_offset}
      |> Sanbase.Cache.hash()

    # Spread the expiry of entries with the same caching params.
    {key, base_ttl + :erlang.phash2(key, ttl_offset)}
  end

  defp clamp(value, _default, max) when is_integer(value), do: value |> max(1) |> min(max)
  defp clamp(_value, default, _max), do: default

  # Decide if the result of a run is cached. When it is not, leave a marker that
  # tells the waiting and the next identical requests what to do instead.
  # CachexProvider caches only `{:ok, _}` values, so a result that must not be
  # cached is returned wrapped in an error tuple and unwrapped by the caller.
  # (`{:nocache, _}` would also set the :do_not_cache_query process flag.)
  defp mark_uncached_run({:error, error} = result, marker_key, _ttl) do
    CachexProvider.store(@result_cache, {marker_key, @failed_run_ttl}, {:failed, error})
    result
  end

  defp mark_uncached_run({:ok, %Queries.Executor.Result{rows: rows}} = result, marker_key, ttl) do
    if :erlang.external_size(rows) > @max_cached_rows_bytes do
      CachexProvider.store(@result_cache, {marker_key, ttl}, :run_without_lock)
      {:error, {:run_query_uncached, result}}
    else
      result
    end
  end

  defp run_for_marker({:failed, error}, _run), do: {:error, error}
  defp run_for_marker(:run_without_lock, run), do: run.()

  defp put_requested_query_id({:ok, %Queries.Executor.Result{} = result}, %Query{id: id}),
    do: {:ok, %{result | query_id: id}}

  defp put_requested_query_id(result, _query), do: result

  defp get_store_execution_opts(opts) do
    # In test env allow the configuration to be provided as application env
    # so that we can disable the storing of details even when the function is called through
    # the API where  we cannot provide the opts arg.
    case Application.get_env(:sanbase, :env) do
      :test ->
        [
          store_execution_details:
            Application.get_env(
              :__sanbase_queries__,
              :__store_execution_details__,
              Keyword.get(opts, :store_execution_details, true)
            ),
          wait_fetching_details_ms:
            Application.get_env(
              :__sanbase_queries__,
              :__wait_fetching_details_ms_,
              Keyword.get(opts, :wait_fetching_details_ms, 7500)
            )
        ]

      _ ->
        [
          store_execution_details: Keyword.get(opts, :store_execution_details, true),
          wait_fetching_details_ms: Keyword.get(opts, :wait_fetching_details_ms, 7500)
        ]
    end
  end

  defp maybe_store_execution_data_async(result, user_id, opts) do
    # When a Clickhouse query is executed, the query details are buffered in
    # memory for up to 7500ms before they flush to the database table.
    # Because of this, storing the execution data is done in a separate process
    # to avoid blocking the main process and to return the result to the user
    # faster.
    opts = get_store_execution_opts(opts)

    if opts[:store_execution_details] do
      # Storing does not need the rows; don't copy them into the spawned process.
      result = %{result | rows: [], compressed_rows: nil}

      store = fn ->
        QueryExecution.store_execution(result, user_id, opts[:wait_fetching_details_ms])
      end

      # In test do not do it in an async way as this can lead to mocking issues.
      # It also helps find issues where neither store_execution_details is set to false
      # nor wait_fetching_details_ms is set to 0.
      case Application.get_env(:sanbase, :env) do
        :test ->
          store.()

        _ ->
          spawn(fn -> store.() end)
          # _ -> Task.Supervisor.async_nolink(Sanbase.TaskSupervisor, fn -> store.() end)
      end
    end
  end

  @doc ~s"""
  Cache a query execution.
  A query can be cached by its owner, as well as any other user who sees the query.
  The query cache is stored under the (query_id, user_id) complex key, so the check is
  only if the user can *read* the query, not mutate it.
  """
  @spec cache_query_execution(query_id, any(), user_id, Keyword.t()) :: any()
  def cache_query_execution(query_id, query_result, user_id, opts \\ []) do
    Ecto.Multi.new()
    |> Ecto.Multi.run(:get_for_read, fn _, _ ->
      # This serves the purpose of checking if the querying user has
      # read access to the query. Only read access is needed to create
      # a cache, as the cache is not a part of the query itself and is
      # stored under the (query_id, user_id) complex key.
      get_query(query_id, user_id, preload?: false)
    end)
    |> Ecto.Multi.run(:create_or_update_cache, fn _, %{get_for_read: query} ->
      # This also executes a transaction inside it and it is ok as
      # ecto transactions can be nested
      Queries.Cache.create_or_update_cache(query, query_result, user_id, opts)
    end)
    |> Sanbase.Repo.transaction()
    |> process_transaction_result(:create_or_update_cache)
  end

  def get_cached_query_executions(query_id, user_id) do
    Ecto.Multi.new()
    |> Ecto.Multi.run(:get_for_read, fn _, _ ->
      get_query(query_id, user_id, preload?: false)
    end)
    |> Ecto.Multi.run(:get_cached_executions, fn _, %{get_for_read: query} ->
      Queries.Cache.get_cached_executions(query, user_id)
    end)
    |> Ecto.Multi.run(:add_hash_match_field, fn _, changes ->
      %{get_for_read: query, get_cached_executions: cached_executions} = changes
      current_query_hash = Query.hash(query)

      result =
        Enum.map(cached_executions, fn execution ->
          Map.put(execution, :is_query_hash_matching, execution.query_hash == current_query_hash)
        end)

      {:ok, result}
    end)
    |> Sanbase.Repo.transaction()
    |> process_transaction_result(:add_hash_match_field)
  end

  # Private functions

  defp get_for_mutation(query_id, querying_user_id) do
    query = Query.get_for_mutation(query_id, querying_user_id)

    case Repo.one(query) do
      %Query{} = struct -> {:ok, struct}
      nil -> {:error, "Query does not exist or it belongs to another user."}
    end
  end

  defp process_transaction_result({:ok, map}, ok_field),
    do: {:ok, map[ok_field]}

  defp process_transaction_result({:error, _, %Ecto.Changeset{} = changeset, _}, _ok_field),
    do: {:error, changeset_errors_string(changeset)}

  defp process_transaction_result({:error, _, error, _}, _ok_field),
    do: {:error, error}
end

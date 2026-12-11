defmodule SanbaseWeb.Graphql.RunQueryCachingApiTest do
  use SanbaseWeb.ConnCase, async: false

  import Sanbase.Factory
  import Sanbase.QueriesMocks
  import SanbaseWeb.Graphql.TestHelpers
  import SanbaseWeb.QueriesApiHelpers
  import SanbaseWeb.DashboardsApiHelpers

  @sql "SELECT * FROM intraday_metrics WHERE asset_id = get_asset_id({{slug}}) LIMIT {{limit}}"
  @caching_params %{base_ttl: 60, max_ttl_offset: 10, map_as_input_object: true}

  setup do
    # In test env the storing runs synchronously with a 7500ms sleep
    Application.put_env(:__sanbase_queries__, :__store_execution_details__, false)

    on_exit(fn ->
      Application.delete_env(:__sanbase_queries__, :__store_execution_details__)
    end)

    Sanbase.Cache.clear_all()

    # Both users have no subscription, so they run on the same Clickhouse repo.
    user = insert(:user)
    user2 = insert(:user)

    %{
      user: user,
      conn: setup_jwt_auth(build_conn(), user),
      conn2: setup_jwt_auth(build_conn(), user2)
    }
  end

  test "identical queries with caching params run once and are shared between users", context do
    with_counted_clickhouse(fn calls ->
      args = raw_args(%{slug: "bitcoin", limit: 2}, @caching_params)

      first = run_raw(context.conn, args)
      second = run_raw(context.conn, args)
      other_user = run_raw(context.conn2, args)

      assert first == second
      assert first == other_user
      assert first["rows"] != nil
      assert calls.() == 1
    end)
  end

  test "without caching params every query runs", context do
    with_counted_clickhouse(fn calls ->
      args = raw_args(%{slug: "bitcoin", limit: 2}, nil)

      run_raw(context.conn, args)
      run_raw(context.conn, args)

      assert calls.() == 2
    end)
  end

  test "different parameters, SQL or caching params do not share an entry", context do
    with_counted_clickhouse(fn calls ->
      run_raw(context.conn, raw_args(%{slug: "bitcoin", limit: 2}, @caching_params))
      run_raw(context.conn, raw_args(%{slug: "ethereum", limit: 2}, @caching_params))

      run_raw(context.conn, %{
        sql_query_text: @sql <> " ",
        sql_query_parameters: %{slug: "bitcoin", limit: 2},
        caching_params: @caching_params
      })

      run_raw(
        context.conn,
        raw_args(%{slug: "bitcoin", limit: 2}, %{@caching_params | base_ttl: 120})
      )

      assert calls.() == 4
    end)
  end

  test "users on a different Clickhouse repo do not share an entry", context do
    pro_user = insert(:user)
    insert(:subscription_pro_sanbase, user: pro_user)
    pro_conn = setup_jwt_auth(build_conn(), pro_user)

    assert Sanbase.Queries.best_dynamic_repo_for_user(pro_user.id) !=
             Sanbase.Queries.best_dynamic_repo_for_user(context.user.id)

    with_counted_clickhouse(fn calls ->
      args = raw_args(%{slug: "bitcoin", limit: 2}, @caching_params)

      run_raw(context.conn, args)
      run_raw(pro_conn, args)

      assert calls.() == 2
    end)
  end

  test "queries with code templates are never cached", context do
    with_counted_clickhouse(fn calls ->
      args = %{
        sql_query_text: "SELECT {% 1 + 2 %} AS x",
        sql_query_parameters: %{},
        caching_params: @caching_params
      }

      run_raw(context.conn, args)
      run_raw(context.conn, args)

      assert calls.() == 2
    end)
  end

  test "errors are not cached", context do
    counter = :counters.new(1, [])

    mock_fun = fn _query, _args, _opts ->
      :counters.add(counter, 1, 1)
      {:error, "Clickhouse is down"}
    end

    Sanbase.Mock.prepare_mock(Sanbase.ClickhouseRepo, :query, mock_fun)
    |> Sanbase.Mock.run_with_mocks(fn ->
      args = raw_args(%{slug: "bitcoin", limit: 2}, @caching_params)

      response = run_sql_query(context.conn, :run_raw_sql_query, args)
      assert response["errors"] != nil

      run_sql_query(context.conn, :run_raw_sql_query, args)

      assert :counters.get(counter, 1) == 2
    end)
  end

  test "dashboard queries with caching params run once", context do
    {:ok, query} =
      Sanbase.Queries.create_query(
        %{sql_query_text: @sql, sql_query_parameters: %{slug: "bitcoin", limit: 10}},
        context.user.id
      )

    {:ok, dashboard} =
      Sanbase.Dashboards.create_dashboard(%{name: "My Dashboard"}, context.user.id)

    mapping =
      execute_dashboard_query_mutation(context.conn, :create_dashboard_query, %{
        dashboard_id: dashboard.id,
        query_id: query.id,
        settings: %{layout: [0, 1, 2, 3, 4]}
      })
      |> get_in(["data", "createDashboardQuery"])

    with_counted_clickhouse(fn calls ->
      args = %{
        dashboard_id: dashboard.id,
        dashboard_query_mapping_id: mapping["id"],
        caching_params: @caching_params
      }

      for _ <- 1..2 do
        response = run_sql_query(context.conn, :run_dashboard_sql_query, args)
        assert is_map(get_in(response, ["data", "runDashboardSqlQuery"]))
      end

      assert calls.() == 1
    end)
  end

  test "saved queries sharing an entry get their own query id", context do
    query_args = %{sql_query_text: @sql, sql_query_parameters: %{slug: "bitcoin", limit: 10}}
    {:ok, query} = Sanbase.Queries.create_query(query_args, context.user.id)
    {:ok, query2} = Sanbase.Queries.create_query(query_args, context.user.id)

    with_counted_clickhouse(fn calls ->
      ids =
        for q <- [query, query2] do
          args = %{id: q.id, caching_params: @caching_params}
          response = run_sql_query(context.conn, :run_sql_query, args)
          get_in(response, ["data", "runSqlQuery", "queryId"])
        end

      assert ids == [query.id, query2.id]
      assert calls.() == 1
    end)
  end

  test "results too large to cache are not cached and do not serialize requests", context do
    # One row bigger than the 10 MB cache limit.
    big_row = ["bitcoin", 250, ~N[2008-12-10 00:00:00], String.duplicate("a", 11_000_000), 1]

    big_result =
      mocked_clickhouse_result() |> Map.merge(%{rows: [big_row], num_rows: 1})

    # Slots: 1 - total calls, 2 - calls in flight, 3 - most calls in flight at once.
    counter = :counters.new(3, [])

    mock_fun = fn _query, _args, _opts ->
      :counters.add(counter, 1, 1)
      :counters.add(counter, 2, 1)
      in_flight = :counters.get(counter, 2)
      if in_flight > :counters.get(counter, 3), do: :counters.put(counter, 3, in_flight)
      # Long enough for the concurrent requests to overlap unless they are serialized.
      Process.sleep(200)
      :counters.sub(counter, 2, 1)
      {:ok, big_result}
    end

    query =
      Sanbase.Queries.get_ephemeral_query_struct(@sql, %{slug: "bitcoin", limit: 1}, context.user)

    caching_params = Map.delete(@caching_params, :map_as_input_object)

    Sanbase.Mock.prepare_mock(Sanbase.ClickhouseRepo, :query, mock_fun)
    |> Sanbase.Mock.run_with_mocks(fn ->
      run = fn ->
        Sanbase.Queries.run_query_maybe_cached(query, context.user, %{}, caching_params)
      end

      assert {:ok, %{rows: [_]}} = run.()

      results =
        1..3
        |> Task.async_stream(fn _ -> run.() end, timeout: 10_000)
        |> Enum.map(fn {:ok, result} -> result end)

      assert Enum.all?(results, &match?({:ok, %{rows: [_]}}, &1))
      assert :counters.get(counter, 1) == 4
      assert :counters.get(counter, 3) > 1
    end)
  end

  defp raw_args(params, nil), do: %{sql_query_text: @sql, sql_query_parameters: params}

  defp raw_args(params, caching_params),
    do: %{sql_query_text: @sql, sql_query_parameters: params, caching_params: caching_params}

  defp run_raw(conn, args) do
    response = run_sql_query(conn, :run_raw_sql_query, args)
    assert response["errors"] in [nil, []], inspect(response["errors"])
    get_in(response, ["data", "runRawSqlQuery"])
  end

  # Mock Clickhouse to answer every query and pass a function returning how many
  # times it was called.
  defp with_counted_clickhouse(fun) do
    counter = :counters.new(1, [])

    mock_fun = fn _query, _args, _opts ->
      :counters.add(counter, 1, 1)
      {:ok, mocked_clickhouse_result()}
    end

    Sanbase.Mock.prepare_mock(Sanbase.ClickhouseRepo, :query, mock_fun)
    |> Sanbase.Mock.run_with_mocks(fn -> fun.(fn -> :counters.get(counter, 1) end) end)
  end
end

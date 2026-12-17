defmodule SanbaseWeb.Graphql.ApiCallDataApiTest do
  use SanbaseWeb.ConnCase, async: false

  import SanbaseWeb.Graphql.TestHelpers
  import Sanbase.Factory

  # @moduletag skip: true
  @moduletag capture_log: true

  setup_all do
    Application.put_env(SanbaseWeb.Graphql.AbsintheBeforeSend, :api_call_exporting_enabled, true)

    on_exit(fn ->
      Application.delete_env(SanbaseWeb.Graphql.AbsintheBeforeSend, :api_call_exporting_enabled)
    end)
  end

  setup do
    Sanbase.InMemoryKafka.Producer.clear_state()

    user = insert(:user)
    project = insert(:random_project)
    project2 = insert(:random_project)
    insert(:subscription_business_max_monthly, user: user)

    {:ok, apikey} = Sanbase.Accounts.Apikey.generate_apikey(user)
    conn = setup_apikey_auth(build_conn(), apikey)

    %{
      conn: conn,
      apikey: apikey,
      project: project,
      project2: project2,
      from: ~U[2019-01-05 00:00:00Z],
      to: ~U[2019-01-06 00:00:00Z]
    }
  end

  test "export get_metric api calls with the metric and slug as arguments", context do
    %{conn: conn, apikey: apikey, project: %{slug: slug}, project2: %{slug: slug2}} = context
    %{from: from, to: to} = context

    Mimic.stub(Sanbase.Clickhouse.MetricAdapter, :timeseries_data, fn _, _, _, _, _, _ ->
      {:ok, []}
    end)

    Mimic.stub(Sanbase.Clickhouse.MetricAdapter, :timeseries_data_per_slug, fn _, _, _, _, _, _ ->
      {:ok, []}
    end)

    get_metric(conn, "mvrv_usd", slug, from, to, "1d")
    get_metric(conn, "nvt", slug, from, to, "1d")
    get_metric(conn, "daily_active_addresses", slug, from, to, "1d")

    get_metric_timeseries_data_per_slug(conn, "nvt", [slug, slug2], from, to, "1d")
    get_metric_timeseries_data_per_slug(conn, "mvrv_usd", [slug, slug2], from, to, "1d")

    # force the sending
    Sanbase.KafkaExporter.flush(:api_call_exporter)

    api_calls =
      get_exported_api_calls(apikey)
      |> Enum.map(fn data ->
        %{
          query: data["query"],
          selector: data["selector"],
          api_token: data["api_token"],
          auth_method: data["auth_method"]
        }
      end)

    assert length(api_calls) == 5
    slug_selector = [%{slug: slug}] |> Jason.encode!()
    slugs_selector = [%{slugs: [slug, slug2]}] |> Jason.encode!()

    api_token = String.split(apikey, "_") |> hd()

    assert %{
             query: "getMetric|daily_active_addresses",
             selector: slug_selector,
             auth_method: "apikey",
             api_token: api_token
           } in api_calls

    assert %{
             query: "getMetric|nvt",
             selector: slug_selector,
             auth_method: "apikey",
             api_token: api_token
           } in api_calls

    assert %{
             query: "getMetric|mvrv_usd",
             selector: slug_selector,
             auth_method: "apikey",
             api_token: api_token
           } in api_calls

    assert %{
             query: "getMetric|nvt",
             selector: slugs_selector,
             auth_method: "apikey",
             api_token: api_token
           } in api_calls

    assert %{
             query: "getMetric|mvrv_usd",
             selector: slugs_selector,
             auth_method: "apikey",
             api_token: api_token
           } in api_calls
  end

  test "nothing is exported when query returns error due to argument error", context do
    %{conn: conn, apikey: apikey, project: %{slug: slug}} = context
    %{from: from, to: to} = context

    Mimic.stub(Sanbase.Clickhouse.MetricAdapter, :timeseries_data, fn _, _, _, _, _, _ ->
      {:ok, []}
    end)

    Mimic.stub(Sanbase.Clickhouse.MetricAdapter, :timeseries_data_per_slug, fn _, _, _, _, _, _ ->
      {:ok, []}
    end)

    # One successful
    get_metric(conn, "mvrv_usd", slug, from, to, "1d")

    # And a few failed
    get_metric(conn, "mvrv_usds", slug, from, to, "1d")
    get_metric(conn, "nvts", slug, from, to, "1d")

    # force the sending
    Sanbase.KafkaExporter.flush(:api_call_exporter)

    api_calls =
      get_exported_api_calls(apikey)
      |> Enum.map(fn data -> %{query: data["query"]} end)

    # Only the successful one is exported and counted
    assert %{query: "getMetric|mvrv_usd"} in api_calls
    refute %{query: "getMetric|mvrv_usds"} in api_calls
    refute %{query: "getMetric|nvts"} in api_calls
  end

  test "nothing is exported when query returns error due to graphql error", context do
    %{conn: conn, apikey: apikey, project: %{slug: slug}} = context
    %{from: from, to: to} = context

    Mimic.stub(Sanbase.Clickhouse.MetricAdapter, :timeseries_data, fn _, _, _, _, _, _ ->
      {:ok, []}
    end)

    Mimic.stub(Sanbase.Clickhouse.MetricAdapter, :timeseries_data_per_slug, fn _, _, _, _, _, _ ->
      {:ok, []}
    end)

    # One successful
    get_metric(conn, "mvrv_usd", slug, from, to, "1d")

    # And a failed due to typo in query name
    query = """
    {
      getMMMMMetric(metric: "nvt") {
        timeseriesData(slug: "#{slug}", from: "#{from}", to: "#{to}", interval: "1d"){
          datetime
          value
        }
      }
    }
    """

    conn
    |> post("/graphql", query_skeleton(query))
    |> json_response(200)

    # force the sending
    Sanbase.KafkaExporter.flush(:api_call_exporter)

    api_calls =
      get_exported_api_calls(apikey)
      |> Enum.map(fn data -> %{query: data["query"]} end)

    # Only the successful one is exported and counted
    assert api_calls == [%{query: "getMetric|mvrv_usd"}]
  end

  test "only some queries return data - export only successful api calls", context do
    %{conn: conn, apikey: apikey, project: %{slug: slug}} = context
    %{from: from, to: to} = context

    Mimic.stub(Sanbase.Clickhouse.MetricAdapter, :timeseries_data, fn _, _, _, _, _, _ ->
      {:ok, []}
    end)

    query = """
    {

      willSucceed: getMetric(metric: "mvrv_usd") {
        timeseriesDataJson(slug: "#{slug}", from: "#{from}", to: "#{to}", interval: "1d")
      }

      willFailUnsupprotedSlug: getMetric(metric: "nvt") {
        timeseriesDataJson(slug: "some_unsupported_slug", from: "#{from}", to: "#{to}", interval: "1d")
      }

      query_0: getMetric(metric: "transaction_volume") {
        timeseriesDataJson(slug: "#{slug}", from: "#{from}", to: "#{to}", interval: "1d")
      }
    }
    """

    conn
    |> post("/graphql", query_skeleton(query))
    |> json_response(200)

    # force the sending
    Sanbase.KafkaExporter.flush(:api_call_exporter)

    api_calls =
      get_exported_api_calls(apikey)
      |> Enum.map(fn data -> %{query: data["query"]} end)

    # Only the successful ones are exported and counted
    assert length(api_calls) == 2
    assert %{query: "getMetric|mvrv_usd"} in api_calls
    assert %{query: "getMetric|transaction_volume"} in api_calls
  end

  test "no queries return due to critical error in one of them -- nothing is exported", context do
    %{conn: conn, apikey: apikey, project: %{slug: slug}} = context
    %{from: from, to: to} = context

    Mimic.stub(Sanbase.Clickhouse.MetricAdapter, :timeseries_data, fn _, _, _, _, _, _ ->
      {:ok, []}
    end)

    query = """
    {

      willSucceedIfAlone: getMetric(metric: "mvrv_usd") {
        timeseriesDataJson(slug: "#{slug}", from: "#{from}", to: "#{to}", interval: "1d")
      }

      willCrashTheWholeDocumentDueToAggregation: getMetric(metric: "nvt") {
        timeseriesDataJson(slug: "some_unsupported_slug", from: "#{from}", to: "#{to}", interval: "1d", aggregation: INVALID_AGGR)
      }
    }
    """

    conn
    |> post("/graphql", query_skeleton(query))
    |> json_response(200)

    # force the sending
    Sanbase.KafkaExporter.flush(:api_call_exporter)

    api_calls = get_exported_api_calls(apikey)
    assert Enum.empty?(api_calls)
  end

  test "export version defaults to 1.0 when version is not provided", context do
    %{conn: conn, apikey: apikey, project: %{slug: slug}} = context
    %{from: from, to: to} = context

    Mimic.stub(Sanbase.Clickhouse.MetricAdapter, :timeseries_data, fn _, _, _, _, _, _ ->
      {:ok, []}
    end)

    get_metric(conn, "mvrv_usd", slug, from, to, "1d")

    Sanbase.KafkaExporter.flush(:api_call_exporter)

    api_calls =
      get_exported_api_calls(apikey)
      |> Enum.map(fn data ->
        %{query: data["query"], version: data["version"]}
      end)

    assert %{query: "getMetric|mvrv_usd", version: "1.0"} in api_calls
  end

  test "export version when version is explicitly set to 1.0", context do
    %{conn: conn, apikey: apikey, project: %{slug: slug}} = context
    %{from: from, to: to} = context

    Mimic.stub(Sanbase.Clickhouse.MetricAdapter, :timeseries_data, fn _, _, _, _, _, _ ->
      {:ok, []}
    end)

    get_metric_with_version(conn, "mvrv_usd", "1.0", slug, from, to, "1d")

    Sanbase.KafkaExporter.flush(:api_call_exporter)

    api_calls =
      get_exported_api_calls(apikey)
      |> Enum.map(fn data ->
        %{query: data["query"], version: data["version"]}
      end)

    assert %{query: "getMetric|mvrv_usd", version: "1.0"} in api_calls
  end

  test "export version when version is explicitly set to 2.0", context do
    %{conn: conn, apikey: apikey, project: %{slug: slug}} = context
    %{from: from, to: to} = context
    Sanbase.MetricVersionAliasHelpers.ensure_seeded_versions!()

    Mimic.stub(Sanbase.Clickhouse.MetricAdapter, :timeseries_data, fn _, _, _, _, _, _ ->
      {:ok, []}
    end)

    get_metric_with_version(conn, "mvrv_usd", "2.0", slug, from, to, "1d")

    Sanbase.KafkaExporter.flush(:api_call_exporter)

    api_calls =
      get_exported_api_calls(apikey)
      |> Enum.map(fn data ->
        %{query: data["query"], version: data["version"]}
      end)

    assert %{query: "getMetric|mvrv_usd", version: "2.0"} in api_calls
  end

  test "queries inside top-level fragments are exported", context do
    %{conn: conn, apikey: apikey} = context

    spread_query = """
    query { ...rootFields }

    fragment rootFields on RootQueryType {
      allProjects { slug }
      myProjects: allErc20Projects { slug }
      ...nestedFields
    }

    fragment nestedFields on RootQueryType {
      currentUser { id }
    }
    """

    result = conn |> post("/graphql", %{"query" => spread_query}) |> json_response(200)

    assert %{"allProjects" => _, "myProjects" => _, "currentUser" => _} = result["data"]

    inline_query = """
    {
      ... on RootQueryType {
        projectsCount { projectsCount }
      }
    }
    """

    result = conn |> post("/graphql", %{"query" => inline_query}) |> json_response(200)

    assert %{"projectsCount" => _} = result["data"]

    Sanbase.KafkaExporter.flush(:api_call_exporter)

    api_calls = get_exported_api_calls(apikey) |> Enum.map(& &1["query"]) |> Enum.sort()

    assert api_calls == ["allErc20Projects", "allProjects", "currentUser", "projectsCount"]
  end

  test "fragments that spread each other many times are expanded once" do
    # Expanding every spread separately doubles the work at each of the 60 levels
    fragments =
      for i <- 1..60 do
        %Absinthe.Blueprint.Document.Fragment.Named{
          name: "f#{i}",
          type_condition: nil,
          selections: [
            %Absinthe.Blueprint.Document.Fragment.Spread{name: "f#{i + 1}"},
            %Absinthe.Blueprint.Document.Fragment.Spread{name: "f#{i + 1}"}
          ]
        }
      end

    last_fragment = %Absinthe.Blueprint.Document.Fragment.Named{
      name: "f61",
      type_condition: nil,
      selections: [%Absinthe.Blueprint.Document.Field{name: "allProjects"}]
    }

    blueprint = %Absinthe.Blueprint{
      fragments: [last_fragment | fragments],
      operations: [
        %Absinthe.Blueprint.Document.Operation{
          name: nil,
          type: :query,
          current: true,
          selections: [%Absinthe.Blueprint.Document.Fragment.Spread{name: "f1"}]
        }
      ]
    }

    assert [%{name: "allProjects"}] =
             SanbaseWeb.Graphql.DocumentProvider.Utils.root_fields(blueprint)
  end

  test "invalid top-level fragments return a validation error", context do
    %{conn: conn, apikey: apikey} = context

    queries = [
      # The fragment is on a type that cannot be spread at the top level
      "query { ...f1 } fragment f1 on Project { slug }",
      # The fragment is not defined
      "query { ...f1 }",
      # The fragments form a cycle
      """
      query { ...f1 }
      fragment f1 on RootQueryType { ...f2 }
      fragment f2 on RootQueryType { ...f1 }
      """,
      # The fragment selects a field that does not exist
      "query { ...f1 } fragment f1 on RootQueryType { noSuchQuery }"
    ]

    for query <- queries do
      result = conn |> post("/graphql", %{"query" => query}) |> json_response(200)

      assert [%{"message" => message} | _] = result["errors"]
      assert is_binary(message)
      refute Map.has_key?(result, "data")
    end

    Sanbase.KafkaExporter.flush(:api_call_exporter)

    assert get_exported_api_calls(apikey) == []
  end

  describe "getMetric document with variables and many fragments" do
    # The variables of the document that the frontend sends. Only some of them are
    # provided by the tests.
    @get_metric_variables """
    $metric: String!
    $from: DateTime!
    $to: DateTime!
    $slug: String
    $watchlistSlug: String
    $text: String
    $slugs: [String]
    $interval: interval
    $transform: TimeseriesMetricTransformInputObject
    $holdersCount: Int
    $market_segments: [String]
    $ignored_slugs: [String]
    $source: String
    $owner: String
    $label: String
    $labels: [String]
    $aggregation: Aggregation
    $label_fqn: String
    $address: String
    $nftAddress: String
    $includeIncompleteData: Boolean = true
    $ecosystems: [String]
    """

    @timeseries_field """
    timeseriesData: timeseriesDataJson(
      selector: {
        slug: $slug
        address: $nftAddress
        contractAddress: $address
        watchlistSlug: $watchlistSlug
        text: $text
        slugs: $slugs
        labels: $labels
        holdersCount: $holdersCount
        market_segments: $market_segments
        ignored_slugs: $ignored_slugs
        source: $source
        owner: $owner
        label: $label
        labelFqn: $label_fqn
        ecosystems: $ecosystems
      }
      from: $from
      to: $to
      interval: $interval
      transform: $transform
      aggregation: $aggregation
      includeIncompleteData: $includeIncompleteData
      fields: {datetime: "d", value: "v"}
    )
    """

    # The queries are at the top level of the operation
    @plain_document """
    query getMetric(#{@get_metric_variables}) {
      getMetric(metric: $metric) {
        #{@timeseries_field}
        metadata { metric }
      }
      nvt: getMetric(metric: "nvt") {
        #{@timeseries_field}
      }
      projectsCount { projectsCount erc20ProjectsCount }
    }
    """

    # The same queries, but reached only through named and inline fragments. The named
    # fragments spread other fragments and `timeseries` is spread more than once.
    @fragments_document """
    query getMetric(#{@get_metric_variables}) {
      ...metricQueries
      ... on RootQueryType {
        projectsCount { ...counts }
      }
    }

    fragment metricQueries on RootQueryType {
      getMetric(metric: $metric) {
        ...timeseries
        ...metricMetadata
      }
      ...nvtQuery
    }

    fragment nvtQuery on RootQueryType {
      nvt: getMetric(metric: "nvt") {
        ... on Metric { ...timeseries }
      }
    }

    fragment timeseries on Metric {
      #{@timeseries_field}
    }

    fragment metricMetadata on Metric {
      metadata { ...metadataFields }
    }

    fragment metadataFields on MetricMetadata { metric }

    fragment counts on ProjectsCount { projectsCount erc20ProjectsCount }
    """

    setup context do
      Mimic.stub(Sanbase.Clickhouse.MetricAdapter, :timeseries_data, fn
        "mvrv_usd", _, _, _, _, _ ->
          {:ok, [%{datetime: context.from, value: 1.5}, %{datetime: context.to, value: 2.5}]}

        "nvt", _, _, _, _, _ ->
          {:ok, [%{datetime: context.from, value: 10.0}]}
      end)

      variables = %{
        "metric" => "mvrv_usd",
        "from" => DateTime.to_iso8601(context.from),
        "to" => DateTime.to_iso8601(context.to),
        "slug" => context.project.slug,
        "interval" => "1d",
        "aggregation" => "LAST"
      }

      %{variables: variables}
    end

    test "the fragments document returns the same data as the plain one", context do
      %{conn: conn, apikey: apikey, variables: variables} = context

      plain = run_document(conn, @plain_document, variables)
      fragments = run_document(conn, @fragments_document, variables)

      refute Map.has_key?(plain, "errors")
      refute Map.has_key?(fragments, "errors")
      assert fragments == plain

      assert fragments["data"] == %{
               "getMetric" => %{
                 "timeseriesData" => [
                   %{"d" => "2019-01-05T00:00:00Z", "v" => 1.5},
                   %{"d" => "2019-01-06T00:00:00Z", "v" => 2.5}
                 ],
                 "metadata" => %{"metric" => "mvrv_usd"}
               },
               "nvt" => %{"timeseriesData" => [%{"d" => "2019-01-05T00:00:00Z", "v" => 10.0}]},
               "projectsCount" => %{"projectsCount" => 2, "erc20ProjectsCount" => 0}
             }

      Sanbase.KafkaExporter.flush(:api_call_exporter)

      api_calls = get_exported_api_calls(apikey) |> Enum.map(& &1["query"]) |> Enum.sort()

      # Each document exports its three queries
      assert api_calls ==
               Enum.sort(
                 List.duplicate("getMetric|mvrv_usd", 2) ++
                   List.duplicate("getMetric|nvt", 2) ++ List.duplicate("projectsCount", 2)
               )
    end

    test "optional variables can be provided or left out", context do
      %{conn: conn, variables: variables} = context

      variables_list = [
        # A list of slugs instead of a single slug
        variables |> Map.delete("slug") |> Map.put("slugs", [context.project.slug]),
        # The variable with a default value is overridden
        Map.put(variables, "includeIncompleteData", false),
        # Optional variables explicitly set to null
        Map.merge(variables, %{"watchlistSlug" => nil, "labels" => nil}),
        Map.put(variables, "transform", nil),
        # An input object variable
        Map.put(variables, "transform", %{"type" => "moving_average", "movingAverageBase" => 2}),
        # Optional variables that are not selector-defining are left out
        Map.drop(variables, ["interval", "aggregation"])
      ]

      for variables <- variables_list do
        plain = run_document(conn, @plain_document, variables)
        fragments = run_document(conn, @fragments_document, variables)

        refute Map.has_key?(fragments, "errors"), inspect(fragments["errors"])
        assert %{"getMetric" => _, "nvt" => _, "projectsCount" => _} = fragments["data"]
        assert fragments == plain
      end
    end

    test "invalid variables return the same errors as in the plain document", context do
      %{conn: conn, apikey: apikey, variables: variables} = context

      variables_list = [
        # Required variables are missing
        Map.delete(variables, "from"),
        Map.delete(variables, "metric"),
        %{},
        # Wrong types
        Map.put(variables, "holdersCount", "not a number"),
        Map.put(variables, "from", "not a datetime"),
        Map.put(variables, "aggregation", "NOT_AN_AGGREGATION"),
        Map.put(variables, "transform", %{"noSuchField" => 1})
      ]

      for variables <- variables_list do
        plain = run_document(conn, @plain_document, variables)
        fragments = run_document(conn, @fragments_document, variables)

        assert [_ | _] = fragments["errors"]
        refute Map.has_key?(fragments, "data")

        assert error_messages(fragments) == error_messages(plain)
      end

      Sanbase.KafkaExporter.flush(:api_call_exporter)

      assert get_exported_api_calls(apikey) == []
    end

    test "an error in one of the queries does not affect the others", context do
      %{conn: conn, apikey: apikey, variables: variables} = context

      # The metric does not exist, so only the first getMetric fails
      variables = Map.put(variables, "metric", "no_such_metric")

      plain = run_document(conn, @plain_document, variables)
      fragments = run_document(conn, @fragments_document, variables)

      assert error_messages(fragments) == error_messages(plain)
      assert [%{"path" => ["getMetric" | _]}] = fragments["errors"]
      assert fragments["data"] == plain["data"]
      assert %{"getMetric" => nil, "nvt" => %{}, "projectsCount" => %{}} = fragments["data"]

      Sanbase.KafkaExporter.flush(:api_call_exporter)

      api_calls = get_exported_api_calls(apikey) |> Enum.map(& &1["query"]) |> Enum.sort()

      assert api_calls == ["getMetric|nvt", "getMetric|nvt", "projectsCount", "projectsCount"]
    end

    defp run_document(conn, document, variables) do
      conn
      |> post("/graphql", %{"query" => document, "variables" => variables})
      |> json_response(200)
    end

    # An error is reported once for every place in the document that has it. The plain
    # document writes the timeseries field twice and the fragments document once, so
    # only the distinct messages are the same.
    defp error_messages(result) do
      result["errors"] |> Enum.map(& &1["message"]) |> Enum.uniq() |> Enum.sort()
    end
  end

  # InMemoryKafka.Producer is a global singleton Agent shared across all tests.
  # Other concurrent test modules can produce api_call_data messages to it.
  # Filter by api_token to isolate this test's messages from other tests' messages.
  defp get_exported_api_calls(apikey) do
    api_token = apikey |> String.split("_") |> hd()

    state = Sanbase.InMemoryKafka.Producer.get_state()

    Map.get(state, "sanbase_api_call_data", [])
    |> Enum.map(fn {_, data} -> Jason.decode!(data) end)
    |> Enum.filter(fn data -> data["api_token"] == api_token end)
  end

  defp get_metric(conn, metric, slug, from, to, interval) do
    # Intentionally one query is defined as get_metric and the other as getMetric
    # so casing unification is tested
    query = """
    {
      getMetric(metric: "#{metric}") {
        timeseriesDataJson(slug: "#{slug}", from: "#{from}", to: "#{to}", interval: "#{interval}")      }
    }
    """

    conn
    |> post("/graphql", query_skeleton(query))
    |> json_response(200)
  end

  defp get_metric_with_version(conn, metric, version, slug, from, to, interval) do
    query = """
    {
      getMetric(metric: "#{metric}", version: "#{version}") {
        timeseriesDataJson(slug: "#{slug}", from: "#{from}", to: "#{to}", interval: "#{interval}")
      }
    }
    """

    conn
    |> post("/graphql", query_skeleton(query))
    |> json_response(200)
  end

  defp get_metric_timeseries_data_per_slug(conn, metric, slugs, from, to, interval) do
    slugs_str = Enum.map(slugs, &~s|"#{&1}"|) |> Enum.join(", ")

    query = """
    {
      getMetric(metric: "#{metric}") {
        timeseriesDataPerSlugJson(selector: {slugs: [#{slugs_str}]}, from: "#{from}", to: "#{to}", interval: "#{interval}")
      }
    }
    """

    conn
    |> post("/graphql", query_skeleton(query))
    |> json_response(200)
  end
end

defmodule SanbaseWeb.Graphql.DocumentOperationsAndDirectivesTest do
  # Not async: storing in the document cache is switched on through global app env.
  use SanbaseWeb.ConnCase, async: false

  import Sanbase.Factory
  import SanbaseWeb.Graphql.TestHelpers

  @before_send SanbaseWeb.Graphql.AbsintheBeforeSend

  setup do
    # The document cache stores results only when API call exporting is enabled
    Application.put_env(@before_send, :api_call_exporting_enabled, true)
    on_exit(fn -> Application.delete_env(@before_send, :api_call_exporting_enabled) end)

    Sanbase.InMemoryKafka.Producer.clear_state()

    user = insert(:user)
    {:ok, apikey} = Sanbase.Accounts.Apikey.generate_apikey(user)

    project = insert(:random_project)

    %{conn: setup_apikey_auth(build_conn(), apikey), apikey: apikey, slug: project.slug}
  end

  # A document is stored in the cache only if all of its queries are cached queries.
  # `allProjects` and `allErc20Projects` are, `projectsCount` is not.

  test "the documents in these tests are served from the cache", context do
    %{conn: conn, slug: slug} = context

    document = "{ allProjects { slug } }"

    assert run(conn, document, %{}) == %{"data" => %{"allProjects" => [%{"slug" => slug}]}}

    insert(:random_project)

    # The new project is not seen
    assert run(conn, document, %{}) == %{"data" => %{"allProjects" => [%{"slug" => slug}]}}
  end

  describe "document with more than one operation" do
    @plain_operations """
    query A { a: allProjects { slug } }
    query B { b: allProjects { slug } }
    query C { c: allProjects { slug } projectsCount { projectsCount } }
    """

    @fragment_operations """
    query A { ...FA }
    query B { ...FB }
    query C { ...FC }
    fragment FA on RootQueryType { a: allProjects { slug } }
    fragment FB on RootQueryType { b: allProjects { slug } }
    fragment FC on RootQueryType { c: allProjects { slug } projectsCount { projectsCount } }
    """

    for {name, document} <- [plain: @plain_operations, fragments: @fragment_operations] do
      test "the cached result of an operation is not served to another one - #{name}", context do
        %{conn: conn, slug: slug} = context
        document = unquote(document)

        # Run twice, so the second run of every operation can be served from the cache
        for _ <- 1..2 do
          assert run(conn, document, %{}, "A") == %{"data" => %{"a" => [%{"slug" => slug}]}}
          assert run(conn, document, %{}, "B") == %{"data" => %{"b" => [%{"slug" => slug}]}}
        end
      end

      test "only the queries of the executed operation are exported - #{name}", context do
        %{conn: conn, apikey: apikey} = context
        document = unquote(document)

        run(conn, document, %{}, "A")
        assert exported_queries(apikey) == ["allProjects"]

        run(conn, document, %{}, "C")
        assert exported_queries(apikey) == ["allProjects", "allProjects", "projectsCount"]
      end
    end
  end

  describe "document with @skip and @include" do
    @plain_directives """
    query($skip: Boolean!, $include: Boolean!, $withCount: Boolean = false) {
      allProjects @skip(if: $skip) { slug }
      allErc20Projects @include(if: $include) { slug }
      projectsCount @include(if: $withCount) { projectsCount }
    }
    """

    # The fragment `projects` is spread twice. Its first spread can be skipped while
    # the second one is not, so its query can run even if the first spread is skipped.
    @fragment_directives """
    query(
      $skip: Boolean!
      $include: Boolean!
      $withCount: Boolean = false
      $skipFirst: Boolean = false
    ) {
      ...erc20 @include(if: $include)
      ... on RootQueryType @skip(if: $skip) { ...projects @skip(if: $skipFirst) }
      ... @skip(if: $skip) { ...projects }
      ...count @include(if: $withCount)
    }
    fragment projects on RootQueryType { allProjects { slug } }
    fragment erc20 on RootQueryType { allErc20Projects { slug } }
    fragment count on RootQueryType { projectsCount { projectsCount } }
    """

    for {name, document} <- [plain: @plain_directives, fragments: @fragment_directives] do
      test "the cached result does not depend on previous directive values - #{name}", context do
        %{conn: conn} = context
        document = unquote(document)

        # Run twice, so the second run can be served from the cache
        for _ <- 1..2 do
          assert conn |> run(document, %{"skip" => false, "include" => true}) |> data_keys() ==
                   ["allErc20Projects", "allProjects"]

          assert conn |> run(document, %{"skip" => true, "include" => true}) |> data_keys() ==
                   ["allErc20Projects"]

          assert conn |> run(document, %{"skip" => false, "include" => false}) |> data_keys() ==
                   ["allProjects"]

          assert conn |> run(document, %{"skip" => true, "include" => false}) |> data_keys() ==
                   []
        end
      end

      test "the skipped queries are not exported - #{name}", context do
        %{conn: conn, apikey: apikey} = context
        document = unquote(document)

        run(conn, document, %{"skip" => true, "include" => false, "withCount" => true})
        assert exported_queries(apikey) == ["projectsCount"]

        run(conn, document, %{"skip" => false, "include" => false, "withCount" => true})
        assert exported_queries(apikey) == ["allProjects", "projectsCount", "projectsCount"]

        # Nothing runs, so nothing is exported
        run(conn, document, %{"skip" => true, "include" => false})
        assert exported_queries(apikey) == ["allProjects", "projectsCount", "projectsCount"]
      end
    end

    test "a fragment runs when only its first spread is skipped", context do
      %{conn: conn, apikey: apikey} = context

      variables = %{"skip" => false, "include" => false, "skipFirst" => true}

      assert conn |> run(@fragment_directives, variables) |> data_keys() == ["allProjects"]
      assert exported_queries(apikey) == ["allProjects"]
    end
  end

  describe "the cached result of a request is not served to a different request" do
    setup do
      insert(:random_project)

      # The order that allProjects returns the projects in
      [first, second] = Sanbase.Project.List.projects_page(1, 10) |> Enum.map(& &1.slug)

      %{first: first, second: second, slugs: [first, second]}
    end

    test "@skip and @include on nested fields", context do
      plain = """
      query($withName: Boolean!, $skipTicker: Boolean!) {
        allProjects {
          slug
          name @include(if: $withName)
          ticker @skip(if: $skipTicker)
        }
      }
      """

      fragments = """
      query($withName: Boolean!, $skipTicker: Boolean!) {
        ...root
      }
      fragment root on RootQueryType { allProjects { ...fields } }
      fragment fields on Project {
        slug
        ...name @include(if: $withName)
        ... @skip(if: $skipTicker) { ticker }
      }
      fragment name on Project { name }
      """

      requests =
        for document <- [plain, fragments],
            {with_name, skip_ticker, fields} <- [
              {true, false, ["name", "slug", "ticker"]},
              {true, true, ["name", "slug"]},
              {false, false, ["slug", "ticker"]},
              {false, true, ["slug"]}
            ] do
          variables = %{"withName" => with_name, "skipTicker" => skip_ticker}

          {document, variables,
           fn %{"allProjects" => [project | _]} -> project_fields(project) end, fields}
        end

      assert_no_leak(context.conn, requests)
    end

    test "variables used as arguments", context do
      %{first: first, second: second} = context

      plain = """
      query($page: Int = 2) { allProjects(page: $page, pageSize: 1) { slug } }
      """

      fragments = """
      query($page: Int = 2) { ... on RootQueryType { ...root } }
      fragment root on RootQueryType { allProjects(page: $page, pageSize: 1) { slug } }
      """

      requests =
        for document <- [plain, fragments],
            {variables, slug} <- [
              {%{"page" => 1}, first},
              {%{"page" => 2}, second},
              {%{}, second}
            ] do
          {document, variables, & &1, %{"allProjects" => [%{"slug" => slug}]}}
        end

      assert_no_leak(context.conn, requests)
    end

    test "documents that differ only in a fragment", context do
      %{slugs: slugs} = context

      document = fn fragment ->
        """
        query { ...root }
        fragment root on RootQueryType { #{fragment} }
        """
      end

      requests = [
        {document.("allProjects { slug }"), %{}, &data_shape/1, %{"allProjects" => ["slug"]}},
        {document.("allProjects { name }"), %{}, &data_shape/1, %{"allProjects" => ["name"]}},
        {document.("allErc20Projects { slug }"), %{}, & &1, %{"allErc20Projects" => []}},
        # Without paging the projects are not ordered
        {document.("renamed: allProjects { slug }"), %{},
         fn %{"renamed" => projects} -> projects |> Enum.map(& &1["slug"]) |> Enum.sort() end,
         Enum.sort(slugs)},
        {document.("allProjects(pageSize: 1, page: 1) { slug }"), %{}, & &1,
         %{"allProjects" => [%{"slug" => hd(slugs)}]}}
      ]

      assert_no_leak(context.conn, requests)
    end

    test "documents that differ only in the fragment that is spread", context do
      # All fragments must be used, so the one that is not spread at the top is spread
      # in a selection that is skipped
      document = fn spread, unused ->
        """
        query {
          allProjects { ...#{spread} }
          allErc20Projects @skip(if: true) { ...#{unused} }
        }
        fragment slug on Project { slug }
        fragment name on Project { name }
        """
      end

      requests = [
        {document.("slug", "name"), %{}, &data_shape/1, %{"allProjects" => ["slug"]}},
        {document.("name", "slug"), %{}, &data_shape/1, %{"allProjects" => ["name"]}}
      ]

      assert_no_leak(context.conn, requests)
    end

    # Every request is run in two rounds. The results of the first round are stored in
    # the cache and the second round can be served from it. A request must get its own
    # result in both.
    defp assert_no_leak(conn, requests) do
      for round <- 1..2, {document, variables, transform, expected} <- requests do
        result = run(conn, document, variables)

        refute Map.has_key?(result, "errors"), inspect(result["errors"])

        assert transform.(result["data"]) == expected,
               "Wrong result #{inspect(result["data"])} in round #{round} " <>
                 "for #{inspect(variables)} and document:\n#{document}"
      end
    end

    defp project_fields(project), do: project |> Map.keys() |> Enum.sort()

    # The fields of the first element of every list in the data
    defp data_shape(data) do
      Map.new(data, fn {key, [first | _]} -> {key, project_fields(first)} end)
    end
  end

  describe "alias collision handling in API call exporting" do
    test "aliases differing only by underscore or case are exported and counted separately",
         context do
      %{conn: conn, apikey: apikey} = context

      document = """
      query {
        a: getMetric(metric: "price_usd") { metadata { metric } }
        a_: getMetric(metric: "mvrv_usd") { metadata { metric } }
        _a: getMetric(metric: "volume_usd") { metadata { metric } }
        A: getMetric(metric: "marketcap_usd") { metadata { metric } }
      }
      """

      result = run(conn, document, %{})
      refute Map.has_key?(result, "errors"), inspect(result["errors"])
      assert result["data"] |> Map.keys() |> Enum.sort() == ["A", "_a", "a", "a_"]

      assert exported_queries(apikey) == [
               "getMetric|marketcap_usd",
               "getMetric|mvrv_usd",
               "getMetric|price_usd",
               "getMetric|volume_usd"
             ]
    end

    test "an error on one colliding alias does not suppress export of the succeeding alias",
         context do
      %{conn: conn, apikey: apikey} = context

      document = """
      query {
        a: getMetric(metric: "price_usd") { metadata { metric } }
        a_: getMetric(metric: "nonexistent_metric_xyz") { metadata { metric } }
      }
      """

      result = run(conn, document, %{})
      assert result["data"]["a"] == %{"metadata" => %{"metric" => "price_usd"}}
      assert is_list(result["errors"])

      assert exported_queries(apikey) == ["getMetric|price_usd"]
    end

    test "unaliased snake_case get_metric still exports with metric name", context do
      %{conn: conn, apikey: apikey} = context

      document = """
      query {
        get_metric(metric: "price_usd") { metadata { metric } }
      }
      """

      result = run(conn, document, %{})
      refute Map.has_key?(result, "errors"), inspect(result["errors"])

      assert exported_queries(apikey) == ["getMetric|price_usd"]
    end
  end

  defp run(conn, document, variables, operation_name \\ nil) do
    params = %{"query" => document, "variables" => variables}

    params =
      if operation_name, do: Map.put(params, "operationName", operation_name), else: params

    conn |> post("/graphql", params) |> json_response(200)
  end

  defp data_keys(%{"data" => data} = result) do
    refute Map.has_key?(result, "errors")

    data |> Map.keys() |> Enum.sort()
  end

  # InMemoryKafka.Producer is shared by all tests, so the API calls are filtered by the
  # api token of the test.
  defp exported_queries(apikey) do
    Sanbase.KafkaExporter.flush(:api_call_exporter)

    api_token = apikey |> String.split("_") |> hd()

    Sanbase.InMemoryKafka.Producer.get_state()
    |> Map.get("sanbase_api_call_data", [])
    |> Enum.map(fn {_, data} -> Jason.decode!(data) end)
    |> Enum.filter(&(&1["api_token"] == api_token))
    |> Enum.map(& &1["query"])
    |> Enum.sort()
  end
end

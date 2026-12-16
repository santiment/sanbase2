defmodule SanbaseWeb.Graphql.Phase.Document.Complexity.PreprocessTest do
  use SanbaseWeb.ConnCase, async: true

  import Sanbase.Factory

  alias SanbaseWeb.Graphql.Phase.Document.Complexity.Preprocess
  alias SanbaseWeb.Graphql.Schema

  # ClickHouse/Price metrics (`mvrv_usd`, `price_usd`) have complexity_weight 0.3;
  # Twitter metrics (`twitter_followers`) and non-getMetric queries (`historyPrice`) have weight 1.
  @light_metric "mvrv_usd"
  @heavy_metric "twitter_followers"
  @from "2020-01-01T00:00:00Z"
  @to "2024-01-01T00:00:00Z"
  @interval "1h"

  defp analyze_complexity(document, opts \\ []) do
    pipeline_opts = [
      analyze_complexity: true,
      max_complexity: 500_000,
      variables: Keyword.get(opts, :variables, %{}),
      operation_name: Keyword.get(opts, :operation_name),
      context: %{auth: %{auth_method: :none, plan: "FREE", subscription: nil}}
    ]

    pipeline =
      Schema
      |> Absinthe.Pipeline.for_document(pipeline_opts)
      |> Absinthe.Pipeline.insert_before(
        Absinthe.Phase.Document.Complexity.Analysis,
        Preprocess
      )
      |> Absinthe.Pipeline.before(Absinthe.Phase.Document.Complexity.Result)

    {:ok, blueprint, _phases} = Absinthe.Pipeline.run(document, pipeline)
    Absinthe.Blueprint.current_operation(blueprint).complexity
  end

  test "getMetric in top-level and nested fragments gets the same complexity as plain queries" do
    plain = """
    query {
      getMetric(metric: "#{@light_metric}") {
        timeseriesDataJson(slug: "bitcoin", from: "#{@from}", to: "#{@to}", interval: "#{@interval}")
      }
    }
    """

    top_level_fragment = """
    query { ...root }
    fragment root on RootQueryType {
      getMetric(metric: "#{@light_metric}") {
        timeseriesDataJson(slug: "bitcoin", from: "#{@from}", to: "#{@to}", interval: "#{@interval}")
      }
    }
    """

    nested_fragments = """
    query { ... on RootQueryType { ...root } }
    fragment root on RootQueryType {
      getMetric(metric: "#{@light_metric}") { ...ts }
    }
    fragment ts on Metric {
      timeseriesDataJson(slug: "bitcoin", from: "#{@from}", to: "#{@to}", interval: "#{@interval}")
    }
    """

    heavy_plain = """
    query {
      getMetric(metric: "#{@heavy_metric}") {
        timeseriesDataJson(slug: "bitcoin", from: "#{@from}", to: "#{@to}", interval: "#{@interval}")
      }
    }
    """

    plain_complexity = analyze_complexity(plain)
    heavy_complexity = analyze_complexity(heavy_plain)

    # mvrv_usd has weight 0.3 vs 1.0 for twitter_followers
    assert plain_complexity < div(heavy_complexity, 2)
    assert analyze_complexity(top_level_fragment) == plain_complexity
    assert analyze_complexity(nested_fragments) == plain_complexity
  end

  test "only the executed operation determines metric complexity weights" do
    document = """
    query Heavy {
      getMetric(metric: "#{@heavy_metric}") {
        timeseriesDataJson(slug: "bitcoin", from: "#{@from}", to: "#{@to}", interval: "#{@interval}")
      }
    }

    query Light {
      getMetric(metric: "#{@light_metric}") {
        timeseriesDataJson(slug: "bitcoin", from: "#{@from}", to: "#{@to}", interval: "#{@interval}")
      }
    }
    """

    light_only = """
    query Light {
      getMetric(metric: "#{@light_metric}") {
        timeseriesDataJson(slug: "bitcoin", from: "#{@from}", to: "#{@to}", interval: "#{@interval}")
      }
    }
    """

    heavy_only = """
    query Heavy {
      getMetric(metric: "#{@heavy_metric}") {
        timeseriesDataJson(slug: "bitcoin", from: "#{@from}", to: "#{@to}", interval: "#{@interval}")
      }
    }
    """

    assert analyze_complexity(document, operation_name: "Light") == analyze_complexity(light_only)
    assert analyze_complexity(document, operation_name: "Heavy") == analyze_complexity(heavy_only)
  end

  test "non-getMetric queries before getMetric do not steal its complexity weight" do
    history_first = """
    query {
      historyPrice(slug: "bitcoin", from: "#{@from}", to: "#{@to}", interval: "1d") {
        datetime
        priceUsd
      }
      getMetric(metric: "#{@light_metric}") {
        timeseriesDataJson(slug: "bitcoin", from: "#{@from}", to: "#{@to}", interval: "#{@interval}")
      }
    }
    """

    metric_first = """
    query {
      getMetric(metric: "#{@light_metric}") {
        timeseriesDataJson(slug: "bitcoin", from: "#{@from}", to: "#{@to}", interval: "#{@interval}")
      }
      historyPrice(slug: "bitcoin", from: "#{@from}", to: "#{@to}", interval: "1d") {
        datetime
        priceUsd
      }
    }
    """

    assert analyze_complexity(history_first) == analyze_complexity(metric_first)
  end

  test "shared Metric fragment prefers non-skipped getMetric and max weight when both run" do
    document = """
    query($skipHeavy: Boolean!) {
      heavy: getMetric(metric: "#{@heavy_metric}") @skip(if: $skipHeavy) {
        ...ts
      }
      light: getMetric(metric: "#{@light_metric}") {
        ...ts
      }
    }
    fragment ts on Metric {
      timeseriesDataJson(slug: "bitcoin", from: "#{@from}", to: "#{@to}", interval: "#{@interval}")
    }
    """

    both_active = analyze_complexity(document, variables: %{"skipHeavy" => false})
    heavy_skipped = analyze_complexity(document, variables: %{"skipHeavy" => true})

    # When twitter_followers is active, the shared fragment takes the heavier weight (1.0).
    # When twitter_followers is skipped, the active mvrv_usd weight (0.3) wins.
    assert heavy_skipped < div(both_active, 2)
  end

  test "skipped unshared getMetric keeps its metric weight instead of falling back to 1" do
    document = """
    query($skip: Boolean!) {
      getMetric(metric: "#{@light_metric}") @skip(if: $skip) {
        timeseriesDataJson(slug: "bitcoin", from: "#{@from}", to: "#{@to}", interval: "#{@interval}")
      }
    }
    """

    assert analyze_complexity(document, variables: %{"skip" => true}) ==
             analyze_complexity(document, variables: %{"skip" => false})
  end

  test "clears the process dictionary when a document has no getMetric queries" do
    with_metric = """
    query {
      getMetric(metric: "#{@light_metric}") {
        timeseriesDataJson(slug: "bitcoin", from: "#{@from}", to: "#{@to}", interval: "#{@interval}")
      }
    }
    """

    without_metric = "{ projectsCount { projectsCount } }"

    analyze_complexity(with_metric)
    assert is_map(Process.get(:__metric_name_from_get_metric_api__))

    analyze_complexity(without_metric)
    assert Process.get(:__metric_name_from_get_metric_api__) == nil
  end

  test "HTTP request with getMetric in fragments passes max_complexity under 0.3 weight",
       %{conn: conn} do
    project = insert(:random_project)

    Mimic.stub(Sanbase.Price, :timeseries_metric_data, fn _, _, _, _, _, _ ->
      {:ok, []}
    end)

    # 4 years at 1h has complexity ~42,078 with weight 0.3 (under the 50,000 cap),
    # whereas weight 1.0 yields ~140,257 and rejects the request.
    fragment_query = fn metric ->
      """
      query { ...root }
      fragment root on RootQueryType {
        getMetric(metric: "#{metric}") { ...ts }
      }
      fragment ts on Metric {
        timeseriesDataJson(slug: "#{project.slug}", from: "#{@from}", to: "#{@to}", interval: "#{@interval}")
      }
      """
    end

    light_result =
      conn |> post("/graphql", %{"query" => fragment_query.("price_usd")}) |> json_response(200)

    refute Map.has_key?(light_result, "errors"), inspect(light_result["errors"])
    assert %{"getMetric" => %{"timeseriesDataJson" => []}} = light_result["data"]

    heavy_result =
      conn |> post("/graphql", %{"query" => fragment_query.(@heavy_metric)}) |> json_response(200)

    assert Enum.any?(
             heavy_result["errors"] || [],
             &String.contains?(&1["message"], "too complex")
           )
  end

  test "repeated response key with different metrics uses the heaviest complexity weight",
       %{conn: conn} do
    project = insert(:random_project)

    # Absinthe merges sibling root fields sharing a response key into the last one,
    # keeping the last field's arguments while running all earlier fields' selections.
    # Putting timeseriesDataJson under price_usd (0.3) and repeating the key with
    # twitter_followers (1.0) must still be costed at weight 1.0 and rejected.
    document = """
    query {
      m: getMetric(metric: "price_usd") {
        timeseriesDataJson(slug: "#{project.slug}", from: "#{@from}", to: "#{@to}", interval: "#{@interval}")
      }
      m: getMetric(metric: "#{@heavy_metric}") {
        __typename
      }
    }
    """

    heavy_only = """
    query {
      m: getMetric(metric: "#{@heavy_metric}") {
        timeseriesDataJson(slug: "#{project.slug}", from: "#{@from}", to: "#{@to}", interval: "#{@interval}")
      }
    }
    """

    assert analyze_complexity(document) >= analyze_complexity(heavy_only)

    result = conn |> post("/graphql", %{"query" => document}) |> json_response(200)

    assert Enum.any?(
             result["errors"] || [],
             &String.contains?(&1["message"], "too complex")
           )
  end

  test "skipped repeated response key does not inflate the active metric's weight" do
    document = """
    query($skipHeavy: Boolean!) {
      m: getMetric(metric: "#{@light_metric}") {
        timeseriesDataJson(slug: "bitcoin", from: "#{@from}", to: "#{@to}", interval: "#{@interval}")
      }
      m: getMetric(metric: "#{@heavy_metric}") @skip(if: $skipHeavy) {
        __typename
      }
    }
    """

    both_active = analyze_complexity(document, variables: %{"skipHeavy" => false})
    heavy_skipped = analyze_complexity(document, variables: %{"skipHeavy" => true})

    assert heavy_skipped < div(both_active, 2)
  end
end

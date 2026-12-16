defmodule SanbaseWeb.Graphql.ProjectApiForbiddenFieldsTest do
  use SanbaseWeb.ConnCase, async: true

  import SanbaseWeb.Graphql.TestHelpers

  test "public project listing forbidden fields", context do
    query = """
    {
      allProjects {
        id,
        ethBalance,
        btcBalance,
        roiUsd,
        fundsRaisedIcos {
          amount,
          currencyCode
        },
        initialIco {
          id
        },
        icos {
          id
        }
      }
    }
    """

    result =
      context.conn
      |> post("/graphql", query_skeleton(query, "allProjects"))

    [error | _] = json_response(result, 200)["errors"]

    assert error["message"] ==
             "Cannot query [\"initialIco\", \"icos\", \"fundsRaisedIcos\"] on a query that returns more than 1 project."
  end

  test "inline fragment on allowed fields succeeds without crashing", context do
    query = """
    {
      allProjects {
        ... on Project {
          slug
        }
      }
    }
    """

    result =
      context.conn
      |> post("/graphql", query_skeleton(query, "allProjects"))
      |> json_response(200)

    refute Map.has_key?(result, "errors"), inspect(result["errors"])
    assert is_list(result["data"]["allProjects"])
  end

  test "inline fragment with forbidden fields is rejected", context do
    query = """
    {
      allProjects {
        ... on Project {
          icos {
            id
          }
        }
      }
    }
    """

    result =
      context.conn
      |> post("/graphql", query_skeleton(query, "allProjects"))
      |> json_response(200)

    [error | _] = result["errors"]

    assert error["message"] ==
             "Cannot query [\"icos\"] on a query that returns more than 1 project."
  end

  test "named fragment spread with forbidden fields is rejected", context do
    query = """
    query {
      allProjects {
        ...ProjectFields
      }
    }

    fragment ProjectFields on Project {
      slug
      availableMetrics
      icos {
        id
      }
    }
    """

    result =
      context.conn
      |> post("/graphql", %{"query" => query})
      |> json_response(200)

    [error | _] = result["errors"]
    assert error["message"] =~ "Cannot query"
    assert error["message"] =~ "availableMetrics"
    assert error["message"] =~ "icos"
  end

  test "skipped forbidden field inside a fragment is allowed", context do
    query = """
    query($skip: Boolean!) {
      allProjects {
        slug
        ... on Project {
          icos @skip(if: $skip) {
            id
          }
        }
      }
    }
    """

    result =
      context.conn
      |> post("/graphql", %{"query" => query, "variables" => %{"skip" => true}})
      |> json_response(200)

    refute Map.has_key?(result, "errors"), inspect(result["errors"])
    assert is_list(result["data"]["allProjects"])
  end
end

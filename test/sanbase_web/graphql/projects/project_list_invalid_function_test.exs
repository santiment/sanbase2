defmodule SanbaseWeb.Graphql.ProjectListInvalidFunctionTest do
  use SanbaseWeb.ConnCase, async: false

  import SanbaseWeb.Graphql.TestHelpers

  defp all_projects_by_function(conn, function) do
    query = """
    {
      allProjectsByFunction(function: #{inspect(Jason.encode!(function))}) {
        projects { slug }
      }
    }
    """

    conn
    |> post("/graphql", query_skeleton(query))
    |> json_response(200)
  end

  defp error_message(result) do
    assert %{"errors" => [%{"message" => message} | _]} = result
    message
  end

  test "an unknown function name is an error", %{conn: conn} do
    function = %{"name" => "price_usd", "args" => %{"metric" => "price_usd"}}

    assert error_message(all_projects_by_function(conn, function)) =~
             "Unsupported watchlist function: \"price_usd\""
  end

  test "an unknown function field is an error", %{conn: conn} do
    function = %{"name" => "selector", "args" => %{}, "filter" => %{}}

    assert error_message(all_projects_by_function(conn, function)) =~
             "Unsupported watchlist function fields: filter"
  end

  # The test env creates missing atoms (see Sanbase.Utils.Map), so the failure
  # production sees for an unknown key is simulated.
  test "an unknown selector key is an error", %{conn: conn} do
    function = %{"name" => "selector", "args" => %{"filters" => []}}

    Sanbase.Mock.prepare_mock(Sanbase.Utils.Map, :atomize_keys, fn _ ->
      raise ArgumentError, "not an already existing atom"
    end)
    |> Sanbase.Mock.run_with_mocks(fn ->
      assert error_message(all_projects_by_function(conn, function)) =~
               "it contains an unsupported key"
    end)
  end
end

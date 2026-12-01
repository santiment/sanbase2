defmodule Sanbase.Project.InfoTest do
  use SanbaseWeb.ConnCase, async: true

  import Sanbase.Factory
  import SanbaseWeb.Graphql.TestHelpers

  test "get project's available metrics", context do
    %{slug: btc} = insert(:project, slug: unique_str("bitcoin"))
    %{slug: eth} = insert(:project, slug: unique_str("ethereum"))

    rows = [
      [btc, "bitcoin full info", "short btc info"],
      [eth, "ethereum full info", "short eth info"]
    ]

    Sanbase.Mock.prepare_mock2(&Sanbase.ClickhouseRepo.query/3, {:ok, %{rows: rows}})
    |> Sanbase.Mock.run_with_mocks(fn ->
      result = get_projects_info(context.conn) |> get_in(["data", "allProjects"])
      assert length(result) == 2

      assert %{
               "info" => %{"full" => "bitcoin full info", "summary" => "short btc info"},
               "slug" => btc
             } in result

      assert %{
               "info" => %{"full" => "ethereum full info", "summary" => "short eth info"},
               "slug" => eth
             } in result
    end)
  end

  defp get_projects_info(conn) do
    query = """
    {
      allProjects{
        slug
        info {
          full
          summary
        }
      }
    }
    """

    conn
    |> post("/graphql", query_skeleton(query))
    |> json_response(200)
  end
end

defmodule SanbaseWeb.Graphql.Clickhouse.ProjectApiProjectSignalsTest do
  use SanbaseWeb.ConnCase, async: true

  import Sanbase.Factory
  import SanbaseWeb.Graphql.TestHelpers

  alias Sanbase.Signal

  setup do
    %{user: user} = insert(:subscription_pro_sanbase, user: insert(:user))
    conn = setup_jwt_auth(build_conn(), user)

    %{slug: slug} = insert(:random_project, slug: unique_str("multi-collateral-dai"))

    [
      conn: conn,
      slug: slug
    ]
  end

  test "Fetch available anomalies for project with slug", context do
    %{conn: conn, slug: slug} = context

    Mimic.stub(Signal, :available_signals, fn _ -> {:ok, ["dai_mint"]} end)

    result =
      get_available_signals(conn, slug)
      |> get_in(["data", "projectBySlug", "availableSignals"])

    assert result === ["dai_mint"]
  end

  # Private functions

  defp get_available_signals(conn, slug) do
    query = get_available_signals_query(slug)

    conn
    |> post("/graphql", query_skeleton(query, "projectBySlug"))
    |> json_response(200)
  end

  defp get_available_signals_query(slug) do
    """
    {
      projectBySlug(slug: "#{slug}") {
        availableSignals
      }
    }
    """
  end
end

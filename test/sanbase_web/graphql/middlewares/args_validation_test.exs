defmodule SanbaseWeb.Graphql.Middlewares.ArgsValidationTest do
  use SanbaseWeb.ConnCase, async: true

  import Sanbase.Factory
  import SanbaseWeb.Graphql.TestHelpers

  setup do
    insert(:insights_fallback_user)
    user = insert(:user)
    conn = setup_jwt_auth(build_conn(), user)

    %{conn: conn}
  end

  describe "non-negative pagination arguments" do
    test "comments with a negative limit return an error", %{conn: conn} do
      blockchain_address = insert(:blockchain_address)

      query = """
      {
        comments(entityType: BLOCKCHAIN_ADDRESS, id: #{blockchain_address.id}, limit: -1) {
          id
        }
      }
      """

      assert execute_query_with_error(conn, query, "comments") ==
               "The limit argument must not be negative."
    end

    test "commentsFeed with a negative limit returns an error", %{conn: conn} do
      query = """
      {
        commentsFeed(limit: -1) {
          id
        }
      }
      """

      assert execute_query_with_error(conn, query, "commentsFeed") ==
               "The limit argument must not be negative."
    end

    test "a negative size returns an error", %{conn: conn} do
      query = """
      {
        getTrendingWords(from: "2024-01-01T00:00:00Z", to: "2024-01-02T00:00:00Z", interval: "1d", size: -1) {
          datetime
        }
      }
      """

      assert execute_query_with_error(conn, query, "getTrendingWords") ==
               "The size argument must not be negative."
    end

    test "zero and positive values pass through", %{conn: conn} do
      query = """
      {
        commentsFeed(limit: 0) {
          id
        }
      }
      """

      assert execute_query(conn, query, "commentsFeed") == []
    end
  end

  test "fields that list an argument in validated_args keep their own message", %{conn: conn} do
    query = """
    {
      allInsights(page: 1, pageSize: -5) {
        id
      }
    }
    """

    assert execute_query_with_error(conn, query, "allInsights") ==
             "The page and page_size arguments must be positive integers."
  end
end

defmodule SanbaseWeb.Graphql.WordsSocialDominanceApiTest do
  use SanbaseWeb.ConnCase, async: true

  import Sanbase.Factory
  import SanbaseWeb.Graphql.TestHelpers

  setup do
    %{user: user} = insert(:subscription_pro_sanbase, user: insert(:user))
    conn = setup_jwt_auth(build_conn(), user)

    %{conn: conn}
  end

  test "returns an error when the selector has no words", context do
    for selector <- ["", "(selector: { word: \"btc\" })", "(selector: { words: null })"] do
      query = """
      {
        wordsSocialDominance#{selector}{
          word
        }
      }
      """

      error_msg = execute_query_with_error(context.conn, query, "wordsSocialDominance")
      assert error_msg == "Missing required `selector` argument with a `words` field"
    end
  end
end

defmodule SanbaseWeb.Graphql.WordsContextApiTest do
  use SanbaseWeb.ConnCase, async: true

  import Sanbase.Factory
  import SanbaseWeb.Graphql.TestHelpers

  setup do
    %{user: user} = insert(:subscription_pro_sanbase, user: insert(:user))
    conn = setup_jwt_auth(build_conn(), user)

    %{conn: conn}
  end

  test "returns an error when the selector has no word or words", context do
    for selector <- ["", "selector: { word: null }", "selector: { words: null }"] do
      query = """
      {
        wordsContext(
          #{selector}
          source: ALL
          size: 10
          from: "2024-09-28T00:00:00Z"
          to: "2024-09-30T00:00:00Z"
        ){
          word
        }
      }
      """

      error_msg = execute_query_with_error(context.conn, query, "wordsContext")
      assert error_msg == "Missing required `selector` argument with a `word` or `words` field"
    end
  end
end

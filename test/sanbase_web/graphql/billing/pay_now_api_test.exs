defmodule SanbaseWeb.Graphql.Billing.PayNowApiTest do
  use SanbaseWeb.ConnCase, async: true

  import Sanbase.Factory
  import SanbaseWeb.Graphql.TestHelpers

  setup do
    user = insert(:user)
    conn = setup_jwt_auth(build_conn(), user)

    %{conn: conn, user: user}
  end

  test "payNow for a subscription that does not exist returns an error", context do
    assert execute_mutation_with_error(context.conn, pay_now_query(0)) =~
             "User is not authorized to pay for this subscription"
  end

  defp pay_now_query(subscription_id) do
    """
    mutation {
      payNow(subscriptionId: #{subscription_id}) {
        id
      }
    }
    """
  end
end

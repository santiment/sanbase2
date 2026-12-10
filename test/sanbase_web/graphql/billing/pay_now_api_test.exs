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

  test "payNow returns the Stripe error message when Stripe rejects the request", context do
    subscription = insert(:subscription_pro_sanbase, user: context.user, status: :trialing)

    Mimic.stub(Sanbase.StripeApi, :update_subscription, fn _, _ ->
      {:error,
       %Stripe.Error{
         source: :stripe,
         code: :invalid_request_error,
         message: "This customer has no default payment method.",
         extra: %{card_code: :resource_missing}
       }}
    end)

    assert execute_mutation_with_error(context.conn, pay_now_query(subscription.id)) ==
             "This customer has no default payment method."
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

defmodule SanbaseWeb.Admin.PromoTrialLive.FormTest do
  use SanbaseWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Sanbase.Factory

  alias Sanbase.Billing.Subscription.PromoTrial
  alias Sanbase.Repo
  alias Sanbase.StripeApi
  alias Sanbase.StripeApiTestResponse

  setup do
    admin = insert(:user)
    {:ok, _} = Sanbase.Accounts.UserRole.create(admin.id, role(:admin_panel_editor).id)
    {:ok, jwt_tokens} = SanbaseWeb.Guardian.get_jwt_tokens(admin)
    conn = Plug.Test.init_test_session(build_conn(), jwt_tokens)

    test_pid = self()

    Sanbase.MimicHelpers.stub_mocks([
      {StripeApi, [:passthrough],
       [
         create_promo_coupon: fn _ -> {:ok, %Stripe.Coupon{id: "promo_coupon"}} end,
         create_subscription: fn args ->
           send(test_pid, {:stripe_create_subscription, args})
           status = if args[:coupon], do: "active", else: "trialing"
           StripeApiTestResponse.create_subscription_resp(status: status)
         end
       ]}
    ])

    {:ok, conn: conn, user: insert(:user, stripe_customer_id: "cus_promo_form")}
  end

  test "grants a trialing subscription by default", context do
    {:ok, view, _html} = live(context.conn, "/admin/promo_trials/new")

    assert view |> element("#summary-status") |> render() =~ "trialing"

    submit(view, context)
    assert_receive {:stripe_create_subscription, %{trial_end: _} = args}
    refute Map.has_key?(args, :coupon)
    refute Repo.get_by(PromoTrial, user_id: context.user.id).grant_as_active
  end

  test "the toggle grants an active subscription", context do
    {:ok, view, _html} = live(context.conn, "/admin/promo_trials/new")

    view |> element("#grant-as-active") |> render_click()
    assert view |> element("#summary-status") |> render() =~ "active"

    submit(view, context)
    assert_receive {:stripe_create_subscription, %{coupon: "promo_coupon"} = args}
    refute Map.has_key?(args, :trial_end)
    assert Repo.get_by(PromoTrial, user_id: context.user.id).grant_as_active
  end

  defp submit(view, %{user: user, plans: plans}) do
    render_click(view, "select_user", %{"id" => to_string(user.id)})
    render_click(view, "toggle_plan", %{"id" => to_string(plans.plan_pro_sanbase.id)})
    render_click(view, "submit", %{})
  end
end

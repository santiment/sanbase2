defmodule Sanbase.Billing.UpcomingInvoiceTest do
  use Sanbase.DataCase, async: false

  import Mock
  import Sanbase.Factory

  alias Sanbase.Billing
  alias Sanbase.StripeApi

  @stub_name __MODULE__.StripeStub

  @flexible_error %Stripe.Error{
    source: :stripe,
    code: :invalid_request_error,
    message:
      "The Upcoming Invoice API does not support `billing_mode = flexible` subscriptions. " <>
        "To preview invoices for these subscriptions, use the Create Preview Invoice API instead."
  }

  setup do
    previous = Application.get_env(:sanbase, StripeApi, [])

    Application.put_env(
      :sanbase,
      StripeApi,
      Keyword.put(previous, :req_options, plug: {Req.Test, @stub_name})
    )

    on_exit(fn -> Application.put_env(:sanbase, StripeApi, previous) end)

    user = insert(:user)

    subscription =
      insert(:subscription_pro_sanbase,
        user: user,
        stripe_id: "sub_flexible_test",
        status: "trialing"
      )

    %{user: user, subscription: subscription}
  end

  test "previews the invoice of a subscription in the flexible billing mode", context do
    %{user: user, subscription: subscription} = context

    Req.Test.stub(@stub_name, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      assert conn.method == "POST"
      assert conn.request_path == "/v1/invoices/create_preview"
      assert URI.decode_query(body) == %{"subscription" => "sub_flexible_test"}
      assert ["2025-11-17.clover"] = Plug.Conn.get_req_header(conn, "stripe-version")

      Req.Test.json(conn, %{
        "object" => "invoice",
        "period_start" => 1_767_657_600,
        "period_end" => 1_799_193_600,
        "total" => 270_000,
        "amount_due" => 270_000
      })
    end)

    with_mock Stripe.Invoice, [:passthrough],
      upcoming: fn _params -> {:error, @flexible_error} end do
      assert {:ok, invoice} = Billing.upcoming_invoice(user, subscription.id)

      assert invoice == %{
               period_start: DateTime.from_unix!(1_767_657_600),
               period_end: DateTime.from_unix!(1_799_193_600),
               amount_due: 270_000
             }
    end
  end

  test "returns the error of a failed preview as a Stripe error", context do
    %{user: user, subscription: subscription} = context

    Req.Test.stub(@stub_name, fn conn ->
      conn
      |> Plug.Conn.put_status(400)
      |> Req.Test.json(%{
        "error" => %{"type" => "invalid_request_error", "message" => "No such subscription"}
      })
    end)

    with_mock Stripe.Invoice, [:passthrough],
      upcoming: fn _params -> {:error, @flexible_error} end do
      assert {:error,
              %Stripe.Error{code: :invalid_request_error, message: "No such subscription"}} =
               Billing.upcoming_invoice(user, subscription.id)
    end
  end

  test "returns other errors of the upcoming invoice API unchanged", context do
    %{user: user, subscription: subscription} = context

    error = %Stripe.Error{source: :stripe, code: :invalid_request_error, message: "Other"}

    Req.Test.stub(@stub_name, fn _conn -> flunk("the preview API must not be called") end)

    with_mock Stripe.Invoice, [:passthrough], upcoming: fn _params -> {:error, error} end do
      assert {:error, ^error} = Billing.upcoming_invoice(user, subscription.id)
    end
  end

  test "a subscription without a Stripe id has no upcoming invoice", %{user: user} do
    subscription = insert(:subscription_pro_sanbase, user: user, stripe_id: nil, status: "active")
    test_pid = self()

    Mimic.stub(StripeApi, :upcoming_invoice, fn stripe_id ->
      send(test_pid, {:stripe_called, stripe_id})
      {:error, :unexpected}
    end)

    refute match?({:ok, _}, Billing.upcoming_invoice(user, subscription.id))
    refute_received {:stripe_called, _}
  end
end

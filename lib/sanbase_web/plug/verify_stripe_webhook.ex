defmodule SanbaseWeb.Plug.VerifyStripeWebhook do
  @moduledoc ~s"""
  Verify the events that Stripe sends to our webhook endpoint.

  This plug should be placed before Plug.Parsers because it needs to read the raw body.
  It only verifies signature if the path matches the stripe webhook path, otherwise it skips.
  Upon succesfull verification of the signature the event map is preserved in conn.assigns[:stripe_event]
  which can be later used by the appropriate controller method.

  Stripe docs: https://stripe.com/docs/webhooks/signatures
  """
  @behaviour Plug

  import Plug.Conn

  require Logger
  alias Sanbase.Utils.Config

  def init(opts), do: opts

  def call(conn, _opts), do: verify_stripe_request(conn)

  defp verify_stripe_request(conn) do
    case conn.path_info do
      ["stripe_webhook"] ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        do_verify(conn, body)

      _ ->
        conn
    end
  end

  defp do_verify(conn, body) do
    secret = webhook_secret()

    with {:header, [signature]} <- {:header, get_req_header(conn, "stripe-signature")},
         {:secret, true} <- {:secret, is_binary(secret) and byte_size(secret) > 0},
         {:ok, %Stripe.Event{}} <-
           Sanbase.StripeApi.Webhook.construct_event(body, signature, secret) do
      conn
      |> assign(:stripe_event, Jason.decode!(body))
    else
      # Not a request from Stripe: anyone can call the endpoint
      {:header, _} ->
        Logger.warning("Error verifying stripe event reason: missing stripe-signature header")
        halt_with_bad_request(conn)

      # Every Stripe event is rejected until the secret is configured
      {:secret, _} ->
        Logger.error("Error verifying stripe event reason: webhook secret is not configured")

        Sentry.capture_message("Stripe webhook secret is not configured",
          level: :error,
          fingerprint: ["stripe_webhook", "secret_missing"]
        )

        halt_with_bad_request(conn)

      # Either the configured secret is not the one Stripe signs with, and every
      # event is rejected, or someone forged the signature
      {:error, error} ->
        Logger.error("Error verifying stripe event reason: #{error}")

        Sentry.capture_message("Stripe webhook signature is not valid",
          level: :error,
          fingerprint: ["stripe_webhook", "signature_invalid"],
          extra: %{reason: to_string(error)}
        )

        halt_with_bad_request(conn)
    end
  end

  defp halt_with_bad_request(conn) do
    conn
    |> send_resp(:bad_request, "Request signature not verified")
    |> halt()
  end

  defp webhook_secret(), do: Config.module_get(__MODULE__, :webhook_secret)
end

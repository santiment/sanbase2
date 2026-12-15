defmodule SanbaseWeb.StripeController do
  use SanbaseWeb, :controller

  require Logger

  alias Sanbase.Accounts.Deletion
  alias Sanbase.Billing.StripeEvent

  def webhook(conn, _params) do
    stripe_event = conn.assigns[:stripe_event]
    Logger.info("Stripe event received: type=#{stripe_event["type"]} id=#{stripe_event["id"]}")

    # Deleting a customer makes Stripe send events about them. Once the account is
    # deleted there is nothing to process, and storing one would bring its data back.
    if Deletion.erased_stripe_event?(stripe_event),
      do: success_response(conn),
      else: process_event(conn, stripe_event)
  end

  defp process_event(conn, stripe_event) do
    case StripeEvent.by_id(stripe_event["id"]) do
      nil ->
        case StripeEvent.create(stripe_event) do
          {:ok, _} ->
            # spawn a separate process to handle the event and return immediately
            StripeEvent.handle_event_async(stripe_event)
            success_response(conn)

          {:error, changeset} ->
            # Stripe retries the event, but until one attempt is stored it is not processed
            errors = Sanbase.Utils.ErrorHandling.changeset_errors(changeset)
            Logger.error("Failed to store Stripe event #{stripe_event["id"]}: #{inspect(errors)}")

            Sentry.capture_message("Failed to store Stripe webhook event",
              level: :error,
              fingerprint: ["stripe_webhook", "store_failed"],
              tags: %{stripe_event_type: stripe_event["type"]},
              extra: %{stripe_event_id: stripe_event["id"], errors: inspect(errors)}
            )

            error_response(conn)
        end

      # duplicate event - return 200
      _ ->
        success_response(conn)
    end
  end

  defp success_response(conn) do
    conn
    |> resp(200, "OK")
    |> send_resp()
  end

  defp error_response(conn) do
    conn
    |> resp(500, "Error")
    |> send_resp()
  end
end

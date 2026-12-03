defmodule Sanbase.Billing.StripeEvent do
  @moduledoc """
  Module for persisting and handling Stripe webhook events.

  Events are persisted for 3 reasons:
  1. Help making event processing idempotent by not processing already processed events
  (https://stripe.com/docs/webhooks/best-practices#duplicate-events)
  2. Replay event if something happens.
  3. Have a log of received events - that will help for fixing bugs.
  """
  use Ecto.Schema

  import Ecto.Changeset
  import Sanbase.Billing.EventEmitter, only: [emit_event: 3]

  alias Sanbase.Repo
  alias Sanbase.Accounts.User
  alias Sanbase.Billing.{Subscription, Plan}
  alias Sanbase.Billing.Plan.Bundle.ItemSync
  alias Sanbase.StripeApi

  require Logger

  @primary_key false
  schema "stripe_events" do
    field(:event_id, :string, primary_key: true)
    field(:type, :string)
    field(:payload, :map)
    field(:is_processed, :boolean, default: false)

    timestamps()
  end

  def changeset(%__MODULE__{} = stripe_event, attrs \\ %{}) do
    stripe_event
    |> cast(attrs, [:event_id, :type, :payload, :is_processed])
    |> validate_required([:event_id, :type, :payload, :is_processed])
  end

  def by_id(event_id) do
    Repo.get(__MODULE__, event_id)
  end

  @doc """
  Log event details with initial status `is_processed: false`
  """
  def create(%{"id" => id, "type" => type} = stripe_event) do
    %__MODULE__{}
    |> changeset(%{event_id: id, type: type, payload: stripe_event})
    |> Repo.insert()
  end

  def update(id, params) do
    by_id(id)
    |> changeset(params)
    |> Repo.update()
  end

  @doc """
  Handle different types of events asyncroniously.

  Every event type has different logic for handling.
  After handling is done - updating the event in processed status.
  """
  def handle_event_async(stripe_event) do
    Task.Supervisor.async_nolink(Sanbase.TaskSupervisor, fn ->
      handle_event(stripe_event)
    end)
  end

  defp to_event_type("invoice.payment_succeeded"), do: :payment_success
  defp to_event_type("invoice.payment_failed"), do: :payment_fail
  defp to_event_type("charge.failed"), do: :charge_fail
  defp to_event_type("invoice.payment_action_required"), do: :payment_action_required

  defp handle_event(
         %{
           "id" => id,
           "type" => type,
           "data" => %{"object" => %{"subscription" => subscription_id}}
         } = stripe_event
       )
       when type in ["invoice.payment_succeeded", "invoice.payment_failed"] do
    emit_event({:ok, stripe_event}, to_event_type(type), %{})

    case subscription_id do
      # A one-off invoice - there is no subscription to sync
      nil -> update(id, %{is_processed: true})
      _ -> handle_event_common(id, type, subscription_id)
    end
  end

  defp handle_event(%{
         "id" => id,
         "type" => "invoice.upcoming",
         "data" => %{
           "object" => %{
             "subscription" => subscription_id,
             "next_payment_attempt" => charge_date,
             "amount_due" => amount_due
           }
         }
       }) do
    if amount_due > 0 and is_binary(subscription_id) do
      # only active Sanbase subscriptions
      case Subscription.by_stripe_id(subscription_id) do
        %Subscription{status: :active, plan: %{product_id: 2}} = subscription ->
          Sanbase.Accounts.EmailJobs.send_automatic_renewal_email(subscription, charge_date)

        _ ->
          :ok
      end
    end

    update(id, %{is_processed: true})
  end

  defp handle_event(%{"id" => id, "type" => type} = stripe_event)
       when type in ["invoice.payment_action_required", "charge.failed"] do
    emit_event({:ok, stripe_event}, to_event_type(type), %{})

    update(id, %{is_processed: true})
  end

  # skip processing when payment is not connected to subscription
  defp handle_event(%{"id" => id, "type" => type})
       when type in ["invoice.payment_succeeded", "invoice.payment_failed"] do
    update(id, %{is_processed: true})
  end

  defp handle_event(%{
         "id" => id,
         "type" => type,
         "data" => %{"object" => %{"id" => subscription_id}}
       })
       when type in [
              "customer.subscription.updated",
              "customer.subscription.deleted"
            ] do
    handle_event_common(id, type, subscription_id)
  end

  defp handle_event(%{
         "id" => id,
         "type" => "customer.subscription.created",
         "data" => %{"object" => %{"id" => subscription_id}}
       }) do
    handle_subscription_created(
      id,
      "customer.subscription.created",
      subscription_id
    )
  end

  defp handle_event(_), do: :ok

  # A bundle cannot take the legacy path: that reads item[0]'s `plan` and looks it up in
  # `plans`, while a bundle's item prices live only in `bundle_prices`. On stage it left the
  # event `is_processed: false` with "Plan for subscription_id ... does not exist", hence
  # this branch first. The legacy clause below is unchanged.
  defp handle_subscription_created(id, type, subscription_id) do
    case StripeApi.retrieve_subscription(subscription_id) do
      {:ok, stripe_sub} ->
        if ItemSync.bundle_stripe_subscription?(stripe_sub) do
          handle_bundle_subscription_created(id, type, subscription_id, stripe_sub)
        else
          handle_legacy_subscription_created(id, type, subscription_id, stripe_sub)
        end

      {:error, reason} ->
        Logger.error("Error handling #{type} event. Reason: #{inspect(reason)}")
        report_unprocessed(id, type, subscription_id, "retrieve_failed", reason)
        {:error, reason}
    end
  end

  defp handle_legacy_subscription_created(id, type, subscription_id, stripe_sub) do
    with {_, {:ok, %User{} = user}} <- {:user?, User.by_stripe_customer_id(stripe_sub.customer)},
         stripe_plan_id <- stripe_sub.items.data |> hd() |> Map.get(:plan) |> Map.get(:id),
         {_, %Plan{} = plan} <- {:plan?, Plan.by_stripe_id(stripe_plan_id)},
         {:ok, _sub} <- Subscription.create_subscription_db(stripe_sub, user, plan) do
      update(id, %{is_processed: true})
    else
      {:user?, _} ->
        error_msg = "Customer for subscription_id #{subscription_id} does not exist"
        Logger.error(error_msg)
        report_unprocessed(id, type, subscription_id, "customer_missing", error_msg)
        {:error, error_msg}

      {:plan?, _} ->
        error_msg = "Plan for subscription_id #{subscription_id} does not exist"
        Logger.error(error_msg)
        report_unprocessed(id, type, subscription_id, "plan_missing", error_msg)
        {:error, error_msg}

      {:error, reason} ->
        Logger.error("Error handling #{type} event. Reason: #{inspect(reason)}")
        report_unprocessed(id, type, subscription_id, "store_failed", reason)
        {:error, reason}
    end
  end

  # Normally the row already exists, created by `Bundle.Lifecycle.subscribe/2` before
  # Stripe's event arrived. `ItemSync` decides between reconciling it and adopting a
  # subscription assembled outside our flow, refusing to adopt one whose item prices are
  # not all in the bundle catalog.
  defp handle_bundle_subscription_created(id, type, subscription_id, stripe_sub) do
    case ItemSync.sync_created(stripe_sub) do
      {:ok, _result} ->
        update(id, %{is_processed: true})

      {:error, :customer_not_found} ->
        error_msg = "Customer for subscription_id #{subscription_id} does not exist"
        Logger.error(error_msg)
        report_unprocessed(id, type, subscription_id, "customer_missing", error_msg)
        {:error, error_msg}

      {:error, reason} ->
        Logger.error("Error handling #{type} event. Reason: #{inspect(reason)}")
        report_unprocessed(id, type, subscription_id, "bundle_sync_failed", reason)
        {:error, reason}
    end
  end

  defp handle_event_common(id, type, subscription_id) do
    with {:ok, stripe_sub} <- StripeApi.retrieve_subscription(subscription_id),
         {_, %Subscription{} = subscription} <- {:sub?, Subscription.by_stripe_id(stripe_sub.id)},
         {:ok, _subscription} <-
           Subscription.sync_subscription_with_stripe(stripe_sub, subscription),
         :ok <- after_status_sync(type, subscription, stripe_sub) do
      update(id, %{is_processed: true})
    else
      {:sub?, _} ->
        error_msg = "Subscription with stripe_id: #{subscription_id} does not exist"

        Logger.error(error_msg)
        report_unprocessed(id, type, subscription_id, "subscription_missing", error_msg)
        {:error, error_msg}

      {:error, reason} ->
        Logger.error("Error handling #{type} event. Reason: #{inspect(reason)}")
        report_unprocessed(id, type, subscription_id, "sync_failed", reason)
        {:error, reason}
    end
  end

  # The event stays `is_processed: false`. Each of these means our billing data and
  # Stripe disagree, so it is reported. One issue per event type and cause.
  defp report_unprocessed(event_id, type, subscription_id, cause, reason) do
    Sentry.capture_message("Stripe webhook event not processed: #{cause}",
      level: :error,
      fingerprint: ["stripe_webhook_unprocessed", type, cause],
      tags: %{stripe_event_type: type, stripe_subscription_id: subscription_id},
      extra: %{stripe_event_id: event_id, reason: error_reason(reason)}
    )
  end

  defp error_reason(%Ecto.Changeset{} = changeset),
    do: inspect(Sanbase.Utils.ErrorHandling.changeset_errors(changeset))

  defp error_reason(%Stripe.Error{} = error),
    do: "#{error.source} #{error.code}: #{error.message}"

  defp error_reason(reason) when is_binary(reason), do: reason
  defp error_reason(reason), do: inspect(reason, limit: 20, printable_limit: 500)

  # Everything the status sync cannot do itself, for the two event types needing it.
  # `invoice.payment_succeeded`/`payment_failed` also reach `handle_event_common/3` and are
  # left alone - a renewal does not change what was bought. `subscription` is the row as
  # read before the sync, which writes only `plan_id` and the period fields; `fetch_plan_id/2`
  # cannot move a bundle off its marker plan, so the plan branched on here is the same
  # either way.
  defp after_status_sync("customer.subscription.updated", subscription, stripe_sub) do
    if ItemSync.bundle_subscription?(subscription) do
      with {:ok, _result} <- ItemSync.reconcile(subscription, stripe_sub), do: :ok
    else
      :ok
    end
  end

  # The items and the entitlement stay: the status already denies access, and support
  # answers "what did I pay for" from these rows. Only the quota row is recomputed - it
  # caches resolved numbers that would keep granting a canceled bundle's allowance.
  defp after_status_sync("customer.subscription.deleted", subscription, _stripe_sub) do
    if ItemSync.bundle_subscription?(subscription) do
      ItemSync.refresh_quota(subscription)
    else
      :ok
    end
  end

  defp after_status_sync(_type, _subscription, _stripe_sub), do: :ok
end

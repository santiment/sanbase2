defmodule Sanbase.EventBus.BillingEventSubscriber do
  use GenServer

  alias Sanbase.{Accounts, ApiCallLimit}
  alias Sanbase.Billing.Subscription
  alias Sanbase.Accounts.EmailJobs

  require Logger

  def topics(), do: ["billing_events"]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  def init(opts), do: {:ok, opts}

  def process({_topic, _id} = event_shadow) do
    GenServer.cast(__MODULE__, event_shadow)
  end

  def handle_cast({_topic, _id} = event_shadow, state) do
    event = EventBus.fetch_event(event_shadow)
    event_type = event.data.event_type

    handle_event(event_type, event, event_shadow)
    {:noreply, state}
  end

  @subscription_events [
    :create_subscription,
    :update_subscription,
    :cancel_subscription_immediately,
    :cancel_subscription_at_period_end,
    :renew_subscription
  ]

  @payment_events [:payment_success, :payment_fail, :charge_fail, :payment_action_required]

  @handler_types [
    :update_api_call_limit_table,
    :send_discord_notification,
    :unfreeze_user_frozen_alerts,
    :sanbase_pro_started,
    :api_business_onboarding_email
  ]

  @doc false
  defp handle_event(event_type, event, event_shadow) do
    Enum.each(@handler_types, fn type ->
      try do
        do_handle(type, event_type, event)
      rescue
        e ->
          Logger.error("Raised #{Exception.message(e)} while handling #{event_type}")

          # A raise here means the handler's work is lost: for example the API call
          # limits no longer follow the subscription. Nothing retries it.
          Sentry.capture_exception(e,
            stacktrace: __STACKTRACE__,
            fingerprint: ["billing_event_handler_raised", to_string(type)],
            tags: %{billing_event_type: to_string(event_type)},
            extra: %{
              user_id: Map.get(event.data, :user_id),
              subscription_id: Map.get(event.data, :subscription_id)
            }
          )
      end
    end)

    EventBus.mark_as_completed({__MODULE__, event_shadow})
  end

  defp do_handle(:update_api_call_limit_table, event_type, event)
       when event_type in @subscription_events do
    event.data.user_id
    |> Accounts.get_user()
    |> case do
      {:ok, user} ->
        ApiCallLimit.update_user_plan(user)

      _ ->
        :ok
    end
  end

  defp do_handle(:sanbase_pro_started, event_type, event)
       when event_type == :create_subscription do
    subscription = Sanbase.Billing.Subscription.by_id(event.data.subscription_id)

    # Auto-subscribe to metric updates only on the user's first subscription and
    # only if the user has not explicitly opted out. Users who opted out before
    # this was tracked are protected by the first subscription check.
    if first_subscription?(subscription.user_id) and
         not metric_updates_opted_out?(subscription.user_id) do
      toggle_settings(subscription.user_id, %{
        is_subscribed_metric_updates: true
      })
    end

    cond do
      Subscription.trialing_sanbase_pro?(subscription) ->
        EmailJobs.send_trial_started_email(subscription)
        EmailJobs.schedule_trial_will_end_email(subscription)

        :ok

      Subscription.active_sanbase_pro?(subscription) ->
        Sanbase.Accounts.EmailJobs.send_pro_started_email(subscription)

      true ->
        :ok
    end
  end

  defp do_handle(:cancel_subscription_at_period_end, event_type, event)
       when event_type == :cancel_subscription_at_period_end do
    subscription = Sanbase.Billing.Subscription.by_id(event.data.subscription_id)

    toggle_settings(subscription.user_id, %{
      is_subscribed_metric_updates: false
    })
  end

  defp do_handle(:send_discord_notification, event_type, event)
       when event_type in @subscription_events or event_type in @payment_events do
    Sanbase.Billing.DiscordNotification.handle_event(event_type, event)
  end

  defp do_handle(:unfreeze_user_frozen_alerts, event_type, event)
       when event_type in [:create_subscription, :update_subscription, :renew_subscription] do
    case Sanbase.Billing.Subscription.user_has_sanbase_pro_access?(event.data.user_id) do
      true ->
        Logger.info(
          "[BillingEventSubscriber] Unfreezing alerts for user with id #{event.data.user_id}"
        )

        :ok = Sanbase.Alert.UserTrigger.unfreeze_user_frozen_alerts(event.data.user_id)

      false ->
        :ok
    end
  end

  defp do_handle(:api_business_onboarding_email, event_type, event)
       when event_type in [:create_subscription, :update_subscription] do
    changeset =
      Sanbase.Email.ApiBusinessOnboardingWorker.new(%{
        subscription_id: event.data.subscription_id
      })

    case Sanbase.Utils.ObanInstance.insert(changeset) do
      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "[BillingEventSubscriber] Failed to enqueue API business onboarding job " <>
            "for subscription #{inspect(event.data.subscription_id)}: #{inspect(reason)}"
        )

        :ok
    end
  end

  defp do_handle(_type, _event_type, _event) do
    :ok
  end

  defp first_subscription?(user_id) do
    import Ecto.Query, only: [from: 2]

    from(s in Subscription, where: s.user_id == ^user_id, select: count(s.id))
    |> Sanbase.Repo.one()
    |> Kernel.==(1)
  end

  defp metric_updates_opted_out?(user_id) do
    case Sanbase.Accounts.get_user(user_id) do
      {:ok, user} ->
        settings = Sanbase.Accounts.UserSettings.settings_for(user, force: true)
        not is_nil(settings.metric_updates_opted_out_at)

      _ ->
        false
    end
  end

  # Billing changes are not explicit user choices, so they must not be recorded
  # as a metric updates opt-out (or opt-in).
  defp toggle_settings(user_id, settings) do
    Sanbase.Accounts.get_user(user_id)
    |> case do
      {:ok, user} ->
        Sanbase.Accounts.UserSettings.update_settings(user, settings, explicit: false)

      _ ->
        :ok
    end
  end
end

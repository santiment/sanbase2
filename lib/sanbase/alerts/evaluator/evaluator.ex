defmodule Sanbase.Alert.Evaluator do
  @moduledoc ~s"""
  A module that takes a list of triggers and returns the ones that are triggered.

  The evaluation can be executed or the values can be taken from a cache. Taking
  data from the cache respects the last triggered datetimes, the cooldown value and
  all relevat trigger settings. Some of the fields such as the distribution channel
  (email or telegram), name and description of the alert, etc. are ignored
  """

  alias Sanbase.Cache
  alias Sanbase.Alert.UserTrigger
  alias Sanbase.Alert.Trigger

  require Logger

  @doc ~s"""
  Takes a list of triggers and returns its a list of those triggers that are
  triggered at the current time and the user should be notified about.
  """
  @spec run(list(), String.t() | nil) :: list()
  def run(user_triggers, type \\ nil)

  def run([], _), do: []

  def run(user_triggers, type) do
    user_triggers
    |> Sanbase.Parallel.map(
      &evaluate/1,
      ordered: false,
      max_concurrency: 8,
      timeout: 90_000,
      on_timeout: :kill_task
    )
    |> filter_triggered(type)
    |> populate_payload()
  end

  defp evaluate(%UserTrigger{trigger: trigger} = user_trigger) do
    case Vex.validate(trigger.settings) do
      {:ok, _} ->
        do_evaluate(user_trigger)

      {:error, [{:error, _field, _, error_msg}]} ->
        # Do not evaluate invalid triggers but directly disactivate them
        Logger.info("Auto disable alert with id #{user_trigger.id}. Reason: #{error_msg}")
        _ = UserTrigger.update_is_active(user_trigger.id, user_trigger.user_id, false)

        user_trigger
        |> put_in(
          [Access.key!(:trigger), Access.key!(:settings), Access.key!(:triggered?)],
          false
        )

      error ->
        Logger.error("Unknown and unexpected error during evaluation: #{inspect(error)}")

        user_trigger
        |> put_in(
          [Access.key!(:trigger), Access.key!(:settings), Access.key!(:triggered?)],
          false
        )
    end
  end

  defp do_evaluate(%UserTrigger{trigger: trigger} = user_trigger) do
    %{cooldown: cooldown, last_triggered: last_triggered} = trigger

    trigger = %{
      trigger
      | settings: UserTrigger.put_owner_user_id(trigger.settings, user_trigger.user_id)
    }

    # Some trigger settings (e.g. EthWallet, Screener) return `:nocache` from
    # `cache_key/1` because their result depends on order-dependent state that
    # can't be keyed. For those we skip the cache entirely. Otherwise the cache
    # key combines the settings-derived key with `last_triggered` + `cooldown`
    # so results are invalidated after a trigger fires.
    result =
      case Trigger.cache_key(trigger) do
        :nocache ->
          Trigger.evaluate(trigger)

        key ->
          # TODO: The result is shared by every trigger with this key, but it is computed
          # with the first one's `owner_user_id`. The key holds the owner only for
          # watchlist targets (`Trigger.cache_key/1`), the one place it is read today.
          # Evaluate with `owner_user_id: nil` when the key does not hold it, so code that
          # starts reading it later cannot compute with one user's id for everyone.
          cache_key = {key, {last_triggered, cooldown}}

          Cache.get_or_store(:alerts_evaluator_cache, cache_key, fn ->
            Trigger.evaluate(trigger)
          end)
      end

    case result do
      {:ok, evaluated_trigger} ->
        fill_user_trigger_from_cached(user_trigger, evaluated_trigger)

      {:error, {:disable_alert, reason}} ->
        Logger.info("Auto disable alert with id #{user_trigger.id}. Reason: #{inspect(reason)}")

        _ = UserTrigger.update_is_active(user_trigger.id, user_trigger.user_id, false)

        user_trigger
        |> put_in(
          [Access.key!(:trigger), Access.key!(:settings), Access.key!(:triggered?)],
          false
        )

      {:error, _} ->
        user_trigger
        |> put_in(
          [Access.key!(:trigger), Access.key!(:settings), Access.key!(:triggered?)],
          false
        )
    end
  end

  defp fill_user_trigger_from_cached(user_trigger, evaluated_trigger) do
    # The cached version could return a different trigger.
    # Take only `template_kv`, `triggered?` and `state` (if exists) from the cache.
    # Each `put` is done by a separete `put_in` invocation
    user_trigger
    |> put_in(
      [Access.key!(:trigger), Access.key!(:settings), Access.key!(:template_kv)],
      evaluated_trigger.settings.template_kv
    )
    |> put_in(
      [Access.key!(:trigger), Access.key!(:settings), Access.key!(:triggered?)],
      evaluated_trigger.settings.triggered?
    )
    |> case do
      %{trigger: %{settings: %{state: _}}} = user_trigger ->
        user_trigger
        |> put_in(
          [Access.key!(:trigger), Access.key!(:settings), Access.key!(:state)],
          evaluated_trigger.settings.state
        )

      user_trigger ->
        user_trigger
    end
  end

  defp filter_triggered(triggers, type) do
    triggers
    |> Enum.filter(fn
      %UserTrigger{trigger: trigger} ->
        Trigger.triggered?(trigger)

      {:exit, :timeout} ->
        Logger.info("A trigger of type #{type} has timed out and has been killed.")
        false

      _ ->
        false
    end)
  end

  defp populate_payload(triggers) do
    triggers
    |> Enum.map(fn %UserTrigger{} = user_trigger ->
      template_kv = user_trigger.trigger.settings.template_kv

      payload =
        Enum.into(template_kv, %{}, fn {identifier, {template, kv}} ->
          try do
            {identifier, Trigger.payload_to_string({template, kv})}
          rescue
            e ->
              Logger.error("""
              Error in populate_payload/1 for alert with id #{user_trigger.id}

              Template: #{inspect(template)}

              KV: #{inspect(kv)}
              """)

              reraise e, __STACKTRACE__
          end
        end)

      user_trigger
      |> put_in(
        [Access.key!(:trigger), Access.key!(:settings), Access.key!(:payload)],
        payload
      )
    end)
  end
end

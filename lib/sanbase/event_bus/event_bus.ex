defmodule Sanbase.EventBus do
  @moduledoc """
  The Event Bus is a mechanism that allows different components to communicate
  with each other without knowing about eachother.

  The Event Bus allows to decouple the creation of an event from the processing
  of that same event. A component sends events to the Event Bus without knowing
  what component will process these event or how many components will process
  the event. The components processing the events do not know and do not need to
  know who emitted the event.

  The event bus implementation lends itself into separating into two main
  component types - emitter and subscriber. The emitter sends event to topics
  and the subscriber listens on some or all topics and processes the messages.

  An emitter is every module that invokes the Sanbase.EventBus.notify/1 function.
  In order to emit an event, all a module needs is to know a valid topic name
  and valid event structure. The valid event structure are those that are
  recognized by the Sanbase.EventValidation.valid?/1 function.

  The subscribers should subscribe to a list of topics by invoking the
  EventBus.subscribe.subscribe/1 function like this:
  EventBus.subscribe({Sanbase.EventBus.KafkaExporterSubscriber, [".*"]}). The
  subscribers should implement a process/1 function that accepts an event_shadow
  and processes the event. Most often the subscriber is a GenServer and the
  process/1 function just casts the event shadow so it is processed asynchronously.
  """

  use EventBus.EventSource

  require Application

  defmodule InvalidEventError do
    defexception [:message]
  end

  @topics [
    :alert_events,
    :billing_events,
    :comment_topic,
    :insight_events,
    :invalid_events,
    :user_events,
    :watchlist_events,
    :metric_registry_events,
    :metric_tag_events,
    :vote_events
  ]

  @subscribers [
    __MODULE__.KafkaExporterSubscriber,
    __MODULE__.UserEventsSubscriber,
    __MODULE__.BillingEventSubscriber,
    __MODULE__.MetricRegistrySubscriber,
    __MODULE__.NotificationsSubscriber,
    __MODULE__.AppNotificationsSubscriber
  ]

  @extra_subscribers Application.compile_env(
                       :sanbase,
                       [Sanbase.EventBus, :extra_subscribers],
                       []
                     )

  @disabled_subscribers Application.compile_env(
                          :sanbase,
                          [Sanbase.EventBus, :disabled_subscribers],
                          []
                        )

  # Add the extra to the main @subscribers so they can be started at launch.
  # All subscribers are started at launch, but the disabled ones are not
  # registered
  @subscribers @subscribers ++ @extra_subscribers

  @register_at_start_subscribers @subscribers -- @disabled_subscribers

  def children(), do: @subscribers

  def subscribe_subscriber(subscriber) do
    EventBus.subscribe({subscriber, subscriber.topics()})
  end

  def unsubscribe_subscriber(subscriber) do
    EventBus.unsubscribe(subscriber)
  end

  def init() do
    for topic <- @topics, do: EventBus.register_topic(topic)

    for subscriber <- @register_at_start_subscribers,
        do: EventBus.subscribe({subscriber, subscriber.topics()})
  end

  def notify(params) do
    # In case the event is not valid, in prod this will rewrite the params so
    # the event is emitted in a special invalid_events topic. In dev/test the
    # behavior is to raise so errors are catched straight away. Invalid events
    # should not be emitted at all but they can slip in without good testing
    # and in this case prod should not break
    params =
      case Sanbase.EventBus.EventValidation.valid?(params.data) do
        true ->
          params

        false ->
          handle_invalid_event(params)
      end

    params =
      params
      |> Map.merge(%{
        id: Map.get(params, :id, UUID.uuid4()),
        topic: Map.fetch!(params, :topic),
        transaction_id: Map.get(params, :transaction_id),
        error_topic: Map.fetch!(params, :topic)
      })

    track_emitted(params)

    EventSource.notify params do
      Map.fetch!(params, :data)
    end
  end

  case Application.compile_env(:sanbase, :env) do
    :test ->
      @emitted_key {__MODULE__, :emitted}

      # The events this process emitted, for await_emitted/1
      defp track_emitted(%{topic: topic, id: id}) do
        Process.put(@emitted_key, [{topic, id} | Process.get(@emitted_key, [])])
      end

      @doc false
      # Test build: wait until every subscriber has handled the events this process
      # emitted, for at most `timeout_ms`. Sanbase.EventBus.EventEmitter calls it
      # after emitting, so a test does not end (and take its sandbox connection
      # with it) while subscribers still work on its events, and does not wait for
      # other tests' events either.
      def await_emitted(timeout_ms \\ 500) do
        case Process.delete(@emitted_key) do
          nil ->
            :ok

          emitted ->
            # notify/1 casts to EventBus's notification manager, which creates each
            # event's watcher entry; once it has handled the casts the entries exist
            _ = :sys.get_state(EventBus.Manager.Notification)
            deadline = System.monotonic_time(:millisecond) + timeout_ms
            Enum.each(emitted, fn {topic, id} -> await_watcher_gone(topic, id, deadline) end)
        end
      end

      # EventBus deletes an event's watcher entry once every subscriber has marked
      # it completed or skipped
      defp await_watcher_gone(topic, id, deadline) do
        table = :"eb_ew_#{topic}"

        cond do
          :ets.whereis(table) == :undefined or not :ets.member(table, id) ->
            :ok

          System.monotonic_time(:millisecond) >= deadline ->
            :ok

          true ->
            Process.sleep(1)
            await_watcher_gone(topic, id, deadline)
        end
      end

    _ ->
      defp track_emitted(_params), do: :ok
  end

  @doc ~s"""
  Invoke this function from the subscriber module instead of direclty handling the event.
  The handle_fun/0 is the function that does the actual handling of the event.
  The purpose of this function is to wrap the actual handling in logic that decides
  if the handler should be called, or skipped and direclty marked as completed.

  In cases where the skip is required is when we distribute the same event to each node
  in the cluster. In some cases the event need to be handled on all the other nodes
  just by one of the subscribers, not all, as this can lead to duplicated notifications send,
  duplicated records in kafka, etc.

  To mark that the event needs to be processed by only some of the subscribers, emit the event
  in the following way

    Registry.EventEmitter.emit_event({:ok, maybe_struct}, :update_metric_registry, %{
      __only_process_by__: [Sanbase.EventBus.MetricRegistrySubscriber]
    })

  To mark that the event needs to not be processed by some of the subscribers, emit the event
  in the following way.

    Registry.EventEmitter.emit_event({:ok, maybe_struct}, :update_metric_registry, %{
      __skip_process_by__: [Sanbase.EventBus.MetricRegistrySubscriber]
    })

  Note that in order for this to work, the emitter must propagate the args, usually by building some
  event map from the arguments and then piping it into `|>Map.merge(args)`
  """
  @spec handle_event(module(), map(), map(), state, (-> state)) :: state when state: any()
  def handle_event(module, event, event_shadow, state, handle_fun)
      when is_function(handle_fun, 0) do
    case event do
      %{data: %{__skip_process_by__: _, __only_process_by__: _}} ->
        raise(
          ArgumentError,
          "Cannot have both __skip_process_by__ and __only_process_by__ in event emitting"
        )

      %{data: %{__skip_process_by__: list}} ->
        if module in list do
          # Skip if the module is in the list
          EventBus.mark_as_completed({module, event_shadow})

          state
        else
          handle_fun.()
        end

      %{data: %{__only_process_by__: list}} ->
        if module in list do
          # Process only if the module is in the list
          handle_fun.()
        else
          EventBus.mark_as_completed({module, event_shadow})
          state
        end

      _ ->
        # If no special condition is present, process the event in all cases
        handle_fun.()
    end
  end

  case Application.compile_env(:sanbase, :env) do
    :prod ->
      defp handle_invalid_event(params) do
        # Replace the topic with the invalid events topic so the other topics
        # always contain valid events. Also put the original topic in the data
        params
        |> put_in([:data, :original_topic], params.topic)
        |> Map.put(:topic, :invalid_events)
      end

    _ ->
      defp handle_invalid_event(params) do
        raise(
          InvalidEventError,
          message: "Invalid event submitted: #{inspect(params)}"
        )
      end
  end

  def drain_topics(topics, try_for_ms \\ 5000) do
    # Drain the topics by checking the events in the ETS table.
    # When they become [], consider the table drained.
    # Invoke this only from async: false tests!
    Enum.each(topics, fn
      ".*" ->
        drain_topics(@topics, try_for_ms)

      topic ->
        ets_table = String.to_existing_atom("eb_ew_#{topic}")

        do_drain_ets_table_until(
          ets_table,
          DateTime.add(DateTime.utc_now(), try_for_ms, :millisecond)
        )
    end)
  end

  defp do_drain_ets_table_until(ets_table, until) when is_struct(until, DateTime) do
    if DateTime.before?(until, DateTime.utc_now()) do
      :ok
    else
      case :ets.tab2list(ets_table) do
        [] ->
          :ok

        _events ->
          Process.sleep(100)
          do_drain_ets_table_until(ets_table, until)
      end
    end
  end
end

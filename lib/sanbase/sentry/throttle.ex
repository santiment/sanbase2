defmodule Sanbase.Sentry.Throttle do
  @moduledoc ~s"""
  Limit how many events of the same kind this node sends to Sentry.

  Sentry's spike protection limits the whole project. A single failure that
  repeats thousands of times an hour can fill that limit, and events of every
  other issue are then dropped too. This module keeps each kind of event within
  a small budget per node, so one issue cannot crowd out the others while it
  still keeps showing up in Sentry.

  Every kind of event (see `group_key/1`) gets, per node:
  - the first `burst` events of each hour, then
  - one event per `interval` seconds for the rest of that hour.

  With the defaults (10 per hour, then one per 5 minutes) an issue sends at most
  22 events per hour per node.

  The events that are dropped are counted. The next event of the same kind that
  is sent carries that count in its `suppressed_count` extra and a
  `throttled: true` tag, so the real rate can still be read in Sentry. Only the
  drops of the current and the previous hour are counted: if no event of that
  kind is sent for longer, the older count is discarded.

  The counters live in an ETS table owned by this process. The counter updates
  are atomic, but concurrent events can make the budget a little loose; it is a
  safeguard, not an exact limit. If the table does not exist the event is
  allowed.
  """

  use GenServer

  @table :sanbase_sentry_throttle
  @default_burst 10
  @default_interval_seconds 300
  @sweep_interval_ms :timer.minutes(5)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(_opts) do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [
        :named_table,
        :public,
        :set,
        read_concurrency: true,
        write_concurrency: true
      ])
    end

    schedule_sweep()
    {:ok, %{}}
  end

  @impl true
  def handle_info(:sweep, state) do
    sweep(System.system_time(:second))
    schedule_sweep()
    {:noreply, state}
  end

  @doc ~s"""
  Decide whether an event of the given kind should be sent.

  Returns `{:allow, suppressed_count}`, where `suppressed_count` is how many
  events of the same kind were dropped since the last one that was sent, or
  `:drop`.
  """
  @spec check(term(), integer()) :: {:allow, non_neg_integer()} | :drop
  def check(key, now \\ System.system_time(:second)) do
    if :ets.whereis(@table) == :undefined do
      {:allow, 0}
    else
      do_check(key, now)
    end
  end

  @doc ~s"""
  Return the key that groups events of the same kind.

  - An exception is grouped by its type and the last two frames of our own code
    (the modules in Sentry's `:in_app_module_allow_list`). Without such frames,
    by its type and its message with ids and numbers removed.
  - Any other event is grouped by its message with ids and numbers removed.
    Long messages are kept whole and hashed, so the key stays small.
  - An event with an explicit fingerprint is grouped by it. If the fingerprint
    also contains `"{{ default }}"`, as the Oban integration sets it
    (`[worker, "{{ default }}"]`), the key above is added to it, so the
    different errors of one worker keep separate budgets.
  """
  @spec group_key(Sentry.Event.t()) :: term()
  def group_key(%Sentry.Event{fingerprint: [_ | _] = fingerprint} = event) do
    case Enum.reject(fingerprint, &(&1 == "{{ default }}")) do
      ^fingerprint -> {:fingerprint, fingerprint}
      [] -> default_group_key(event)
      custom -> {:fingerprint, custom, default_group_key(event)}
    end
  end

  def group_key(%Sentry.Event{} = event), do: default_group_key(event)

  @doc false
  def normalize(nil), do: nil

  def normalize(text) when is_binary(text) do
    text
    |> String.replace(~r/#(PID|Reference|Port)<[^>]*>/, "#\\1<>")
    |> String.replace(
      ~r/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/,
      "<uuid>"
    )
    |> String.replace(~r/\b(0x)?[0-9a-fA-F]{12,}\b/, "<hex>")
    |> String.replace(~r/\d+/, "N")
  end

  def normalize(other), do: normalize(inspect(other))

  defp normalized_digest(text) do
    case normalize(text) do
      nil -> nil
      normalized -> :crypto.hash(:sha256, normalized)
    end
  end

  @doc false
  def sweep(now) do
    if :ets.whereis(@table) != :undefined do
      hour = div(now, 3600)
      slot = div(now, interval_seconds())

      :ets.select_delete(@table, [
        {{{:_, :hour, :"$1"}, :_}, [{:<, :"$1", hour - 1}], [true]},
        {{{:_, :suppressed, :"$1"}, :_}, [{:<, :"$1", hour - 1}], [true]},
        {{{:_, :slot, :"$1"}, :_}, [{:<, :"$1", slot - 1}], [true]}
      ])
    end

    :ok
  end

  @doc false
  def reset() do
    if :ets.whereis(@table) != :undefined, do: :ets.delete_all_objects(@table)
    :ok
  end

  defp do_check(key, now) do
    hour = div(now, 3600)
    slot = div(now, interval_seconds())

    # Both counters count every event, so the events of the burst also use up
    # the slot they fall in.
    seen_this_hour = increment({key, :hour, hour})
    seen_this_slot = increment({key, :slot, slot})

    allowed? = seen_this_hour <= burst() or seen_this_slot == 1

    if allowed? do
      {:allow, take_suppressed(key, hour)}
    else
      _ = increment({key, :suppressed, hour})
      :drop
    end
  end

  defp increment(row_key) do
    :ets.update_counter(@table, row_key, 1, {row_key, 0})
  end

  # Count the events dropped in this and the previous hour, and reset the counts.
  defp take_suppressed(key, hour) do
    [hour - 1, hour]
    |> Enum.flat_map(&:ets.take(@table, {key, :suppressed, &1}))
    |> Enum.reduce(0, fn {_row_key, count}, acc -> acc + count end)
  end

  defp default_group_key(%Sentry.Event{exception: [exception | _]}) do
    case in_app_frames(exception) do
      [] -> {:exception, exception.type, normalized_digest(exception.value)}
      frames -> {:exception, exception.type, frames}
    end
  end

  defp default_group_key(%Sentry.Event{message: %Sentry.Interfaces.Message{} = message}) do
    {:message, normalized_digest(message.message || message.formatted)}
  end

  defp default_group_key(%Sentry.Event{} = event), do: {:other, event.level, event.source}

  defp in_app_frames(%Sentry.Interfaces.Exception{
         stacktrace: %Sentry.Interfaces.Stacktrace{frames: frames}
       })
       when is_list(frames) do
    # Sentry orders the frames from the outermost call to the one that raised.
    frames
    |> Enum.filter(& &1.in_app)
    |> Enum.take(-2)
    |> Enum.map(&{&1.module, &1.function, &1.filename, &1.lineno})
  end

  defp in_app_frames(_exception), do: []

  defp burst(), do: config(:burst, @default_burst)
  defp interval_seconds(), do: config(:interval_seconds, @default_interval_seconds)

  defp config(key, default) do
    Application.get_env(:sanbase, __MODULE__, []) |> Keyword.get(key, default)
  end

  defp schedule_sweep(), do: Process.send_after(self(), :sweep, @sweep_interval_ms)
end

defmodule Sanbase.Sentry.BeforeSend do
  @moduledoc ~s"""
  The `:before_send` callback of the Sentry client.

  Every event, including the crash reports of `Sentry.LoggerHandler`, goes
  through `before_send/1`, which:

  1. Removes email addresses and Stripe customer ids from the event text.
     Crash reports contain the inspected arguments of the crashed process,
     which can include user structs.
  2. Drops the event if too many events of the same kind were sent recently.
     See `Sanbase.Sentry.Throttle`.

  Anything that is not a `Sentry.Event` (e.g. a transaction) is returned
  unchanged. If processing the event raises, the scrubbed or the original
  event is sent rather than lost.
  """

  require Logger

  alias Sanbase.Sentry.Throttle

  @email_regex ~r/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/
  @stripe_customer_regex ~r/\bcus_[A-Za-z0-9]+\b/

  @spec before_send(Sentry.Event.t() | term()) :: Sentry.Event.t() | term() | false
  def before_send(%Sentry.Event{} = event) do
    event = safe_scrub(event)

    try do
      throttle(event)
    rescue
      e ->
        Logger.warning("[Sentry.BeforeSend] Throttling failed: #{Exception.message(e)}")
        event
    end
  end

  def before_send(other), do: other

  @doc false
  def scrub(%Sentry.Event{} = event) do
    %{
      event
      | message: scrub_message(event.message),
        exception: Enum.map(event.exception || [], &scrub_exception/1),
        extra: scrub_term(event.extra),
        breadcrumbs: Enum.map(event.breadcrumbs || [], &scrub_breadcrumb/1)
    }
  end

  @doc false
  def scrub_string(text) when is_binary(text) do
    text
    |> String.replace(@email_regex, "[email]")
    |> String.replace(@stripe_customer_regex, "cus_[filtered]")
  end

  def scrub_string(other), do: other

  defp safe_scrub(event) do
    scrub(event)
  rescue
    e ->
      Logger.warning("[Sentry.BeforeSend] Scrubbing failed: #{Exception.message(e)}")
      event
  end

  defp throttle(event) do
    case Throttle.check(Throttle.group_key(event)) do
      {:allow, 0} ->
        event

      {:allow, suppressed} ->
        %{
          event
          | tags: Map.put(event.tags || %{}, :throttled, "true"),
            extra: Map.put(event.extra || %{}, :suppressed_count, suppressed)
        }

      :drop ->
        false
    end
  end

  defp scrub_message(%Sentry.Interfaces.Message{} = message) do
    %{
      message
      | message: scrub_string(message.message),
        formatted: scrub_string(message.formatted),
        params: scrub_term(message.params)
    }
  end

  defp scrub_message(other), do: other

  defp scrub_exception(%Sentry.Interfaces.Exception{} = exception),
    do: %{exception | value: scrub_string(exception.value)}

  defp scrub_exception(other), do: other

  defp scrub_breadcrumb(%Sentry.Interfaces.Breadcrumb{} = breadcrumb),
    do: %{breadcrumb | message: scrub_string(breadcrumb.message)}

  defp scrub_breadcrumb(other), do: other

  defp scrub_term(text) when is_binary(text), do: scrub_string(text)
  defp scrub_term(list) when is_list(list), do: Enum.map(list, &scrub_term/1)

  defp scrub_term(%{__struct__: _} = struct), do: struct

  defp scrub_term(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {key, scrub_term(value)} end)

  defp scrub_term(other), do: other
end

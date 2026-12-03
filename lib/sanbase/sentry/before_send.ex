defmodule Sanbase.Sentry.BeforeSend do
  @moduledoc ~s"""
  The `:before_send` callback of the Sentry client.

  Every event, including the crash reports of `Sentry.LoggerHandler`, goes
  through `before_send/1`, which:

  1. Removes email addresses and Stripe customer ids from the event: the
     message, the exceptions, the arguments in the stacktrace frames (`vars`),
     the threads, `extra`, `request`, `user`, `tags`, `contexts` and the
     breadcrumbs. Crash reports contain the inspected arguments and state of
     the crashed process, which can include user structs.
  2. Drops the event if too many events of the same kind were sent recently.
     See `Sanbase.Sentry.Throttle`.

  Anything that is not a `Sentry.Event` (e.g. a transaction) is returned
  unchanged. If scrubbing raises, the event is dropped (and a warning logged)
  rather than sent unscrubbed. If throttling raises, the scrubbed event is sent.
  """

  require Logger

  alias Sanbase.Sentry.Throttle

  @email_regex ~r/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/
  @stripe_customer_regex ~r/\bcus_[A-Za-z0-9]+\b/

  @spec before_send(Sentry.Event.t() | term()) :: Sentry.Event.t() | term() | false
  def before_send(event), do: before_send(event, System.system_time(:second))

  @doc false
  def before_send(%Sentry.Event{} = event, now) do
    case safe_scrub(event) do
      %Sentry.Event{} = event -> safe_throttle(event, now)
      false -> false
    end
  end

  def before_send(other, _now), do: other

  @doc false
  def scrub(%Sentry.Event{} = event) do
    %{
      event
      | message: scrub_message(event.message),
        exception: Enum.map(event.exception || [], &scrub_exception/1),
        threads: scrub_threads(event.threads),
        extra: scrub_term(event.extra),
        request: scrub_request(event.request),
        user: scrub_term(event.user),
        tags: scrub_term(event.tags),
        contexts: scrub_term(event.contexts),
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

  # Fail closed: an event that cannot be scrubbed may hold personal data.
  defp safe_scrub(event) do
    scrub(event)
  rescue
    e ->
      Logger.warning(
        "[Sentry.BeforeSend] Scrubbing failed, the event is dropped: #{Exception.message(e)}"
      )

      false
  end

  defp safe_throttle(event, now) do
    throttle(event, now)
  rescue
    e ->
      Logger.warning("[Sentry.BeforeSend] Throttling failed: #{Exception.message(e)}")
      event
  end

  defp throttle(event, now) do
    case Throttle.check(Throttle.group_key(event), now) do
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

  defp scrub_exception(%Sentry.Interfaces.Exception{} = exception) do
    %{
      exception
      | value: scrub_string(exception.value),
        stacktrace: scrub_stacktrace(exception.stacktrace)
    }
  end

  defp scrub_exception(other), do: other

  defp scrub_threads(threads) when is_list(threads) do
    Enum.map(threads, fn
      %Sentry.Interfaces.Thread{} = thread ->
        %{thread | stacktrace: scrub_stacktrace(thread.stacktrace)}

      other ->
        other
    end)
  end

  defp scrub_threads(other), do: other

  # The frame `vars` hold the inspected arguments of the function that raised.
  defp scrub_stacktrace(%Sentry.Interfaces.Stacktrace{frames: frames} = stacktrace)
       when is_list(frames) do
    frames =
      Enum.map(frames, fn
        %Sentry.Interfaces.Stacktrace.Frame{} = frame -> %{frame | vars: scrub_term(frame.vars)}
        other -> other
      end)

    %{stacktrace | frames: frames}
  end

  defp scrub_stacktrace(other), do: other

  defp scrub_request(%Sentry.Interfaces.Request{} = request) do
    %{
      request
      | url: scrub_string(request.url),
        query_string: scrub_term(request.query_string),
        data: scrub_term(request.data),
        cookies: scrub_term(request.cookies),
        headers: scrub_term(request.headers),
        env: scrub_term(request.env)
    }
  end

  defp scrub_request(other), do: other

  defp scrub_breadcrumb(%Sentry.Interfaces.Breadcrumb{} = breadcrumb) do
    %{
      breadcrumb
      | message: scrub_string(breadcrumb.message),
        data: scrub_term(breadcrumb.data)
    }
  end

  defp scrub_breadcrumb(other), do: other

  defp scrub_term(text) when is_binary(text), do: scrub_string(text)

  defp scrub_term(list) when is_list(list) do
    cond do
      # Sentry sends an improper list inspected
      List.improper?(list) -> list |> inspect() |> scrub_string()
      # A list of strings keeps its shape; each string is scrubbed
      Enum.all?(list, &is_binary/1) -> Enum.map(list, &scrub_string/1)
      true -> scrub_list(list)
    end
  end

  # Sentry JSON-encodes a struct if it can, and sends it inspected otherwise.
  # Do the same here, so the fields are scrubbed before they are sent.
  defp scrub_term(%{__struct__: _} = struct) do
    case Jason.encode(struct) do
      {:ok, json} -> json |> Jason.decode!() |> scrub_term()
      {:error, _} -> struct |> inspect() |> scrub_string()
    end
  rescue
    _ -> struct |> inspect() |> scrub_string()
  end

  defp scrub_term(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {key, scrub_term(value)} end)

  # Sentry sends a tuple inspected, so its elements must be scrubbed too.
  # This also covers the values of keyword lists.
  defp scrub_term(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.map(&scrub_term/1) |> List.to_tuple()

  defp scrub_term(other), do: other

  # The crash reports of `Sentry.LoggerHandler` put the inspected GenServer state
  # and last message into `extra` as chardata: nested lists of strings and
  # characters. An email can be split between its pieces, so printable chardata
  # is joined into one string before it is scrubbed. Only lists that contain a
  # string are taken for chardata, so a plain list of numbers stays a list.
  defp scrub_list(list) do
    with true <- Enum.any?(list, &is_binary/1),
         {:ok, text} <- chardata_to_string(list) do
      scrub_string(text)
    else
      _ -> Enum.map(list, &scrub_term/1)
    end
  end

  defp chardata_to_string(list) do
    case :unicode.characters_to_binary(list) do
      text when is_binary(text) ->
        if String.printable?(text), do: {:ok, text}, else: :error

      _error_or_incomplete ->
        :error
    end
  rescue
    ArgumentError -> :error
  end
end

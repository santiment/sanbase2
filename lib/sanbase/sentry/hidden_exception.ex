defmodule Sanbase.Sentry.HiddenException do
  @moduledoc ~s"""
  Report an exception raised while serving a user whose activity traces are
  hidden, without their data.

  The message of an exception can hold the values it failed on (a `MatchError`
  holds the term that did not match), and the top frame of a
  `FunctionClauseError` holds the arguments of the call, which Sentry shows as
  frame variables. For these users only the exception type and the stacktrace
  without arguments are sent.
  """

  @spec capture(Exception.t(), Exception.stacktrace(), Keyword.t()) :: :ok
  def capture(exception, stacktrace, opts \\ []) do
    type = inspect(exception.__struct__)

    Sentry.capture_message(
      "#{Keyword.get(opts, :title, "Exception")}: #{type} (details hidden)",
      level: :error,
      stacktrace: strip_args(stacktrace),
      fingerprint: Keyword.get(opts, :fingerprint, ["hidden_exception", type]),
      tags: Keyword.get(opts, :tags, %{}),
      extra: Keyword.get(opts, :extra, %{})
    )

    :ok
  end

  @doc false
  def strip_args(stacktrace) do
    Enum.map(stacktrace, fn
      {module, fun, args, location} when is_list(args) -> {module, fun, length(args), location}
      frame -> frame
    end)
  end
end

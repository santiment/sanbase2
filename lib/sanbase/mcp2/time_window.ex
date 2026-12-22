defmodule Sanbase.MCP2.TimeWindow do
  @moduledoc """
  Parses the `from` and `to` arguments. The window is half-open, `[from, to)`, in UTC.

  There are no defaults: a window the caller did not ask for is a wrong answer that looks
  right.
  """

  alias Sanbase.MCP2.Error

  @formats "Use ISO 8601 in UTC (2026-01-01 or 2026-01-01T00:00:00Z) or utc_now-<duration> (utc_now-30d)."

  @spec parse(String.t() | nil, String.t() | nil) ::
          {:ok, {DateTime.t(), DateTime.t()}} | {:error, Error.t()}
  def parse(from, to) do
    # Whole minutes, as the tools print the window. The printed window can be sent again.
    now = %{DateTime.utc_now(:second) | second: 0}

    with {:ok, from} <- parse_datetime(:from, from, now),
         {:ok, to} <- parse_datetime(:to, to, now) do
      if DateTime.before?(from, to),
        do: {:ok, {from, to}},
        else: invalid("from must be before to, got #{format(from)} and #{format(to)}.")
    end
  end

  @doc """
  ## Examples

      iex> Sanbase.MCP2.TimeWindow.format(~U[2026-01-02 00:00:00Z])
      "2026-01-02"

      iex> Sanbase.MCP2.TimeWindow.format(~U[2026-01-02 10:05:00Z])
      "2026-01-02T10:05Z"
  """
  @spec format(DateTime.t() | NaiveDateTime.t()) :: String.t()
  def format(%{hour: 0, minute: 0, second: 0} = datetime),
    do: Calendar.strftime(datetime, "%Y-%m-%d")

  def format(datetime), do: format_minute(datetime)

  @spec format_minute(DateTime.t() | NaiveDateTime.t()) :: String.t()
  def format_minute(datetime), do: Calendar.strftime(datetime, "%Y-%m-%dT%H:%MZ")

  defp parse_datetime(field, nil, _now), do: invalid("#{field} is required, it has no default.")
  defp parse_datetime(_field, "utc_now", now), do: {:ok, now}

  # One `now` for both ends, so that utc_now-7d..utc_now is exactly 7 days
  defp parse_datetime(field, "utc_now-" <> duration = value, now) do
    if String.match?(duration, ~r/^[1-9]\d{0,5}[mhdwy]$/),
      do: {:ok, DateTime.add(now, -Sanbase.Utils.DateTime.str_to_sec(duration), :second)},
      else: not_a_datetime(field, value)
  end

  defp parse_datetime(field, value, _now) do
    with {:error, _} <- Date.from_iso8601(value),
         {:error, _} <- DateTime.from_iso8601(value),
         {:error, _} <- NaiveDateTime.from_iso8601(value) do
      not_a_datetime(field, value)
    else
      {:ok, %Date{} = date} ->
        {:ok, DateTime.new!(date, ~T[00:00:00])}

      {:ok, %DateTime{} = datetime, _offset} ->
        {:ok, DateTime.truncate(datetime, :second)}

      {:ok, %NaiveDateTime{} = naive} ->
        {:ok, naive |> DateTime.from_naive!("Etc/UTC") |> DateTime.truncate(:second)}
    end
  end

  defp not_a_datetime(field, value), do: invalid("#{field} is not a datetime: #{inspect(value)}.")

  defp invalid(message), do: {:error, Error.permanent(:invalid_argument, message, [@formats])}
end

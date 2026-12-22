defmodule Sanbase.MCP2.Query.Interval do
  @moduledoc """
  The time grid of an interval, the same one the metric adapters use.

  A fixed interval (`5m`, `1h`, `1d`, `7d`) is aligned to the Unix epoch in UTC, so a `7d`
  bucket starts on a Thursday. An alignment function (`toMonday`, `toStartOfMonth`) follows
  the calendar. An interval is never changed or translated.
  """

  alias Sanbase.MCP2.Error
  alias Sanbase.Metric.SqlQuery.Helper

  @functions Helper.supported_interval_functions()
  @day 86_400
  @examples "Examples: 5m, 1h, 4h, 1d, 7d, toMonday, toStartOfMonth."

  @type t :: String.t()

  @spec parse(String.t() | nil) :: {:ok, t()} | {:error, Error.t()}
  def parse(nil), do: invalid("interval is required, it has no default.")
  def parse(interval) when interval in @functions, do: {:ok, interval}

  def parse(interval) do
    cond do
      String.match?(interval, ~r/^[1-9]\d{0,3}[smhd]$/) ->
        {:ok, interval}

      String.match?(interval, ~r/^\d+w$/) ->
        invalid(
          "#{inspect(interval)} is not an interval. Use 7d, or toMonday for calendar weeks."
        )

      String.match?(interval, ~r/^\d+(mo|month|M|y)$/) ->
        invalid("#{inspect(interval)} is not an interval. Use toStartOfMonth or toStartOfYear.")

      true ->
        case Error.closest(interval, @functions, 1) do
          [function] ->
            invalid("#{inspect(interval)} is not an interval, did you mean #{function}?")

          [] ->
            invalid("#{inspect(interval)} is not an interval.")
        end
    end
  end

  defp invalid(message),
    do: {:error, Error.permanent(:invalid_argument, message, [@examples])}

  @spec function?(t()) :: boolean()
  def function?(interval), do: interval in @functions

  @doc "The length of a bucket, approximate for the calendar units."
  @spec seconds(t()) :: pos_integer()
  def seconds(interval), do: Sanbase.Utils.DateTime.str_to_sec(interval)

  @doc "Whether a bucket is one or more whole days, so its start needs no time of the day."
  @spec whole_days?(t()) :: boolean()
  def whole_days?(interval), do: rem(seconds(interval), @day) == 0

  @doc """
  The start of the bucket that has `datetime` in it.

  ## Examples

      iex> Sanbase.MCP2.Query.Interval.bucket_start(~U[2026-11-03 10:20:00Z], "4h")
      ~U[2026-11-03 08:00:00Z]

      iex> Sanbase.MCP2.Query.Interval.bucket_start(~U[2026-11-03 10:20:00Z], "7d")
      ~U[2026-10-29 00:00:00Z]

      iex> Sanbase.MCP2.Query.Interval.bucket_start(~U[2026-11-03 10:20:00Z], "toMonday")
      ~U[2026-11-02 00:00:00Z]

      iex> Sanbase.MCP2.Query.Interval.bucket_start(~U[2026-11-03 10:20:00Z], "toStartOfWeek")
      ~U[2026-11-01 00:00:00Z]

      iex> Sanbase.MCP2.Query.Interval.bucket_start(~U[2026-11-03 10:20:00Z], "toStartOfQuarter")
      ~U[2026-10-01 00:00:00Z]
  """
  @spec bucket_start(DateTime.t(), t()) :: DateTime.t()
  def bucket_start(datetime, "toStartOfHour"), do: floor_to(datetime, 3600)
  def bucket_start(datetime, "toStartOfDay"), do: floor_to(datetime, @day)

  def bucket_start(datetime, function) when function in @functions do
    date = DateTime.to_date(datetime)

    case function do
      "toMonday" -> Date.beginning_of_week(date, :monday)
      "toStartOfWeek" -> Date.beginning_of_week(date, :sunday)
      "toStartOfMonth" -> Date.beginning_of_month(date)
      "toStartOfQuarter" -> %{date | month: 3 * div(date.month - 1, 3) + 1, day: 1}
      "toStartOfYear" -> %{date | month: 1, day: 1}
    end
    |> DateTime.new!(~T[00:00:00])
  end

  def bucket_start(datetime, interval), do: floor_to(datetime, seconds(interval))

  @doc """
  The start of the bucket `count` buckets after the one that starts at `start`.

  ## Examples

      iex> Sanbase.MCP2.Query.Interval.shift(~U[2026-11-01 00:00:00Z], 2, "toStartOfMonth")
      ~U[2027-01-01 00:00:00Z]

      iex> Sanbase.MCP2.Query.Interval.shift(~U[2026-11-01 00:00:00Z], -3, "4h")
      ~U[2026-10-31 12:00:00Z]
  """
  @spec shift(DateTime.t(), integer(), t()) :: DateTime.t()
  def shift(start, count, "toStartOfMonth"), do: shift_months(start, count)
  def shift(start, count, "toStartOfQuarter"), do: shift_months(start, 3 * count)
  def shift(start, count, "toStartOfYear"), do: shift_months(start, 12 * count)
  def shift(start, count, interval), do: DateTime.add(start, count * seconds(interval), :second)

  @doc """
  How many buckets have a part of `[from, to)` in them.

  ## Examples

      iex> Sanbase.MCP2.Query.Interval.count(~U[2026-11-01 00:00:00Z], ~U[2026-11-08 00:00:00Z], "1d")
      7

      iex> Sanbase.MCP2.Query.Interval.count(~U[2026-11-01 10:00:00Z], ~U[2026-11-08 10:00:00Z], "1d")
      8

      iex> Sanbase.MCP2.Query.Interval.count(~U[2025-11-15 00:00:00Z], ~U[2026-02-01 00:00:00Z], "toStartOfMonth")
      3
  """
  @spec count(DateTime.t(), DateTime.t(), t()) :: pos_integer()
  def count(from, to, interval) do
    first = bucket_start(from, interval)
    last = last_bucket(to, interval)

    case interval do
      "toStartOfMonth" -> months(last) - months(first) + 1
      "toStartOfQuarter" -> div(months(last) - months(first), 3) + 1
      "toStartOfYear" -> last.year - first.year + 1
      _ -> div(DateTime.diff(last, first), seconds(interval)) + 1
    end
  end

  @doc "The start of the last bucket before `to`, which is not a part of the window."
  @spec last_bucket(DateTime.t(), t()) :: DateTime.t()
  def last_bucket(to, interval), do: to |> DateTime.add(-1, :second) |> bucket_start(interval)

  @doc "A bucket start as it is printed for this interval."
  @spec format(DateTime.t(), t()) :: String.t()
  def format(datetime, interval) do
    if whole_days?(interval),
      do: Calendar.strftime(datetime, "%Y-%m-%d"),
      else: Sanbase.MCP2.TimeWindow.format_minute(datetime)
  end

  defp floor_to(datetime, seconds) do
    unix = DateTime.to_unix(datetime)
    DateTime.from_unix!(unix - Integer.mod(unix, seconds))
  end

  defp months(datetime), do: datetime.year * 12 + datetime.month - 1

  defp shift_months(start, count) do
    months = months(start) + count
    DateTime.new!(Date.new!(div(months, 12), rem(months, 12) + 1, 1), ~T[00:00:00])
  end
end

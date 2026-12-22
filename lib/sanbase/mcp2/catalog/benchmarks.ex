defmodule Sanbase.MCP2.Catalog.Benchmarks do
  @moduledoc """
  How the daily values of a metric are distributed for an asset, over fixed horizons that
  end on the last UTC Monday. With them a value can be called high or low for that asset.

  They are served on all plans, so they must not give away recent values: the anchor moves
  once a week, the numbers are rounded to 4 significant digits, and there is no current
  value and no date of an extreme. Keep it so when changing this module.
  """

  alias Sanbase.Metric

  @horizons [{"90d", 90}, {"1y", 365}, {"3y", 1095}]
  @max_days 3650
  @min_values 14
  @significant_digits 4
  @cache_ttl_seconds 86_400
  @seconds_in_day 86_400

  @type row :: %{
          horizon: String.t(),
          days: pos_integer(),
          min: float(),
          p10: float(),
          p25: float(),
          median: float(),
          mean: float(),
          p75: float(),
          p90: float(),
          max: float(),
          stddev: float()
        }

  @type result :: %{anchor: Date.t(), capped?: boolean(), rows: [row()]}

  @doc "The start of the current UTC week."
  @spec anchor(Date.t()) :: Date.t()
  def anchor(today \\ Date.utc_today()), do: Date.beginning_of_week(today, :monday)

  @doc """
  The distribution over every horizon the history of the asset covers, and over all of it.
  There are no rows when the history is too short.
  """
  @spec get(String.t(), String.t()) :: {:ok, result()} | {:error, term()}
  def get(metric, slug) do
    anchor = anchor()

    # The anchor is in the key, so a new week starts with new numbers whatever the TTL is
    Sanbase.Cache.get_or_store(
      {{__MODULE__, metric, slug, anchor}, @cache_ttl_seconds},
      fn -> compute(metric, slug, anchor) end
    )
  end

  defp compute(metric, slug, anchor) do
    to = DateTime.new!(anchor, ~T[00:00:00])
    from = DateTime.add(to, -@max_days, :day)
    selector = %{slug: slug}

    with {:ok, first_datetime} <- Metric.first_datetime(metric, selector, []),
         {:ok, data} <-
           Metric.timeseries_data(metric, selector, latest(first_datetime, from), to, "1d", []) do
      {:ok,
       %{
         anchor: anchor,
         capped?: not is_nil(first_datetime) and DateTime.before?(first_datetime, from),
         rows: rows(data, to)
       }}
    end
  end

  defp latest(nil, from), do: from
  defp latest(first_datetime, from), do: Enum.max([first_datetime, from], DateTime)

  @doc false
  @spec rows([%{datetime: DateTime.t(), value: number() | nil}], DateTime.t()) :: [row()]
  def rows(data, to) do
    # {how many days before the anchor, value}. Some adapters include the bucket that
    # starts at `to`, which is after the anchor.
    values =
      for %{datetime: datetime, value: value} when is_number(value) <- data,
          DateTime.before?(datetime, to),
          do: {div(DateTime.diff(to, datetime) + @seconds_in_day - 1, @seconds_in_day), value}

    history_days = values |> Enum.map(&elem(&1, 0)) |> Enum.max(fn -> 0 end)

    horizons =
      Enum.filter(@horizons, fn {_name, days} -> days <= history_days end) ++
        [{"all_time", @max_days}]

    for {name, days} <- horizons,
        in_horizon = for({age, value} <- values, age <= days, do: value),
        length(in_horizon) >= @min_values,
        do: row(name, in_horizon)
  end

  defp row(horizon, values) do
    sorted = values |> Enum.sort() |> List.to_tuple()
    count = tuple_size(sorted)
    mean = Enum.sum(values) / count
    variance = (values |> Enum.map(&((&1 - mean) * (&1 - mean))) |> Enum.sum()) / count

    %{
      min: elem(sorted, 0),
      p10: quantile(sorted, 0.1),
      p25: quantile(sorted, 0.25),
      median: quantile(sorted, 0.5),
      mean: mean,
      p75: quantile(sorted, 0.75),
      p90: quantile(sorted, 0.9),
      max: elem(sorted, count - 1),
      stddev: :math.sqrt(variance)
    }
    |> Map.new(fn {key, value} -> {key, round_significant(value)} end)
    |> Map.merge(%{horizon: horizon, days: count})
  end

  # Linear interpolation between the two closest values
  defp quantile(sorted, q) do
    position = q * (tuple_size(sorted) - 1)
    index = trunc(position)
    lower = elem(sorted, index)
    upper = elem(sorted, min(index + 1, tuple_size(sorted) - 1))
    lower + (upper - lower) * (position - index)
  end

  defp round_significant(value) when value == 0, do: 0.0

  defp round_significant(value) do
    magnitude = value |> abs() |> :math.log10() |> Float.floor() |> trunc()
    decimals = @significant_digits - 1 - magnitude

    if decimals >= 0 do
      scale = Integer.pow(10, decimals)
      round(value * scale) / scale
    else
      scale = Integer.pow(10, -decimals)
      round(value / scale) * scale / 1
    end
  end
end

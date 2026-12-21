defmodule Sanbase.Hyperliquid.ApiAccess.Usage do
  @moduledoc ~s"""
  Who used the Hyperliquid liquidation API and how much, read from the API calls log
  (`api_call_data`).

  The log has only the calls that succeeded, so a request refused because the user is not
  in the allow list is not counted. Neither are the calls of users whose activity traces
  are hidden, whose query names are masked in the log.
  """

  alias Sanbase.ClickhouseRepo
  alias Sanbase.Hyperliquid.ApiAccess

  # The log's sorting key starts with `dt`, so the lookback keeps the query cheap
  @lookback_days 30

  @type user_usage :: %{
          calls_24h: non_neg_integer(),
          calls_7d: non_neg_integer(),
          calls_30d: non_neg_integer(),
          last_call_at: DateTime.t(),
          calls_30d_by_query: %{String.t() => non_neg_integer()}
        }

  def lookback_days(), do: @lookback_days

  @doc ~s"""
  The usage of every user who called one of the queries in the last #{@lookback_days} days,
  as `%{user_id => usage}`. Anonymous calls (user id 0) are left out.
  """
  @spec per_user(DateTime.t()) ::
          {:ok, %{non_neg_integer() => user_usage()}} | {:error, String.t()}
  def per_user(now \\ DateTime.utc_now()) do
    sql = """
    SELECT
      user_id,
      query,
      countIf(dt >= toDateTime({{now}}) - INTERVAL 1 DAY) AS calls_24h,
      countIf(dt >= toDateTime({{now}}) - INTERVAL 7 DAY) AS calls_7d,
      count() AS calls_30d,
      toUnixTimestamp(max(dt)) AS last_call_at
    FROM api_call_data
    WHERE
      dt >= toDateTime({{now}}) - INTERVAL {{lookback_days}} DAY
      AND dt <= toDateTime({{now}})
      AND query IN ({{queries}})
      AND user_id != 0
    GROUP BY user_id, query
    """

    params = %{
      now: DateTime.to_unix(now),
      lookback_days: @lookback_days,
      queries: ApiAccess.queries()
    }

    Sanbase.Clickhouse.Query.new(sql, params)
    |> ClickhouseRepo.query_transform(fn [user_id, query, calls_24h, calls_7d, calls_30d, last] ->
      %{
        user_id: user_id,
        query: query,
        calls_24h: calls_24h,
        calls_7d: calls_7d,
        calls_30d: calls_30d,
        last_call_at: DateTime.from_unix!(last)
      }
    end)
    |> case do
      {:ok, rows} -> {:ok, rows |> Enum.group_by(& &1.user_id) |> Map.new(&sum_user_rows/1)}
      {:error, error} -> {:error, error}
    end
  end

  defp sum_user_rows({user_id, rows}) do
    usage = %{
      calls_24h: sum(rows, :calls_24h),
      calls_7d: sum(rows, :calls_7d),
      calls_30d: sum(rows, :calls_30d),
      last_call_at: rows |> Enum.map(& &1.last_call_at) |> Enum.max(DateTime),
      calls_30d_by_query: Map.new(rows, &{&1.query, &1.calls_30d})
    }

    {user_id, usage}
  end

  defp sum(rows, key), do: rows |> Enum.map(&Map.fetch!(&1, key)) |> Enum.sum()
end

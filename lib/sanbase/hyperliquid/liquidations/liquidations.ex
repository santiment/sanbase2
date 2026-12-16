defmodule Sanbase.Hyperliquid.Liquidations do
  @moduledoc ~s"""
  Hyperliquid liquidation data.

  - Liquidation heatmaps come from `hyperliquid_liquidation_heatmaps`: once an hour, for every perp coin, the open
    interest whose liquidation price falls in each price bucket [priceFrom, priceTo).
  - Liquidations come from `hyperliquid_liquidations`: the liquidated user's side of every liquidation fill, split
    out of `hyperliquid_fills` by a materialized view. Side 'A' (the liquidated user sold) closes a long,
    side 'B' (bought) closes a short.
  """

  import Sanbase.Metric.SqlQuery.Helper, only: [to_unix_timestamp: 3]

  alias Sanbase.Clickhouse.Query
  alias Sanbase.ClickhouseRepo

  # How far back from the requested datetime to look for the latest heatmap snapshot.
  # Heatmaps are exported hourly, so this tolerates missed exports without a costly scan.
  @heatmap_lookback_hours 24

  # Every page is held in memory and cached, so it has to stay small.
  @max_liquidations_limit 1000

  @max_uint32 4_294_967_295
  @max_uint64 18_446_744_073_709_551_615

  @typedoc "The position of the last liquidation of a page: `{unix datetime, primaryKey}`."
  @type cursor :: {non_neg_integer(), non_neg_integer()}

  def heatmap_lookback_hours(), do: @heatmap_lookback_hours
  def max_liquidations_limit(), do: @max_liquidations_limit

  @doc ~s"""
  Return the buckets of the latest heatmap snapshot of `coin` taken at or before `datetime`
  (looking back at most #{@heatmap_lookback_hours} hours), ordered by price.
  """
  @spec liquidation_heatmap(String.t(), DateTime.t()) :: {:ok, [map()]} | {:error, String.t()}
  def liquidation_heatmap(coin, %DateTime{} = datetime) when is_binary(coin) do
    query = liquidation_heatmap_query(coin, datetime)

    ClickhouseRepo.query_transform(
      query,
      fn [price_from, price_to, longs_size, shorts_size, longs_positions, shorts_positions] ->
        %{
          price_from: price_from,
          price_to: price_to,
          longs_size: longs_size,
          shorts_size: shorts_size,
          longs_positions: longs_positions,
          shorts_positions: shorts_positions
        }
      end
    )
  end

  @doc ~s"""
  Liquidated USD amounts of `coin` in [from, to), split into longs and shorts and bucketed by `interval`.
  Only buckets with at least one liquidation are returned.
  """
  @spec liquidations_timeseries(String.t(), DateTime.t(), DateTime.t(), String.t()) ::
          {:ok, [map()]} | {:error, String.t()}
  def liquidations_timeseries(coin, from, to, interval) when is_binary(coin) do
    query = liquidations_timeseries_query(coin, from, to, interval)

    ClickhouseRepo.query_transform(query, fn [ts, longs_usd, shorts_usd] ->
      %{
        datetime: DateTime.from_unix!(ts),
        long_liquidated_usd: longs_usd,
        short_liquidated_usd: shorts_usd
      }
    end)
  end

  @doc ~s"""
  A page of the liquidations of `coin` in [from, to), oldest first, split into longs and shorts.

  Options:
    * `:limit` - the size of the page, longs and shorts together. #{@max_liquidations_limit} by default.
    * `:cursor` - return the liquidations after this position, see `decode_cursor/1`.

  `next_cursor` is the encoded position to continue from, or nil when this is the last page.
  """
  @spec liquidations(String.t(), DateTime.t(), DateTime.t(), Keyword.t()) ::
          {:ok, %{longs: [map()], shorts: [map()], next_cursor: String.t() | nil}}
          | {:error, String.t()}
  def liquidations(coin, from, to, opts \\ []) when is_binary(coin) do
    limit = Keyword.get(opts, :limit, @max_liquidations_limit)
    cursor = Keyword.get(opts, :cursor)

    # The extra row only tells whether there is a next page
    query = liquidations_query(coin, from, to, limit + 1, cursor)

    ClickhouseRepo.query_transform(
      query,
      fn [ts, primary_key, side, user, px, sz, usd_amount, closed_pnl, mark_px, method, hash] ->
        %{
          cursor: {ts, primary_key},
          position: if(side == "A", do: :long, else: :short),
          datetime: DateTime.from_unix!(ts),
          user: user,
          price: px,
          size: sz,
          usd_amount: usd_amount,
          closed_pnl: closed_pnl,
          liquidation_mark_price: mark_px,
          liquidation_method: method,
          hash: hash
        }
      end
    )
    |> case do
      {:ok, rows} ->
        {page, rest} = Enum.split(rows, limit)
        {longs, shorts} = Enum.split_with(page, &(&1.position == :long))
        next_cursor = if rest != [], do: encode_cursor(List.last(page).cursor)

        {:ok, %{longs: longs, shorts: shorts, next_cursor: next_cursor}}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc ~s"""
  Decode a `next_cursor` returned by `liquidations/4`.
  """
  @spec decode_cursor(String.t()) :: {:ok, cursor()} | {:error, String.t()}
  def decode_cursor(cursor) when is_binary(cursor) do
    with {:ok, decoded} <- Base.url_decode64(cursor, padding: false),
         [ts, primary_key] <- String.split(decoded, ":"),
         {ts, ""} when ts in 0..@max_uint32 <- Integer.parse(ts),
         {primary_key, ""} when primary_key in 0..@max_uint64 <- Integer.parse(primary_key) do
      {:ok, {ts, primary_key}}
    else
      _ -> {:error, "The `cursor` is not valid. Use the `nextCursor` of the previous page."}
    end
  end

  # Private functions

  defp encode_cursor({ts, primary_key}) do
    Base.url_encode64("#{ts}:#{primary_key}", padding: false)
  end

  # `dt` is stored in whole seconds, so for a whole-second `dt`:
  #   dt >= from  <=>  dt >= ceil(from)    and    dt < to  <=>  dt < ceil(to)
  # Rounding both bounds up keeps a [from, to) range with fractional seconds exact.
  defp ceil_unix_seconds(%DateTime{} = datetime) do
    seconds = DateTime.to_unix(datetime)

    case datetime.microsecond do
      {0, _precision} -> seconds
      _ -> seconds + 1
    end
  end

  defp liquidation_heatmap_query(coin, datetime) do
    # A coin lives on a single shard (the exporter routes by cityHash64(coin)), so FINAL collapses re-sent buckets.
    # The scalar subquery is evaluated once on the initiator.
    sql = """
    SELECT priceFrom, priceTo, longsSize, shortsSize, longsPositions, shortsPositions
    FROM hyperliquid_liquidation_heatmaps FINAL
    WHERE
      coin = {{coin}}
      AND dt = (
        SELECT max(dt)
        FROM hyperliquid_liquidation_heatmaps
        WHERE
          coin = {{coin}}
          AND dt <= toDateTime({{datetime}})
          AND dt > toDateTime({{datetime}}) - INTERVAL {{lookback_hours}} HOUR
      )
    ORDER BY priceFrom, priceTo
    """

    params = %{
      coin: coin,
      datetime: DateTime.to_unix(datetime),
      lookback_hours: @heatmap_lookback_hours
    }

    Query.new(sql, params)
  end

  defp liquidations_timeseries_query(coin, from, to, interval) do
    sql = """
    SELECT
      #{to_unix_timestamp(interval, "dt", argument_name: "interval")} AS t,
      sumIf(usdAmount, side = 'A') AS long_liquidated_usd,
      sumIf(usdAmount, side = 'B') AS short_liquidated_usd
    FROM hyperliquid_liquidations FINAL
    WHERE
      coin = {{coin}}
      AND dt >= toDateTime({{from}})
      AND dt < toDateTime({{to}})
    GROUP BY t
    ORDER BY t
    """

    params = %{
      coin: coin,
      from: ceil_unix_seconds(from),
      to: ceil_unix_seconds(to),
      interval: Sanbase.Utils.DateTime.str_to_sec(interval)
    }

    Query.new(sql, params)
  end

  defp liquidations_query(coin, from, to, limit, cursor) do
    {cursor_filter, cursor_params} = cursor_filter(cursor)

    sql = """
    SELECT
      toUnixTimestamp(dt),
      primaryKey,
      side,
      user,
      px,
      sz,
      usdAmount,
      closedPnl,
      liquidationMarkPx,
      liquidationMethod,
      hash
    FROM hyperliquid_liquidations FINAL
    WHERE
      coin = {{coin}}
      AND dt >= toDateTime({{from}})
      AND dt < toDateTime({{to}})
      #{cursor_filter}
    ORDER BY dt, primaryKey
    LIMIT {{limit}}
    """

    params = %{
      coin: coin,
      from: ceil_unix_seconds(from),
      to: ceil_unix_seconds(to),
      limit: limit
    }

    Query.new(sql, Map.merge(params, cursor_params))
  end

  # Many liquidations can share the same second, so the datetime alone does not identify a position.
  # (dt, primaryKey) is unique for a coin and follows the sorting key of the table.
  defp cursor_filter(nil), do: {"", %{}}

  defp cursor_filter({ts, primary_key}) do
    filter = """
    AND dt >= toDateTime({{cursor_dt}})
      AND (dt > toDateTime({{cursor_dt}}) OR primaryKey > {{cursor_primary_key:UInt64}})
    """

    {filter, %{cursor_dt: ts, cursor_primary_key: primary_key}}
  end
end

defmodule SanbaseWeb.Graphql.Resolvers.HyperliquidLiquidationsResolver do
  import Sanbase.Utils.ErrorHandling,
    only: [maybe_handle_graphql_error: 2, handle_graphql_error: 4]

  alias Sanbase.Hyperliquid.Liquidations

  # These resolvers are not wrapped in `cache_resolve`: its keys round datetime
  # arguments into TTL-sized windows, so requests whose `from`/`to`/`datetime`
  # differ by a few seconds would share a result. The keys here keep the exact
  # datetimes (to the microsecond).
  @heatmap_cache_ttl 300
  @liquidations_cache_ttl 60

  # A fixed-length interval: digits followed by a unit (5m, 1h, 1d...).
  @interval_regex ~r/^\d+[smhdw]$/

  def liquidation_heatmap(_root, %{coin: coin, datetime: datetime}, _resolution) do
    cached({:heatmap, coin, exact(datetime)}, @heatmap_cache_ttl, fn ->
      Liquidations.liquidation_heatmap(coin, datetime)
    end)
    |> maybe_handle_graphql_error(fn error ->
      handle_graphql_error("Hyperliquid Liquidation Heatmap", coin, error,
        description: "Hyperliquid coin"
      )
    end)
  end

  def liquidations_timeseries(_root, %{coin: coin, from: from, to: to} = args, _resolution) do
    interval = Map.get(args, :interval, "5m")

    with :ok <- validate_from_to(from, to),
         :ok <- validate_interval(interval) do
      key = {:timeseries, coin, exact(from), exact(to), interval}

      cached(key, @liquidations_cache_ttl, fn ->
        Liquidations.liquidations_timeseries(coin, from, to, interval)
      end)
    end
    |> maybe_handle_graphql_error(fn error ->
      handle_graphql_error("Hyperliquid Liquidations Timeseries", coin, error,
        description: "Hyperliquid coin"
      )
    end)
  end

  def liquidations(_root, %{coin: coin, from: from, to: to} = args, _resolution) do
    limit = Map.get(args, :limit, Liquidations.max_liquidations_limit())

    with :ok <- validate_from_to(from, to),
         :ok <- validate_limit(limit),
         {:ok, cursor} <- decode_cursor(args[:cursor]) do
      key = {:liquidations, coin, exact(from), exact(to), limit, cursor}

      cached(key, @liquidations_cache_ttl, fn ->
        Liquidations.liquidations(coin, from, to, limit: limit, cursor: cursor)
      end)
    end
    |> maybe_handle_graphql_error(fn error ->
      handle_graphql_error("Hyperliquid Liquidations", coin, error,
        description: "Hyperliquid coin"
      )
    end)
  end

  @doc ~s"""
  Complexity of `getHyperliquidLiquidations`: it grows with `limit`, the number of
  liquidations the query can return. Internal services (basic auth) are not limited.
  """
  def liquidations_complexity(args, child_complexity, %Absinthe.Complexity{context: context}) do
    case context do
      %{auth: %{auth_method: :basic}} ->
        0

      _ ->
        limit = Map.get(args, :limit, Liquidations.max_liquidations_limit())
        div(max(limit, 1) * max(child_complexity, 1), 100)
    end
  end

  # Private functions

  defp cached(key, ttl, fun) do
    Sanbase.Cache.get_or_store({{__MODULE__, key}, ttl}, fun)
  end

  defp exact(%DateTime{} = datetime), do: DateTime.to_unix(datetime, :microsecond)

  defp validate_from_to(from, to) do
    if DateTime.compare(from, to) == :lt,
      do: :ok,
      else: {:error, "The `from` datetime must be before the `to` datetime."}
  end

  # Only fixed-length intervals (5m, 1h, 1d...) are supported. Requiring at least
  # a minute keeps the number of buckets reasonable.
  defp validate_interval(interval) do
    if is_binary(interval) and Regex.match?(@interval_regex, interval) and
         Sanbase.Utils.DateTime.str_to_sec(interval) >= 60,
       do: :ok,
       else:
         {:error,
          "The interval `#{interval}` is not valid. Use an interval of at least 1m, e.g. 5m, 1h, 1d."}
  end

  defp decode_cursor(nil), do: {:ok, nil}
  defp decode_cursor(cursor), do: Liquidations.decode_cursor(cursor)

  defp validate_limit(limit) do
    max = Liquidations.max_liquidations_limit()

    if limit > 0 and limit <= max,
      do: :ok,
      else: {:error, "The `limit` must be between 1 and #{max}."}
  end
end

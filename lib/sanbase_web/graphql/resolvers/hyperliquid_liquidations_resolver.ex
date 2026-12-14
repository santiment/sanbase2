defmodule SanbaseWeb.Graphql.Resolvers.HyperliquidLiquidationsResolver do
  import Sanbase.Utils.ErrorHandling,
    only: [maybe_handle_graphql_error: 2, handle_graphql_error: 4]

  alias Sanbase.Hyperliquid.Liquidations

  def liquidation_heatmap(_root, %{coin: coin, datetime: datetime}, _resolution) do
    Liquidations.liquidation_heatmap(coin, datetime)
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
      Liquidations.liquidations_timeseries(coin, from, to, interval)
    end
    |> maybe_handle_graphql_error(fn error ->
      handle_graphql_error("Hyperliquid Liquidations Timeseries", coin, error,
        description: "Hyperliquid coin"
      )
    end)
  end

  def liquidations(_root, %{coin: coin, from: from, to: to} = args, _resolution) do
    limit = Map.get(args, :limit, 10_000)

    with :ok <- validate_from_to(from, to),
         :ok <- validate_limit(limit) do
      Liquidations.liquidations(coin, from, to, limit: limit)
    end
    |> maybe_handle_graphql_error(fn error ->
      handle_graphql_error("Hyperliquid Liquidations", coin, error,
        description: "Hyperliquid coin"
      )
    end)
  end

  defp validate_from_to(from, to) do
    if DateTime.compare(from, to) == :lt,
      do: :ok,
      else: {:error, "The `from` datetime must be before the `to` datetime."}
  end

  # Only fixed-length intervals (5m, 1h, 1d...) are supported. Requiring at least
  # a minute keeps the number of buckets reasonable.
  defp validate_interval(interval) do
    if Sanbase.Utils.DateTime.valid_interval?(interval) and
         Sanbase.Utils.DateTime.str_to_sec(interval) >= 60,
       do: :ok,
       else:
         {:error,
          "The interval `#{interval}` is not valid. Use an interval of at least 1m, e.g. 5m, 1h, 1d."}
  end

  defp validate_limit(limit) do
    max = Liquidations.max_liquidations_limit()

    if limit > 0 and limit <= max,
      do: :ok,
      else: {:error, "The `limit` must be between 1 and #{max}."}
  end
end

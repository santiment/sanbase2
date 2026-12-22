defmodule Sanbase.MCP2.Catalog.MetricFamily do
  @moduledoc """
  Groups metric names that measure the same thing with a different lookback, change
  window, holder/age band or social source: `mvrv_usd`, `mvrv_usd_365d` and
  `mvrv_usd_365d_change_1d` are one family.

  The family is derived from the name alone. The currency is not a variant:
  `exchange_inflow` and `exchange_inflow_usd` are different families.
  """

  # 365d, 5min, 0.01, 100k, 1M, 24h
  @measure ~r/^\d+(\.\d+)?(min|m|h|d|w|y|k|M|B)?$/
  @range_words ["to", "inf", "infinity"]
  @social_prefixes [
    "social_volume_",
    "social_dominance_",
    "sentiment_",
    "unique_social_volume_",
    "community_messages_count_"
  ]
  @social_sources ~w(total twitter telegram reddit bitcointalk 4chan youtube farcaster discord)

  @doc """
  ## Examples

      iex> Sanbase.MCP2.Catalog.MetricFamily.key("mvrv_usd_365d_change_1d")
      "mvrv_usd"

      iex> Sanbase.MCP2.Catalog.MetricFamily.key("mvrv_usd_intraday")
      "mvrv_usd"

      iex> Sanbase.MCP2.Catalog.MetricFamily.key("holders_distribution_0.01_to_0.1")
      "holders_distribution"

      iex> Sanbase.MCP2.Catalog.MetricFamily.key("social_volume_twitter")
      "social_volume"

      iex> Sanbase.MCP2.Catalog.MetricFamily.key("exchange_inflow_usd")
      "exchange_inflow_usd"
  """
  @spec key(String.t()) :: String.t()
  def key(metric) do
    social? = String.starts_with?(metric, @social_prefixes)

    case metric |> String.split("_") |> drop_variant_tokens(social?) do
      [] -> metric
      tokens -> Enum.join(tokens, "_")
    end
  end

  @doc """
  The metric that stands for the family: the one named as the family, else the
  total over all sources, else the shortest name.
  """
  @spec representative(String.t(), [String.t()]) :: String.t()
  def representative(key, metrics) do
    Enum.find([key, key <> "_total"], &(&1 in metrics)) ||
      Enum.min_by(metrics, &{String.length(&1), &1})
  end

  defp drop_variant_tokens(["change", next | rest], social?) do
    if measure?(next),
      do: drop_variant_tokens(rest, social?),
      else: ["change" | drop_variant_tokens([next | rest], social?)]
  end

  defp drop_variant_tokens([token | rest], social?) do
    variant? =
      measure?(token) or token in @range_words or token == "intraday" or
        (social? and token in @social_sources)

    if variant?,
      do: drop_variant_tokens(rest, social?),
      else: [token | drop_variant_tokens(rest, social?)]
  end

  defp drop_variant_tokens([], _social?), do: []

  defp measure?(token), do: Regex.match?(@measure, token)
end

defmodule Sanbase.MCP2.Query.LabelOverlap do
  @moduledoc """
  Finds out if a selector without an owner or without a label matches several series.

  The metric queries keep one row per asset and time. When rows of several owners or labels
  match, an arbitrary one of them is kept: `funding_rate` of bitcoin on binance would be the
  rate of a random contract. Such a series must not be served.
  """

  alias Sanbase.Clickhouse.MetricAdapter.Registry
  alias Sanbase.MCP2.Query.Series

  @tables ["intraday_label_based_metrics", "daily_label_based_metrics"]
  @max_pairs 20

  @doc "Whether the metric has a value for every owner and label."
  @spec labelled?(String.t()) :: boolean()
  def labelled?(metric) do
    # The NFT metrics always use one owner, see `Sanbase.Clickhouse.MetricAdapter`
    Map.get(Registry.table_map(), metric) in @tables and not String.starts_with?(metric, "nft_")
  end

  @spec check?(Series.t()) :: boolean()
  def check?(%Series{} = series) do
    labelled?(series.metric) and
      not (Keyword.has_key?(series.filters, :owner) and Keyword.has_key?(series.filters, :label))
  end

  @doc "The `{owner, label}` pairs that have values at the same time, at most #{@max_pairs}."
  @spec pairs(Series.t(), DateTime.t(), DateTime.t()) ::
          {:ok, [{String.t(), String.t()}]} | {:error, term()}
  def pairs(%Series{} = series, from, to) do
    with {:ok, pairs} <-
           series |> query(from, to) |> Sanbase.ClickhouseRepo.query_transform(&List.to_tuple/1),
         do: {:ok, Enum.sort(pairs)}
  end

  defp query(series, from, to) do
    sql = """
    SELECT DISTINCT pair.1, pair.2
    FROM (
      SELECT groupUniqArray((owner, label)) AS pairs
      FROM {{table:inline}}
      WHERE
        metric_id = get_metric_id({{metric}}) AND
        asset_id = get_asset_id({{slug}}) AND
        #{for {field, _} <- series.filters, field in [:owner, :label], do: "lower(#{field}) = {{#{field}}} AND "}
        dt >= toDateTime({{from}}) AND
        dt < toDateTime({{to}})
      GROUP BY dt
      HAVING length(pairs) > 1
    )
    ARRAY JOIN pairs AS pair
    LIMIT #{@max_pairs}
    """

    params =
      series.filters
      |> Keyword.take([:owner, :label])
      |> Map.new(fn {field, value} -> {field, String.downcase(value)} end)
      |> Map.merge(%{
        table: Map.fetch!(Registry.table_map(), series.metric),
        metric: Map.fetch!(Registry.name_to_metric_map(), series.metric),
        slug: series.query.slug,
        from: DateTime.to_unix(from),
        to: DateTime.to_unix(to)
      })

    Sanbase.Clickhouse.Query.new(sql, params)
  end
end

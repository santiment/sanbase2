defmodule Sanbase.ActivityMatrix.Queries do
  @moduledoc ~s"""
  The two ClickHouse queries behind the Activity Matrix. The SQL lives in
  `universe.sql` and `ranks.sql` next to this file, so it can also be run by
  hand (replace the `{{param}}` placeholders).
  """

  alias Sanbase.Clickhouse.Query

  @external_resource universe_file = Path.join(__DIR__, "universe.sql")
  @external_resource ranks_file = Path.join(__DIR__, "ranks.sql")

  @universe_sql File.read!(universe_file)
  @ranks_sql File.read!(ranks_file)

  @doc ~s"""
  The `candidates` largest assets by market cap on `date`, with their market
  cap rank and price changes.
  """
  @spec universe_query(Date.t(), pos_integer()) :: Query.t()
  def universe_query(%Date{} = date, candidates) when is_integer(candidates) do
    Query.new(@universe_sql, %{date: date, candidates: candidates})
  end

  @doc ~s"""
  The 7-day ranks, ending on `date`, of every metric of the same `candidates`
  assets as `universe_query/2`.
  """
  @spec ranks_query(Date.t(), pos_integer()) :: Query.t()
  def ranks_query(%Date{} = date, candidates) when is_integer(candidates) do
    Query.new(@ranks_sql, %{date: date, candidates: candidates})
  end
end

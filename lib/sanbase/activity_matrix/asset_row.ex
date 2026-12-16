defmodule Sanbase.ActivityMatrix.AssetRow do
  @moduledoc ~s"""
  One asset of one daily Activity Matrix run.

  `date` is the matrix date: the last of its 7 days. `ranks`, `values` and
  `levels` map each metric name to a list of 7 entries, oldest day first, with
  `nil` where there is no data:

    * `ranks` - the day's rank against the asset's own 92-day window: 1 is the
      hottest day, about 92 the coldest
    * `values` - the value that was ranked (for `top_holders` and
      `mean_dollar_age` this is a 1-day change)
    * `levels` - the metric's daily value
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  schema "activity_matrix_assets" do
    field(:date, :date, primary_key: true)
    field(:slug, :string, primary_key: true)
    field(:ticker, :string)
    field(:market_cap_rank, :integer)
    field(:market_cap_usd, :float)
    field(:price_change_1d, :float)
    field(:price_change_7d, :float)
    field(:price_change_30d, :float)
    field(:price_change_90d, :float)
    field(:daily_price_changes, {:array, :float})
    field(:metrics_available, :integer)
    field(:overall_rank, :float)
    field(:ranks, :map)
    field(:values, :map)
    field(:levels, :map)

    timestamps()
  end
end

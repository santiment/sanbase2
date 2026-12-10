defmodule SanbaseWeb.Graphql.PriceDataloaderLastPriceErrorTest do
  use Sanbase.DataCase, async: false

  alias SanbaseWeb.Graphql.PriceDataloader

  @error_msg "The query took too long to complete."

  test "a failed last_price_usd query is an error for every slug instead of raising" do
    Mimic.stub(Sanbase.Metric, :aggregated_timeseries_data, fn _, _, _, _, _ ->
      {:error, @error_msg}
    end)

    assert PriceDataloader.query(:last_price_usd, ["bitcoin", "ethereum"], nil) == %{
             "bitcoin" => {:error, @error_msg},
             "ethereum" => {:error, @error_msg}
           }
  end
end

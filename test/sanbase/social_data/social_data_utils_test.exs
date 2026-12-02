defmodule Sanbase.SocialData.UtilsTest do
  use ExUnit.Case, async: true

  alias Sanbase.SocialData.Utils

  @timeseries %{"2026-11-28T00:00:00Z" => 750, "2026-11-29T00:00:00Z" => 799}

  describe "element_timeseries/2" do
    test "data keyed by the requested element (metrics-hub v1.4.0+)" do
      assert Utils.element_timeseries(%{"bitcoin OR btc" => @timeseries}, "bitcoin OR btc") ==
               {:ok, @timeseries}

      assert Utils.element_timeseries(%{"*" => @timeseries}, "*") == {:ok, @timeseries}
    end

    test "flat timeseries (metrics-hub before v1.4.0)" do
      assert Utils.element_timeseries(@timeseries, "bitcoin") == {:ok, @timeseries}
    end

    test "empty data" do
      assert Utils.element_timeseries(%{}, "bitcoin") == {:ok, %{}}
    end

    test "data keyed by other elements" do
      assert {:error, error} =
               Utils.element_timeseries(
                 %{"vitalik" => @timeseries, "satoshi" => @timeseries},
                 "vitalik,satoshi"
               )

      assert error =~ "no data for \"vitalik,satoshi\""
    end

    test "data that is not a map" do
      assert {:error, _} = Utils.element_timeseries(nil, "bitcoin")
    end
  end
end

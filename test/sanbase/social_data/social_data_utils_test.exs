defmodule Sanbase.SocialData.UtilsTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Sanbase.MimicHelpers
  alias Sanbase.SocialData.Utils

  @endpoint "/social_volume"
  @timeseries %{"2026-11-28T00:00:00Z" => 750, "2026-11-29T00:00:00Z" => 799}

  setup do
    MimicHelpers.stub_mocks([{Sentry, [], [capture_message: fn _, _ -> {:ok, ""} end]}])
  end

  describe "element_timeseries/3" do
    test "data keyed by the requested element (metrics-hub v1.4.0+)" do
      assert Utils.element_timeseries(
               %{"bitcoin OR btc" => @timeseries},
               "bitcoin OR btc",
               @endpoint
             ) == {:ok, @timeseries}

      assert Utils.element_timeseries(%{"*" => @timeseries}, "*", @endpoint) ==
               {:ok, @timeseries}

      refute MimicHelpers.called?(Sentry, :capture_message, [:_, :_])
    end

    test "flat timeseries (metrics-hub before v1.4.0)" do
      assert Utils.element_timeseries(@timeseries, "bitcoin", @endpoint) == {:ok, @timeseries}
      refute MimicHelpers.called?(Sentry, :capture_message, [:_, :_])
    end

    test "empty data" do
      assert Utils.element_timeseries(%{}, "bitcoin", @endpoint) == {:ok, %{}}
      refute MimicHelpers.called?(Sentry, :capture_message, [:_, :_])
    end

    test "data keyed by other elements is logged and reported to Sentry" do
      log =
        capture_log(fn ->
          assert {:error, error} =
                   Utils.element_timeseries(
                     %{"vitalik" => @timeseries, "satoshi" => @timeseries},
                     "vitalik,satoshi",
                     @endpoint
                   )

          assert error =~ "Unexpected metricshub response from /social_volume"
          assert error =~ "no data for \"vitalik,satoshi\""
        end)

      assert log =~ "Unexpected metricshub response from /social_volume"

      assert [["Unexpected metricshub response", opts]] =
               MimicHelpers.calls(Sentry, :capture_message, 2)

      assert opts[:level] == :error
      assert opts[:tags] == %{metricshub_endpoint: @endpoint}
      assert opts[:extra].reason =~ "no data for \"vitalik,satoshi\""
    end

    test "a scalar value keyed by the element is reported" do
      capture_log(fn ->
        assert {:error, _} = Utils.element_timeseries(%{"bitcoin" => 5}, "bitcoin", @endpoint)
      end)

      assert MimicHelpers.call_count(Sentry, :capture_message, [:_, :_]) == 1
    end

    test "a flat map with keys that are not datetimes is reported" do
      capture_log(fn ->
        assert {:error, _} = Utils.element_timeseries(%{"abc" => 5}, "bitcoin", @endpoint)
      end)

      assert MimicHelpers.call_count(Sentry, :capture_message, [:_, :_]) == 1
    end

    test "a flat map with datetimes without an offset is reported" do
      # Sanbase.Utils.DateTime.from_iso8601!/1 cannot parse them either
      capture_log(fn ->
        assert {:error, _} =
                 Utils.element_timeseries(%{"2026-11-28T00:00:00" => 5}, "bitcoin", @endpoint)
      end)

      assert MimicHelpers.call_count(Sentry, :capture_message, [:_, :_]) == 1
    end

    test "data that is not a map is reported" do
      capture_log(fn ->
        assert {:error, error} = Utils.element_timeseries(nil, "bitcoin", @endpoint)
        assert error =~ "expected the data for \"bitcoin\" to be a map, got: nil"
      end)

      assert MimicHelpers.call_count(Sentry, :capture_message, [:_, :_]) == 1
    end
  end
end

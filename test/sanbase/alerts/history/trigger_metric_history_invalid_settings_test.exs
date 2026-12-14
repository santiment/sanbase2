defmodule Sanbase.Alert.TriggerMetricHistoryInvalidSettingsTest do
  use Sanbase.DataCase, async: true

  import Sanbase.Factory

  alias Sanbase.Alert.UserTrigger

  test "returns an error when the metric is missing" do
    project = insert(:random_erc20_project)

    trigger_settings = %{
      type: "metric_signal",
      target: %{slug: project.slug},
      channel: "telegram",
      time_window: "2d",
      operation: %{percent_up: 200.0}
    }

    trigger = %{settings: trigger_settings, cooldown: "1d"}

    assert {:error, error} = UserTrigger.historical_trigger_points(trigger)
    assert error =~ "Metric must be a string"
  end

  test "returns an error when the time window is not valid" do
    project = insert(:random_erc20_project)

    trigger_settings = %{
      type: "metric_signal",
      metric: "active_addresses_24h",
      target: %{slug: project.slug},
      channel: "telegram",
      time_window: "d'",
      operation: %{percent_up: 200.0}
    }

    trigger = %{settings: trigger_settings, cooldown: "1d"}

    assert {:error, error} = UserTrigger.historical_trigger_points(trigger)
    assert error =~ "time window"
  end
end

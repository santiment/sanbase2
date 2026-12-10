defmodule Sanbase.Utils.ObanInstanceTest do
  # Not async: one test changes the CONTAINER_TYPE env var
  use Sanbase.DataCase, async: false

  import ExUnit.CaptureLog

  alias Sanbase.Utils.ObanInstance

  test "each pod type maps to the Oban instance it runs" do
    assert ObanInstance.conf_name("all") == :oban_web
    assert ObanInstance.conf_name("web") == :oban_web
    assert ObanInstance.conf_name("scrapers") == :oban_scrapers
    assert ObanInstance.conf_name("admin") == :oban_admin
  end

  test "pod types without an Oban instance map to nil" do
    for container_type <- ["alerts", "queries", "mcp"] do
      assert ObanInstance.conf_name(container_type) == nil
    end
  end

  test "insert returns an error on a pod type without an Oban instance" do
    System.put_env("CONTAINER_TYPE", "alerts")
    on_exit(fn -> System.delete_env("CONTAINER_TYPE") end)

    changeset = Sanbase.Email.ApiBusinessOnboardingWorker.new(%{subscription_id: 1})

    log =
      capture_log(fn ->
        assert ObanInstance.insert(changeset) == {:error, :no_oban_instance}
      end)

    assert log =~ "No Oban instance runs on alerts pods"
  end
end

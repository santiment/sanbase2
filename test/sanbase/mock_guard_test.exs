defmodule Sanbase.MockGuardTest do
  # Raises before meck is touched, so it can run async
  use ExUnit.Case, async: true

  test "Sanbase.Mock refuses to meck a module that Mimic copies" do
    assert_raise ArgumentError, ~r/stubbed with Mimic/, fn ->
      Sanbase.Mock.prepare_mock2(&Sanbase.Metric.available_slugs/1, {:ok, []})
      |> Sanbase.Mock.run_with_mocks(fn -> :ok end)
    end
  end
end

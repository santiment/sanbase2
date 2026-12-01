defmodule SanbaseWeb.ChannelCase do
  @moduledoc """
  This module defines the test case to be used by
  channel tests.

  Such tests rely on `Phoenix.ChannelTest` and also
  import other functionality to make it easier
  to build common datastructures and query the data layer.

  Finally, if the test case interacts with the database,
  it cannot be async. For this reason, every test runs
  inside a transaction which is reset at the beginning
  of the test unless the test case is marked as async.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      # Import conveniences for testing with channels
      import Phoenix.ChannelTest

      # The default endpoint for testing
      @endpoint SanbaseWeb.Endpoint
    end
  end

  setup tags do
    require Sanbase.CaseHelpers
    Sanbase.CaseHelpers.checkout_shared(tags)
    # Mimic stubs (see Sanbase.MimicHelpers): per test in async tests, global in sync ones
    Mimic.set_mimic_from_context(tags)
    Mimic.verify_on_exit!(tags)
    :ok
  end
end

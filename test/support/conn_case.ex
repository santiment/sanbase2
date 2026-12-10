defmodule SanbaseWeb.ConnCase do
  @moduledoc """
  This module defines the test case to be used by
  tests that require setting up a connection.

  Such tests rely on `Phoenix.ConnTest` and also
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
      use SanbaseWeb, :verified_routes

      # Import conveniences for testing with connections
      import Plug.Conn
      import Phoenix.ConnTest

      # The default endpoint for testing
      @endpoint SanbaseWeb.Endpoint
    end
  end

  setup tags do
    require Sanbase.CaseHelpers

    # Async tests get their own namespace in the app-wide caches and the
    # test-scoped :persistent_term caches (empty, so nothing to clear). Sync
    # tests run alone, so they reset the shared state. The global resets must not
    # run in async tests: they would wipe state other running tests use.
    if tags[:async] do
      Sanbase.TestCacheScope.start()
    else
      SanbaseWeb.Graphql.Cache.clear_all()
      Sanbase.Cache.clear_all()
      Sanbase.Metric.VersionAlias.clear_cache()
      Sanbase.Price.Validator.clean_state()
    end

    Sanbase.CaseHelpers.checkout_shared(tags)
    Sanbase.ClickhouseFake.setup(tags)
    # Mimic stubs (see test_helper.exs) belong to the test in async tests and are
    # visible to every process in sync tests, like meck mocks.
    Mimic.set_mimic_from_context(tags)
    # Fail the test when a Mimic.expect/4 expectation is not met
    Mimic.verify_on_exit!(tags)

    conn = Phoenix.ConnTest.build_conn()

    product_and_plans = Sanbase.Billing.TestSeed.seed_products_and_plans()

    {:ok,
     conn: conn,
     product_api: Map.get(product_and_plans, :product_api),
     product_sanbase: Map.get(product_and_plans, :product_sanbase),
     plans: Map.delete(product_and_plans, :product),
     next_integer: fn -> :erlang.unique_integer([:monotonic, :positive]) end}
  end
end

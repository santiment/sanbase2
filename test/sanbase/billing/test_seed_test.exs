defmodule Sanbase.Billing.TestSeedTest do
  # Removes and restores the ETS entries every DataCase/ConnCase test reads
  use Sanbase.DataCase, async: false

  alias Sanbase.Billing.TestSeed

  @committed_key :committed_product_and_plans_map_for_tests
  @key :product_and_plans_map_for_tests

  setup do
    table = Sanbase.TestSetupService.get_ets_table_name()
    saved = :ets.lookup(table, @committed_key) ++ :ets.lookup(table, @key)

    on_exit(fn ->
      :ets.delete(table, @committed_key)
      :ets.delete(table, @key)
      :ets.insert(table, saved)
    end)

    %{table: table}
  end

  test "loads the rows an earlier run committed when this VM has no cached copy", %{
    table: table
  } do
    # test_seeds.exs committed the rows; forget this VM's cached copy
    :ets.delete(table, @committed_key)
    :ets.delete(table, @key)

    data = TestSeed.seed_products_and_plans()

    assert data.plan_pro.id == 3
    assert data.plan_pro.product.id == data.product_api.id
    assert data.plan_free_sanbase.product.id == data.product_sanbase.id
    assert map_size(data) == 23
    assert [{@committed_key, ^data}] = :ets.lookup(table, @committed_key)
  end
end

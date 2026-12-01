defmodule Sanbase.Billing.TestSeed do
  @moduledoc ~s"""
  Products and plans that every DataCase/ConnCase test expects to exist.

  `test/test_seeds.exs` calls `seed_committed!/0` once per `mix test` run. That
  inserts the rows outside of any sandbox transaction, so every test sees them
  and `seed_products_and_plans/0` only reads the cached structs from ETS.

  Inserting the 24 rows in every test's transaction instead costs ~8ms per test
  (~40s summed over the suite). That path is kept as a fallback for when the
  seeds did not run (e.g. `mix test` invoked without the alias).
  """
  import Sanbase.Factory

  @committed_key :committed_product_and_plans_map_for_tests
  @key :product_and_plans_map_for_tests

  def seed_products_and_plans() do
    ets_table = Sanbase.TestSetupService.get_ets_table_name()

    case :ets.lookup(ets_table, @committed_key) do
      [{@committed_key, data}] -> data
      [] -> seed_in_current_transaction(ets_table)
    end
  end

  @doc ~s"""
  Upsert the products and plans outside of the sandbox and cache them in ETS.
  Upserting keeps a reused local test DB in sync when the factories change.
  """
  def seed_committed!() do
    ets_table = Sanbase.TestSetupService.get_ets_table_name()

    data =
      insert_products_and_plans(on_conflict: {:replace_all_except, [:id]}, conflict_target: :id)

    true = :ets.insert(ets_table, {@committed_key, data})
    data
  end

  defp seed_in_current_transaction(ets_table) do
    case Sanbase.Repo.get(Sanbase.Billing.Product, 1) do
      nil ->
        data = insert_products_and_plans([])
        true = :ets.insert(ets_table, {@key, data})
        data

      _ ->
        [{@key, data}] = :ets.lookup(ets_table, @key)
        data
    end
  end

  defp insert_products_and_plans(opts) do
    product_api = insert(:product_api, [], opts)
    product_sanbase = insert(:product_sanbase, [], opts)
    api = [product: product_api]
    sanbase = [product: product_sanbase]

    %{
      product_api: product_api,
      product_sanbase: product_sanbase,
      plan_free: insert(:plan_free, api, opts),
      plan_essential: insert(:plan_essential, api, opts),
      plan_pro: insert(:plan_pro, api, opts),
      plan_custom: insert(:plan_custom, api, opts),
      plan_essential_yearly: insert(:plan_essential_yearly, api, opts),
      plan_pro_yearly: insert(:plan_pro_yearly, api, opts),
      plan_custom_yearly: insert(:plan_custom_yearly, api, opts),
      plan_business_pro_monthly: insert(:plan_business_pro_monthly, api, opts),
      plan_business_pro_yearly: insert(:plan_business_pro_yearly, api, opts),
      plan_business_max_monthly: insert(:plan_business_max_monthly, api, opts),
      plan_business_max_yearly: insert(:plan_business_max_yearly, api, opts),
      plan_free_sanbase: insert(:plan_free_sanbase, sanbase, opts),
      plan_basic_sanbase: insert(:plan_basic_sanbase, sanbase, opts),
      plan_pro_sanbase: insert(:plan_pro_sanbase, sanbase, opts),
      plan_pro_plus_sanbase: insert(:plan_pro_plus_sanbase, sanbase, opts),
      plan_max_sanbase: insert(:plan_max_sanbase, sanbase, opts),
      plan_pro_sanbase_yearly: insert(:plan_pro_sanbase_yearly, sanbase, opts),
      plan_pro_70off_sanbase: insert(:plan_pro_70off_sanbase, sanbase, opts),
      plan_pro_70off_yearly_sanbase: insert(:plan_pro_70off_yearly_sanbase, sanbase, opts),
      plan_pro_plus_70off_sanbase: insert(:plan_pro_plus_70off_sanbase, sanbase, opts),
      plan_pro_plus_70off_yearly_sanbase:
        insert(:plan_pro_plus_70off_yearly_sanbase, sanbase, opts)
    }
  end
end

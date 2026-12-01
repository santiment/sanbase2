defmodule Sanbase.Billing.TestSeed do
  @moduledoc ~s"""
  Products and plans that every DataCase/ConnCase test expects to exist.

  `test/test_seeds.exs` calls `seed_committed!/0` once per `mix test` run. That
  inserts the rows outside of any sandbox transaction, so every test sees them
  and `seed_products_and_plans/0` only reads the cached structs from ETS.

  When the seeds did not run in this VM (e.g. `mix test` invoked without the
  alias):

    * if a previous run committed the rows, they are loaded from the DB once;
    * otherwise every test inserts them in its own transaction (~8ms per test),
      as before.
  """
  import Sanbase.Factory

  alias Sanbase.Billing.{Plan, Product}

  @committed_key :committed_product_and_plans_map_for_tests
  @key :product_and_plans_map_for_tests

  # {map key, factory, product}
  @plans [
    {:plan_free, :plan_free, :api},
    {:plan_essential, :plan_essential, :api},
    {:plan_pro, :plan_pro, :api},
    {:plan_custom, :plan_custom, :api},
    {:plan_essential_yearly, :plan_essential_yearly, :api},
    {:plan_pro_yearly, :plan_pro_yearly, :api},
    {:plan_custom_yearly, :plan_custom_yearly, :api},
    {:plan_business_pro_monthly, :plan_business_pro_monthly, :api},
    {:plan_business_pro_yearly, :plan_business_pro_yearly, :api},
    {:plan_business_max_monthly, :plan_business_max_monthly, :api},
    {:plan_business_max_yearly, :plan_business_max_yearly, :api},
    {:plan_free_sanbase, :plan_free_sanbase, :sanbase},
    {:plan_basic_sanbase, :plan_basic_sanbase, :sanbase},
    {:plan_pro_sanbase, :plan_pro_sanbase, :sanbase},
    {:plan_pro_plus_sanbase, :plan_pro_plus_sanbase, :sanbase},
    {:plan_max_sanbase, :plan_max_sanbase, :sanbase},
    {:plan_pro_sanbase_yearly, :plan_pro_sanbase_yearly, :sanbase},
    {:plan_pro_70off_sanbase, :plan_pro_70off_sanbase, :sanbase},
    {:plan_pro_70off_yearly_sanbase, :plan_pro_70off_yearly_sanbase, :sanbase},
    {:plan_pro_plus_70off_sanbase, :plan_pro_plus_70off_sanbase, :sanbase},
    {:plan_pro_plus_70off_yearly_sanbase, :plan_pro_plus_70off_yearly_sanbase, :sanbase}
  ]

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
    case {Sanbase.Repo.get(Product, 1), :ets.lookup(ets_table, @key)} do
      # Not in the DB: insert them in this test's transaction
      {nil, _} ->
        data = insert_products_and_plans([])
        true = :ets.insert(ets_table, {@key, data})
        data

      # Inserted earlier in this test's transaction
      {_product, [{@key, data}]} ->
        data

      # This VM never inserted them, so an earlier `mix test` run committed them.
      # Load them once instead of upserting in every test (concurrent upserts of
      # the same rows would wait on each other's row locks).
      {_product, []} ->
        data = load_products_and_plans()
        true = :ets.insert(ets_table, {@committed_key, data})
        data
    end
  end

  defp load_products_and_plans() do
    products = %{api: Sanbase.Repo.get!(Product, 1), sanbase: Sanbase.Repo.get!(Product, 2)}

    plans =
      Map.new(@plans, fn {key, factory, product} ->
        plan = Sanbase.Repo.get!(Plan, build(factory).id)
        {key, %{plan | product: Map.fetch!(products, product)}}
      end)

    Map.merge(plans, %{product_api: products.api, product_sanbase: products.sanbase})
  end

  defp insert_products_and_plans(opts) do
    products = %{
      api: insert(:product_api, [], opts),
      sanbase: insert(:product_sanbase, [], opts)
    }

    plans =
      Map.new(@plans, fn {key, factory, product} ->
        {key, insert(factory, [product: Map.fetch!(products, product)], opts)}
      end)

    Map.merge(plans, %{product_api: products.api, product_sanbase: products.sanbase})
  end
end

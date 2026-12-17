defmodule Sanbase.Repo.Migrations.IndexUserDeletionLookups do
  @moduledoc """
  Deleting a user looks up their rows in every table that references them. These
  are the big tables that had no index for that lookup.
  """
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    create_if_not_exists(index(:short_urls, [:user_id], concurrently: true))
    create_if_not_exists(index(:clickhouse_query_executions, [:user_id], concurrently: true))
    create_if_not_exists(index(:sanbase_notifications, [:user_id], concurrently: true))

    create_if_not_exists(
      index(:list_items, [:blockchain_address_user_pair_id],
        where: "blockchain_address_user_pair_id IS NOT NULL",
        concurrently: true
      )
    )

    # Stripe events are stored whole, with the customer's email, name and address
    create_if_not_exists(
      index(:stripe_events, ["(payload #>> '{data,object,customer}')"],
        name: :stripe_events_customer_index,
        concurrently: true
      )
    )
  end
end

defmodule Sanbase.Repo.Migrations.CascadeDeleteUserData do
  @moduledoc """
  Makes deleting a row from `users` delete everything the user owns.

  Some of these tables are big, so every constraint is swapped as NOT VALID, which
  locks the table only for a moment, and validated afterwards, which does not block
  reads or writes. Each statement commits on its own for the same reason. Running
  the migration again after a failure is safe.
  """
  use Ecto.Migration

  @disable_ddl_transaction true

  # {table, column, referenced table, constraint, old action, new action}
  @constraints [
    # Owned by the user
    {"access_attempts", "user_id", "users", "access_attempts_user_id_fkey", "NO ACTION",
     "CASCADE"},
    {"linked_users", "primary_user_id", "users", "linked_users_primary_user_id_fkey", "NO ACTION",
     "CASCADE"},
    {"linked_users", "secondary_user_id", "users", "linked_users_secondary_user_id_fkey",
     "NO ACTION", "CASCADE"},
    {"linked_users_candidates", "primary_user_id", "users",
     "linked_users_candidates_primary_user_id_fkey", "NO ACTION", "CASCADE"},
    {"linked_users_candidates", "secondary_user_id", "users",
     "linked_users_candidates_secondary_user_id_fkey", "NO ACTION", "CASCADE"},
    {"promo_trials", "user_id", "users", "promo_trials_user_id_fkey", "NO ACTION", "CASCADE"},
    {"san_burn_credit_transactions", "user_id", "users",
     "san_burn_credit_transactions_user_id_fkey", "NO ACTION", "CASCADE"},
    {"shared_access_tokens", "user_id", "users", "shared_access_tokens_user_id_fkey", "NO ACTION",
     "CASCADE"},
    {"short_urls", "user_id", "users", "short_urls_user_id_fkey", "NO ACTION", "CASCADE"},
    {"signals_historical_activity", "user_id", "users",
     "signals_historical_activity_user_id_fkey", "NO ACTION", "CASCADE"},
    # CASCADE in structure.sql, but not in every existing database
    {"signals_historical_activity", "user_trigger_id", "user_triggers",
     "signals_historical_activity_user_trigger_id_fkey", "CASCADE", "CASCADE"},
    {"table_configurations", "user_id", "users", "table_configurations_user_id_fkey", "NO ACTION",
     "CASCADE"},
    {"telegram_user_tokens", "user_id", "users", "telegram_user_tokens_user_id_fkey", "NO ACTION",
     "CASCADE"},
    {"user_affiliate_details", "user_id", "users", "user_affiliate_details_user_id_fkey",
     "NO ACTION", "CASCADE"},
    {"user_events", "user_id", "users", "user_events_user_id_fkey", "NO ACTION", "CASCADE"},
    {"user_followers", "user_id", "users", "user_followers_user_id_fkey", "NO ACTION", "CASCADE"},
    {"user_followers", "follower_id", "users", "user_followers_follower_id_fkey", "NO ACTION",
     "CASCADE"},
    {"user_roles", "user_id", "users", "user_roles_user_id_fkey", "NO ACTION", "CASCADE"},
    {"user_settings", "user_id", "users", "user_settings_user_id_fkey", "NO ACTION", "CASCADE"},
    {"user_triggers", "user_id", "users", "user_triggers_user_id_fkey", "NO ACTION", "CASCADE"},
    # What the user typed and the client they used: personal, so the rows go too
    # instead of only losing their user id
    {"mcp_tool_invocations", "user_id", "users", "mcp_tool_invocations_user_id_fkey", "SET NULL",
     "CASCADE"},
    {"question_answer_logs", "user_id", "users", "question_answer_logs_user_id_fkey", "SET NULL",
     "CASCADE"},
    # A shared list the team works with. It outlives whoever suggested the handle
    {"monitored_twitter_handles", "user_id", "users", "monitored_twitter_handles_user_id_fkey",
     "NO ACTION", "SET NULL"},
    # Owned by what the user owns
    {"blockchain_address_user_pairs_labels", "blockchain_address_user_pair_id",
     "blockchain_address_user_pairs",
     "blockchain_address_user_pairs_labels_blockchain_address_user_pa", "NO ACTION", "CASCADE"},
    {"list_items", "blockchain_address_user_pair_id", "blockchain_address_user_pairs",
     "list_items_blockchain_address_user_pair_id_fkey", "NO ACTION", "CASCADE"},
    {"shared_access_tokens", "chart_configuration_id", "chart_configurations",
     "shared_access_tokens_chart_configuration_id_fkey", "NO ACTION", "CASCADE"},
    {"featured_items", "dashboard_id", "dashboards", "featured_items_dashboard_id_fkey",
     "NO ACTION", "CASCADE"},
    {"featured_items", "query_id", "queries", "featured_items_query_id_fkey", "NO ACTION",
     "CASCADE"},
    {"votes", "dashboard_id", "dashboards", "votes_dashboard_id_fkey", "NO ACTION", "CASCADE"},
    {"votes", "query_id", "queries", "votes_query_id_fkey", "NO ACTION", "CASCADE"},
    {"user_triggers_tags", "user_trigger_id", "user_triggers",
     "user_triggers_tags_user_trigger_id_fkey", "NO ACTION", "CASCADE"},
    # A link between two entities that can belong to different users
    {"chart_configurations", "post_id", "posts", "chart_configurations_post_id_fkey", "NO ACTION",
     "SET NULL"},
    {"posts", "chart_configuration_for_event_id", "chart_configurations",
     "posts_chart_configuration_for_event_id_fkey", "NO ACTION", "SET NULL"}
  ]

  def up do
    for {table, column, references, name, _old, new} <- @constraints do
      swap(table, column, references, name, new)
    end
  end

  def down do
    for {table, column, references, name, old, _new} <- @constraints do
      swap(table, column, references, name, old)
    end
  end

  defp swap(table, column, references, name, action) do
    execute("""
    ALTER TABLE #{table}
      DROP CONSTRAINT IF EXISTS #{name},
      ADD CONSTRAINT #{name} FOREIGN KEY (#{column}) REFERENCES #{references}(id)
        ON DELETE #{action} NOT VALID
    """)

    execute("ALTER TABLE #{table} VALIDATE CONSTRAINT #{name}")
  end
end

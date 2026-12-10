IO.puts("Running test seeds")

IO.puts("Populating the Metric Registry...")

{:ok, metrics, summary} = Sanbase.Metric.Registry.Populate.run()

IO.puts(
  "Finished populating the Metric Registry. Inserted #{length(metrics)} metrics. Summary: #{inspect(summary)}"
)

IO.puts("Seeding metric vocabulary tags...")

:ok = Sanbase.Metric.Tag.seed_vocabulary_tags()

IO.puts("Seeding billing products and plans...")

# Committed once here instead of being inserted in every test's transaction.
# See Sanbase.Billing.TestSeed.
_ = Sanbase.Billing.TestSeed.seed_committed!()

IO.puts("Seeding roles...")

# Committed once, as production's migrations insert them. See Sanbase.Accounts.Role.all/0.
for role <- Sanbase.Accounts.Role.all() do
  Sanbase.Repo.insert!(role, on_conflict: :nothing, conflict_target: :id)
end

IO.puts("Seeding shared infrastructures...")

# Committed once so tests never insert these fixed unique keys in their own
# transactions. See Sanbase.Factory.committed_infrastructure/1.
for code <- ["ETH", "BTC"] do
  Sanbase.Repo.insert!(%Sanbase.Model.Infrastructure{code: code},
    on_conflict: :nothing,
    conflict_target: :code
  )
end

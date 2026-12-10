# Run with: mix run priv/repo/seeds/roles.exs
#
# Roles. Production has them from migrations, which do not run on a database
# loaded from structure.sql.
Sanbase.Seeds.LocalOnly.ensure!()

rows = for role <- Sanbase.Accounts.Role.all(), do: %{id: role.id, name: role.name}
Sanbase.Repo.insert_all(Sanbase.Accounts.Role, rows, on_conflict: :nothing)

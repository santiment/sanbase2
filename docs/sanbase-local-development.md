# Sanbase Local Development Guide

This guide takes a new checkout to a running server. It is written so that a
person or an AI coding agent can follow it step by step. Agents must also read
[AGENTS.md](../AGENTS.md), above all its safety rules.

> Note: If you want to contribute only once, with a typo fix or another small
> change, you can submit a PR and the CI will run the tests for you.

This project is not meant to be self-hosted. It is a data-centric application
that serves data from two databases:

- **Postgres** holds the app's own data (users, projects, insights, alerts,
  billing). Sanbase manages it and needs read and write access.
- **ClickHouse** holds the metric data. Other services compute and insert it.
  Sanbase only reads it.

## Quick start

These steps are for a new checkout. `cp -n` keeps an existing `.env.dev`.

**`mix ecto.setup` drops the database it is configured for.** Before you run it,
check that this is a local one:

- `MIX_ENV` is unset or `dev`. With `MIX_ENV=test`, `.env.test` and
  `config/test.secret.exs` replace `.env.dev` and `config/dev.secret.exs`.
- `DATABASE_URL` is not set in your shell, `.env` or `.env.dev`.
- `config/dev.secret.exs`, if you have it, does not set another `Sanbase.Repo` host.
- No tunnel or port-forward sends the local Postgres port to a remote database.

The built-in safety check recognises only some remote hosts, and it cannot see a
tunnel.

```bash
cp -n .env.example .env.dev # safe local defaults, no VPN needed
mix deps.get
mix ecto.setup             # DROPS and recreates the local sanbase_dev database
bin/build_assets.sh        # CSS and JS for the admin panel and GraphiQL
iex -S mix phx.server      # http://localhost:4000
```

Then open:

- <http://localhost:4000/healthcheck>: an empty `200` response means the server is up.
- <http://localhost:4000/graphiql>: the GraphQL API explorer.
- <http://localhost:4000/admin>: the admin panel. See [Admin panel login](#admin-panel-login).

With the default `.env.dev` there is no ClickHouse connection, so the API runs
but queries for metric data fail. See
[Connecting to stage services](#connecting-to-stage-services-clickhouse-etc)
to get real data.

The sections below explain each step and what to do when one fails.

## Prerequisites

| Tool | Version | Notes |
|---|---|---|
| Elixir and Erlang/OTP | The versions in [`Dockerfile`](../Dockerfile), currently Elixir 1.20.5 on OTP 29.1.3. `mix.exs` needs at least Elixir 1.19. | [asdf](https://asdf-vm.com) is a common way to install them. |
| PostgreSQL | 17, at least 17.6 | The schema file uses a setting and a `psql` command that older versions reject. |
| pgvector | Any version that builds for your Postgres | See [postgres.md](postgres.md). |
| Node.js and npm | A current LTS | Only for building the assets. |
| C/C++ compiler, `cmake`, `make`, `git` | | Some dependencies compile native code. |
| ImageMagick | | Only for image uploads. |
| Rust | Stable | Only if a dependency has no precompiled binary for your machine. |

[`Dockerfile-dev`](../Dockerfile-dev) lists the same system packages for Debian.

You do **not** need ClickHouse, Kafka or any API key to start the server or run
the tests.

## Postgres

Install Postgres 17 for your OS and the pgvector extension ([postgres.md](postgres.md)).

The dev and test configurations connect to `localhost` as user `postgres` with
password `postgres`. Create that superuser once, in `psql`:

```sql
CREATE ROLE postgres WITH LOGIN SUPERUSER PASSWORD 'postgres';
```

To use another username or password, set it in `config/dev.secret.exs` and
`config/test.secret.exs`. Both files are ignored by git.

Then create the database:

```bash
mix ecto.setup
```

This **drops** the local `sanbase_dev` database, creates it again, loads the
schema from `priv/repo/structure.sql` and loads the metric registry from
`priv/metric_registry_dump/`. Run it only against a local database.

All schema changes are migrations. Create one with
`mix ecto.gen.migration add_x_to_y` and apply it with `mix ecto.migrate`, which
also updates `structure.sql`. Commit only the lines of `structure.sql` that
belong to your migration.

## Environment variables

`cp -n .env.example .env.dev` gives a working local setup.
[`.env.example`](../.env.example) documents every variable by section.

Things to know:

- `.env` and `.env.<mix_env>` are loaded on every dev and test start and
  **override** shell variables. `DATABASE_URL=... mix phx.server` does not win
  over a `DATABASE_URL` line in `.env.dev`.
- Leave `DATABASE_URL` unset for local work. The default configuration already
  points to the local database.
- An unquoted value is cut at the first `#`. Quote passwords.
- Keep only `KEY=VALUE` lines and comments in the file. A stray line with an `=`
  in it becomes a variable and can break things in ways that are hard to trace.

## Assets

```bash
bin/build_assets.sh
```

This installs the Tailwind and esbuild binaries and the npm packages, then
builds `priv/static/assets/app.css` and `app.js`. The built files are ignored by
git, so every new checkout or git worktree needs this once. While the server
runs, watchers rebuild the assets on change.

## Running sanbase

```bash
iex -S mix phx.server
```

This starts the Phoenix server with an IEx shell attached. It listens on port
4000. Use `PORT=4001 iex -S mix phx.server` for another port.

Locally the app runs every container type at once (`CONTAINER_TYPE=all`, the
default). In production one image runs as `web`, `admin`, `scrapers`, `signals`,
`queries` or `mcp`.

Off by default in dev, each turned on in `.env.dev`:

| What | Variable |
|---|---|
| ClickHouse connection | `CLICKHOUSE_REPO_ENABLED=true` and the URLs |
| Oban job queues | `OBAN_ENABLED=true` (and comment out `queues: false` in `config/dev.exs`) |
| Cron schedulers | `QUANTUM_SCHEDULER_ENABLED=true` |
| Real Kafka | `REAL_KAFKA_ENABLED=true` (starts `:brod`; to send messages, also change `Sanbase.KafkaExporter`'s `:producer` in `config/dev.exs`) |

## Admin panel login

1. Open <http://localhost:4000/admin_auth/login> and enter any
   `@santiment.net` email with at least 3 characters before the `@`. In dev this logs you in directly: no email is sent
   and the user is created if it does not exist.
2. A new local database has no roles, so the first visit to `/admin` says you
   need an Admin Panel role. Create the roles and grant yourself Owner in the
   IEx shell of the running server:

   ```elixir
   for role <- Sanbase.Accounts.Role.all() do
     Sanbase.Repo.insert!(role, on_conflict: :nothing, conflict_target: :id)
   end

   user = Sanbase.Repo.get_by!(Sanbase.Accounts.User, email: "you@santiment.net")
   Sanbase.Accounts.UserRole.create(user.id, Sanbase.Accounts.Role.admin_panel_owner_role_id())
   ```

3. Reload <http://localhost:4000/admin>.

## Seed data (optional)

A new database has the schema and the metric registry, and no other rows. Stop
the local server first, or put `PORT=4001` in front of each command: the scripts
start the whole app, which listens on the same port.

```bash
mix run priv/repo/seed_plans_and_products.exs   # billing products and plans
mix run priv/repo/seeds.exs                     # a few projects and users
mix run lib/mix/seeds/seeds.exs                 # fake users, insights, watchlists, alerts
```

`lib/mix/seeds/seeds.exs` works without ClickHouse when `.env.dev` has
`CLICKHOUSE_REPO_ENABLED=false` (the default). If you turned ClickHouse on in
`.env.dev`, disable it there rather than in the shell, since `.env.dev`
overrides shell variables. The seed scripts refuse to run when the configured
database host is not `localhost`. They do not check the live server, so a tunnel
or port-forward to a remote database passes: close it before you run them.

> After `seed_plans_and_products.exs`, you can sync the products with Stripe.
> Put your Stripe test credentials in `.env.dev` and run in IEx:
>
> ```elixir
> Sanbase.Billing.sync_products_with_stripe()
> ```

## Running the tests

The tests need only the local Postgres. Calls to every other database and
service are mocked.

```bash
mix test test/path/to_test.exs       # one file
mix test test/path/to_test.exs:42    # one test
mix test --failed                    # rerun failures
./test_parallel.sh                   # the full suite in 4 partitions, like CI
./test_parallel.sh 4 --recreate-db   # the same, after a schema change
```

`mix test` creates the `sanbase_test` database and loads the schema and the
seeds by itself. It does not reload the schema of a database that already
exists, so after a migration recreate the test database:

```bash
MIX_ENV=test mix do ecto.drop, ecto.create, ecto.load
```

To keep a second checkout or branch from sharing the test database, give it its
own: `MIX_TEST_PARTITION=77 mix test ...` uses `sanbase_test77`.

## Connecting to stage services (ClickHouse, etc.)

To work with real metric data, connect the local app to the stage ClickHouse.
Follow the [Getting Started Guide](https://github.com/santiment/devops/wiki/Getting-Started)
(internal) to set up the WireGuard VPN. Then, in `.env.dev`, uncomment the
ClickHouse lines of section 2 of [`.env.example`](../.env.example) and put in
the password:

```bash
CLICKHOUSE_REPO_ENABLED=true
CLICKHOUSE_DATABASE_URL="ecto://sanbase:<password>@clickhouse-proxy.stage.san:30901/default"
```

Section 3 of `.env.example` has the other stage services (Metricshub, Tech
Indicators, Kafka). `*.stage.san` hosts resolve only over the VPN.

### Using the stage Postgres

Postgres usually runs locally, which keeps migrations and schema changes fast
and safe. When a task does not write to the database or change its schema, a
developer can point the local app at the stage Postgres instead. It has many
users, insights and projects, so API changes can be tried on realistic data.

Be careful with it:

- Every login, mix task and migration you run then writes to stage.
- `.env.dev` overrides the shell, so the stage `DATABASE_URL` stays in effect
  until you remove the line. Remove it when you are done.
- The `database_safety` mix task only recognises some hosts. Passing it does not
  prove that the database is local.
- AI agents must never run anything against a stage or production database. See
  [AGENTS.md](../AGENTS.md).

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| Admin pages have no styling | `app.css` was never built. Run `bin/build_assets.sh` and restart the server. On macOS the downloaded Tailwind binary can have an invalid code signature and get killed (`mix tailwind default exited with 137`); the script re-signs it. |
| `crc32cer`: CMake "does not contain a CMakeLists.txt file" | A git submodule of the dependency was not fetched. See [COMPILATION_HELP.md](../COMPILATION_HELP.md). |
| `mix ecto.setup` fails while loading the schema with `unrecognized configuration parameter "transaction_timeout"` | Postgres is older than 17. |
| `mix ecto.setup` fails while loading the schema with `invalid command \restrict` | `psql` is older than 17.6. Update Postgres 17 to its latest minor version. |
| `mix ecto.setup` fails with "the database server address ... is not local" | Postgres runs in Docker. The metric registry is loaded only into a Postgres that runs directly on this machine. |
| A `mix run` or `mix load_test.*` command fails with `eaddrinuse` | The local server already uses the port. Stop it, or put `PORT=4001` in front of the command. |
| `mix ecto.setup` fails on the `vector` extension | pgvector is not installed. See [postgres.md](postgres.md). |
| `/admin` says you need an Admin Panel role | See [Admin panel login](#admin-panel-login). |
| Oban jobs never run | Oban is off in dev and its queues are disabled in `config/dev.exs`. Set `OBAN_ENABLED=true` in `.env.dev` and comment out the `queues: false` lines in `config/dev.exs`. |
| Many tests fail in a way unrelated to your change | The shared `sanbase_test` database has rows or a schema left by another branch. Recreate it, or use a fresh `MIX_TEST_PARTITION`. |
| A `*.stage.san` host does not resolve or refuses the connection | The VPN is off. |
| The login page reloads forever, or cookies are rejected | Look for a malformed line in `.env.dev`. |
| A setting from the shell has no effect | `.env.dev` has the same variable and overrides it. |

More in [debugging-tips.md](debugging-tips.md).

## Useful shell aliases

Typing the full commands gets tedious. These go in `~/.zshrc` or `~/.bashrc`:

```bash
# Keep IEx history between sessions
export ERL_AFLAGS="-kernel shell_history enabled"

alias im='iex -S mix'
alias imps='PORT=4000 iex --cookie mycookie --sname sanbase -S mix phx.server'
alias imps2='PORT=4001 iex --cookie mycookie --sname sanbase2 -S mix phx.server'
alias mc='mix compile'
alias mt='mix test'
alias mtf='mix test --failed'
alias mf='mix format'
alias mdg='mix deps.get'
alias mdc='mix deps.compile'
alias mtdb='MIX_ENV=test mix do ecto.drop, ecto.create, ecto.load'
alias ecto-migrate='mix ecto.migrate && mtdb'
alias ecto-rollback='mix ecto.rollback && mtdb'
```

- `im` and `imps`: `iex -S mix` and `iex -S mix phx.server`. The `--sname` and
  `--cookie` flags let [Livebook](../livebooks/README.md) attach to the running node.
- `imps2`: a second server on port 4001, for example from another worktree.
- `mtdb`: recreates the test database from `priv/repo/structure.sql` after a
  schema change.
- `ecto-migrate` and `ecto-rollback`: run the migration against dev (updating
  `priv/repo/structure.sql`) and reload the test database from it.

# sanbase2

## What is this?

This is the source code of the Santiment backend. It serves the public GraphQL
API at https://api.santiment.net/graphiql, and also runs the alerts, the
scrapers, the admin panel and the MCP servers.

## Quick start

You need Elixir, PostgreSQL 17 (17.6 or newer) with pgvector, and Node.js.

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
bin/build_assets.sh
iex -S mix phx.server      # http://localhost:4000/graphiql
```

The [local development guide](docs/sanbase-local-development.md) has the exact
versions, each step in detail, the admin panel login, the tests and a
troubleshooting table. Start there if a step fails.

Working with an AI coding agent? Point it at [AGENTS.md](AGENTS.md) and the
local development guide. Together they hold what it needs to set up, run and
change the project safely.

## Documentation

| Topic | File |
|---|---|
| Local setup, running, tests, troubleshooting | [docs/sanbase-local-development.md](docs/sanbase-local-development.md) |
| Environment variables | [.env.example](.env.example) |
| Rules and conventions for AI agents and contributors | [AGENTS.md](AGENTS.md) |
| Project structure | [docs/project-structure.md](docs/project-structure.md) |
| Adding metrics, the metric registry | [docs/adding-metrics-guide.md](docs/adding-metrics-guide.md), [docs/metric_registry/index.md](docs/metric_registry/index.md) |
| Admin panel, LiveView and frontend | [docs/liveview-guidelines.md](docs/liveview-guidelines.md) |
| Checks before opening a PR | [docs/development-tips.md](docs/development-tips.md) |
| Debugging crashes | [docs/debugging-tips.md](docs/debugging-tips.md) |
| Postgres and pgvector | [docs/postgres.md](docs/postgres.md) |
| Compilation problems | [COMPILATION_HELP.md](COMPILATION_HELP.md) |
| Memory monitoring: the `/admin/memory_stats` dashboard and the `MemDbg` console toolkit | [docs/memory-monitoring.md](docs/memory-monitoring.md) |
| GraphQL caching, request timeouts, load testing | [docs/graphql-caching.md](docs/graphql-caching.md), [docs/timeouts.md](docs/timeouts.md), [docs/load-testing.md](docs/load-testing.md) |
| MCP servers | [docs/mcp-connector.md](docs/mcp-connector.md), [docs/mcp-oauth.md](docs/mcp-oauth.md) |
| Alerts | [docs/technical_overview/alerts_internals.md](docs/technical_overview/alerts_internals.md), [docs/user-triggers-api.md](docs/user-triggers-api.md) |
| Livebook attached to a local node | [livebooks/README.md](livebooks/README.md) |

More topics are in the [docs](docs) directory.

## Why Open Source?

- We like open source and all of the dependencies used in this project are open source, too.
- There are not that many production open source Elixir projects out there. If this repository can help someone with pieces of code, inspiration or ideas, we will be happy.
- Santiment is a data-oriented company. This project cannot be run in isolation without the timeseries and relational databases with data. Open sourcing strikes a balance between helping the Elixir community and not revealing all of Santiment's secrets.

## Where is this used?

The API server powers a set of services:

- Sanbase - https://app.santiment.net
  - The website is the easiest way to consume the API as it does not require
    development skills. It is also the only place where many of the features are
    exposed, mainly those that require some UI to be usable:
    - Insights
    - Alerts
    - Watchlists
    - Screeners
    - User data
    - Trending words
    - Chart layouts
    - etc.
- Sanapi - https://api.santiment.net
  - Sanapi gives access to the raw GraphQL API and is aimed to users who have
    development skills.
- Sansheets - https://sheets.santiment.net
  - Sansheets is a Google Spreadsheet plugin that gives access to the data in
    the form of a spreadsheet by defining functions that can be invoked to fetch
    the data.
- Sanpy - https://github.com/santiment/sanpy
  - Sanpy is a python wrapper around the GraphQL API that makes it possible to
    fetch metrics in a few lines of code.

## Internal structure

One codebase and one Docker image run in several modes, chosen by the
`CONTAINER_TYPE` environment variable. Local development runs all of them at
once (`all`).

| Mode | What it runs |
|---|---|
| `web` | The GraphQL API. It exposes the scraped data, the data computed by other services, alerts management, user data and authentication, rate limiting per subscription plan, projects, insights, voting and comments. |
| `admin` | The admin panel. |
| `scrapers` | Scrapers that fetch prices and other data from external sources. |
| `signals` | Alerts: they watch the timeseries data and notify the user when a condition is met (the price rises by more than 10%, a given ETH wallet spends coins, etc.). |
| `queries` | The Discord bot and the Telegram Q&A bot. |
| `mcp` | The MCP servers. |

The data lives in two databases: Postgres for the app's own data and ClickHouse
for the metric data, which other services compute and this app only reads.

More in [docs/project-structure.md](docs/project-structure.md).

## Running the project

Run it natively, as the [local development guide](docs/sanbase-local-development.md)
describes. Only Postgres is required. ClickHouse, Kafka and the other internal
services (Metricshub, Tech Indicators) are optional and need the company VPN.

The project has 3 Dockerfiles:

- `Dockerfile` - The production image is built using it
- `Dockerfile-dev` - Used in development environment
- `Dockerfile-test` - Used in test environment

There is also a `Jenkinsfile` which describes how to run the project in Jenkins
using the `Dockerfile-test` to run tests and, if they succeed and the branch is
`master`, `Dockerfile` to build the image that will be used in production.

> The Docker Compose setup (`docker-compose.yaml` with `bin/server.sh`,
> `bin/setup.sh`, `bin/console.sh` and `bin/test.sh`) is out of date and does not
> work at the moment: it uses a Postgres version that cannot load the schema,
> and `bin/setup.sh` calls a mix task that no longer exists.

## Running the tests

The tests need only a local Postgres:

```bash
mix test test/path/to_test.exs   # one file
./test_parallel.sh               # the full suite in 4 partitions, like CI
```

See [Running the tests](docs/sanbase-local-development.md#running-the-tests).

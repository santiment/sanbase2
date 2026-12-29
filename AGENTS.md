# Sanbase backend: instructions for AI agents

Sanbase is Santiment's Elixir/Phoenix backend. It serves the public GraphQL API, runs scrapers and
alerts, hosts the admin panel and MCP servers, and integrates with Kafka, Stripe, Discord and Telegram.

**This repository is public.** Never put secrets, customer data, internal incident details or
descriptions of an unfixed vulnerability in code, tests, commits or PRs.

## Safety rules

- **Never run anything against a stage or production database.** That includes queries, migrations, mix tasks and booting the app. Give the command to a person instead.
- **Check the database host first.** `.env` and `.env.<mix_env>` override shell variables, and `.env.dev` or `config/*.secret.exs` may point `DATABASE_URL` or `CLICKHOUSE_*` at a remote host. Never print those lines: they contain credentials.
- In `.env` files an unquoted value is cut at `#`. Quote values that contain one, such as passwords.
- The `database_safety` task guards `mix test`, the aliased `mix ecto.*` tasks and `mix load_test.*`. It does **not** guard `mix run`, `iex -S mix`, `mix phx.server` or `mix ecto.dump`. It checks only the Postgres host, only for `amazonaws`, and does nothing when `MIX_ENV=prod`, so a pass does not prove that the database is local.
- `mix ecto.setup` **drops** the database. Run it only on a local one.
- Commit, push or open a PR only when asked.

## Before you say you are done

There is no `mix precommit` alias. Run:

```bash
mix format
mix compile                     # no new warnings
mix credo                       # no new issues in the files you changed
mix test test/path/to_test.exs  # the tests your change affects
```

Run the full suite with `./test_parallel.sh` for wide changes. Report what you ran and what you did not.

**Update the docs in the same change.** Search `README.md`, `AGENTS.md`, `docs/` and `.env.example` for what you touched:

- A new, renamed or removed environment variable: `.env.example`.
- Setup steps, mix aliases, scripts in `bin/` or required tool versions: `docs/sanbase-local-development.md` and the commands in this file.
- A file, module or function that you move, rename or delete: every living doc and comment that names it (`grep -rn --exclude-dir=superpowers "OldName" README.md AGENTS.md docs lib`; leave historical design specs under `docs/superpowers/` alone).
- Behavior that a doc describes: that doc.

Keep the diff small: no unrelated refactoring, no comments that repeat the code, no near-duplicate tests.

## Working style

- When debugging, start from the reported symptom and the exact input. Don't open with generic causes.
- When editing documentation, never remove existing content silently. List what goes and ask first (updating stale references for code you just changed is fine).

## Commands

```bash
mix test test/path/to_test.exs:42   # one test
mix test --failed                   # rerun failures
./test_parallel.sh                  # full suite in 4 partitions, like CI
./test_parallel.sh 4 --recreate-db  # the same, after a schema change
MIX_TEST_PARTITION=77 mix test ...  # separate test database, e.g. for a second worktree
mix ecto.gen.migration add_x_to_y   # always generate migrations
mix help Enum.at                    # docs of a task, module or function
iex -S mix phx.server               # local server on port 4000
bin/build_assets.sh                 # rebuild the admin CSS and JS
```

## Where things are

| Path | What |
|---|---|
| `lib/sanbase/` | Business logic, one directory per context |
| `lib/sanbase/application/` | Supervision trees, one per container type |
| `lib/sanbase_web/graphql/` | Schema (`schema/queries`, `schema/types`), `resolvers`, `middlewares`, `cache`, `dataloader` |
| `lib/sanbase_web/live/`, `lib/sanbase_web/generic_admin/` | LiveViews (admin and public) and generated admin resource pages |
| `lib/sanbase/clickhouse/metric/` | Metric adapter and SQL for ClickHouse metrics |
| `lib/sanbase/metric/` | Metric dispatch and the metric registry |
| `lib/sanbase/billing/` | Plans, subscriptions and access rules |
| `lib/sanbase/mcp/` | MCP servers and tools |
| `test/support/` | Case templates, factories, mocks |

## Architecture

- **Container types.** One image runs as `web`, `admin`, `scrapers`, `signals` (alerts), `queries` or `mcp`, chosen by `CONTAINER_TYPE`; development uses `all`. A process or repo you need may not be started in every type: check `lib/sanbase/application/`.
- **Two databases.** `Sanbase.Repo` is Postgres and holds the app's own data. `Sanbase.ClickhouseRepo` is ClickHouse: other services write the metric data and this app only reads it. SQL written by users runs through per-plan read-only repos such as `Sanbase.ClickhouseRepo.FreeUser`.
- **Metrics** are defined in the metric registry, a Postgres table managed in the admin panel, or in code by an adapter such as `Sanbase.SocialData.MetricAdapter`. The JSON files in `priv/metric_registry_dump/` are a dump that seeds local and test databases; editing them does not change production. Registry changes go through change requests, not direct table writes.
- **Access** depends on product (SanAPI or Sanbase), plan, and the status and version of the metric. Use the shared functions in `lib/sanbase/billing/`, never a hard-coded plan name.
- **GraphQL requests** pass `AuthPlug` (JWT, API key or basic auth), `ContextPlug` (user, product, permissions) and `RequestHaltPlug` (rate limits) before the resolvers. Batch N+1 loads with the Dataloader sources in `lib/sanbase_web/graphql/dataloader/`.
- **Events.** Contexts emit events through `Sanbase.EventBus`; subscribers handle side effects asynchronously.

### GraphQL caching

`cache_resolve` shares a result between all callers with the same key. If the result depends on
anything besides the arguments and the parent, add the matching option, such as
`include_subscription_in_key: true` or `include_user_id_in_key: true`. Without it the resolver runs as
an anonymous FREE caller. Never cache user-specific data under a shared key, and never put whole
structs in a key.

## Elixir

- Use `Req` for new HTTP code. `HTTPoison` and `Tesla` remain in older modules; don't add new uses, and don't migrate old ones as a side effect.
- Don't run `mix deps.clean --all` without a good reason: it is almost never needed.
- Don't add dependencies unless asked. Use the standard library for dates in new code, although older code uses `Timex`.
- One module per file. Nested modules can cause cyclic compile-time dependencies.
- Use `with` to chain `{:ok, _}` / `{:error, _}` steps.
- Never call `String.to_atom/1` on user input.
- Predicates end in `?`. Keep `is_` for guards.
- For concurrent work use `Task.async_stream/3` or `Sanbase.Parallel` (runs under `Sanbase.TaskSupervisor`, supports `:request_context` propagation and `on_timeout: :drop`). Set the timeout explicitly.

## Ecto and migrations

- Preload associations that templates and resolvers use.
- Read changeset fields with `Ecto.Changeset.get_field/2`.
- Fields set by the code, such as `user_id`, must not be in `cast`. Set them explicitly.
- Deploying a migration must not change behavior until something is configured. Give new columns a default that keeps the current behavior.
- `mix ecto.migrate` dumps the whole local database into `priv/repo/structure.sql`. Commit only the lines that belong to your migration.

## Tests

- Tests must pass alone and in any order. A regression test must fail on the old code.
- Build data with `Sanbase.Factory`. Plans, products, roles and the metric registry are already seeded by `test/test_seeds.exs`; don't insert them again.
- **Mocks:**
  - ClickHouse queries: `Sanbase.Mock.prepare_mock2(&Sanbase.ClickhouseRepo.query/3, ...)` (or `prepare_mock/4`) with `run_with_mocks`, or `Sanbase.ClickhouseFake.with_stub/2` to inspect SQL/args. Async-safe in `DataCase` and `ConnCase` (falls back to meck in plain `ExUnit.Case`).
  - Modules in `@copied_modules` in `test/support/mimic_helpers.ex`: `Mimic.stub/3`, or `stub_mocks/1` and `with_stubs/2` from `Sanbase.MimicHelpers`. Works in async tests. Never mock these with `with_mock` or `with_mocks`.
  - Anything else: `Sanbase.Mock`, with `async: false`.
- Start processes with `start_supervised!/1`.
- Don't wait with `Process.sleep/1` or poll `Process.alive?/1`. Monitor the process and assert on `:DOWN`, call `:sys.get_state/1` (`render(view)` for a LiveView), or use `Sanbase.TestHelpers.eventually/2`.

## Phoenix and LiveView

Read [docs/liveview-guidelines.md](docs/liveview-guidelines.md) before editing LiveViews, templates,
CSS or JS. The rules broken most often:

- The app layout is applied automatically. Don't wrap templates in `<Layouts.app>`.
- Router `scope` blocks already prefix the module alias. Don't repeat it in the route.
- Build forms with `to_form/2`, `<.form for={@form} id="...">` and `<.input>`.
- Give forms, buttons and other key elements a unique DOM id, and use it in tests with `element/2` and `has_element?/2`.

## More documentation

| Topic | File |
|---|---|
| Local setup | [docs/sanbase-local-development.md](docs/sanbase-local-development.md) |
| Adding metrics, metric registry | [docs/adding-metrics-guide.md](docs/adding-metrics-guide.md), [docs/metric_registry/index.md](docs/metric_registry/index.md) |
| Request timeouts | [docs/timeouts.md](docs/timeouts.md) |
| GraphQL cache internals | [docs/graphql-caching.md](docs/graphql-caching.md) |
| MCP OAuth and public connector | [docs/mcp-oauth.md](docs/mcp-oauth.md), [docs/mcp-connector.md](docs/mcp-connector.md) |
| Alerts | [docs/technical_overview/alerts_internals.md](docs/technical_overview/alerts_internals.md) |
| Debugging crashes | [docs/debugging-tips.md](docs/debugging-tips.md) |

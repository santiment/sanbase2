{:ok, _} = Application.ensure_all_started(:ex_machina)
:erlang.system_flag(:backtrace_depth, 20)

{:ok, _} = Finch.start_link(name: Anubis.Finch, pools: %{default: [size: 15]})

# TEST_MAX_CASES overrides how many test modules run at once (e.g. to measure CI
# partitions that share one machine's CPU).
max_cases =
  case System.get_env("TEST_MAX_CASES") do
    nil -> System.schedulers_online() * 2
    value -> String.to_integer(value)
  end

# capture_log: logs a test emits are printed only when that test fails, so expected
# errors (a stubbed service being down, retries, ...) do not flood the output. Only
# warnings and errors are kept: the default Logger level is :debug, and a failing
# test's report would otherwise hold every request and query logged meanwhile.
ExUnit.configure(
  # metricshub_live tests call a live metricshub server. Run them with `--only metricshub_live`
  exclude: [metricshub_live: true],
  max_cases: max_cases,
  capture_log: [level: :warning]
)

# What the VM sees of the machine. In CI, 4 partitions share one node's CPU.
IO.puts(
  "ExUnit: max_cases=#{max_cases} schedulers_online=#{System.schedulers_online()} " <>
    "cpu_quota=#{inspect(:erlang.system_info(:cpu_quota))}"
)

# Set test environment variable for OpenAI to prevent runtime errors
System.put_env("OPENAI_API_KEY", "test-key-for-testing")

Mox.defmock(Sanbase.Notifications.MockDiscordClient, for: Sanbase.Notifications.DiscordBehaviour)

Mox.defmock(Sanbase.Notifications.MockEmailClient,
  for: Sanbase.Notifications.EmailClientBehaviour
)

Mox.defmock(Sanbase.Email.MockMailjetApi, for: Sanbase.Email.MailjetApiBehaviour)

# Mock for OpenAI Client
Mox.defmock(Sanbase.AI.MockOpenAIClient, for: Sanbase.AI.OpenAIClientBehaviour)

# Set the mock clients in the application environment
Application.put_env(:sanbase, :discord_client, Sanbase.Notifications.MockDiscordClient)
Application.put_env(:sanbase, :mailjet_api, Sanbase.Email.MockMailjetApi)
Application.put_env(:sanbase, :openai_client, Sanbase.AI.MockOpenAIClient)

# Releases run in embedded mode and load all modules at boot, so all atoms they
# contain exist. Tests load modules lazily, so code relying on
# String.to_existing_atom/1 (like Sanbase.Alert.StructMapTransformation) would
# fail or pass depending on the order in which the tests run.
for module <- Application.spec(:sanbase, :modules), do: Code.ensure_loaded!(module)

# Modules tests stub with Mimic instead of meck (list in Sanbase.MimicHelpers).
# Mimic copies a module once and keeps stubs per test (private mode) or per sync
# test (global mode), so tests stubbing these modules can run async.
Sanbase.MimicHelpers.copy_modules()

ExUnit.start()
Faker.start()

# Per-test namespaces for the app-wide caches, see Sanbase.TestCacheScope
:ok = Sanbase.TestCacheScope.init()

# Per-test ClickHouse answers without meck, see Sanbase.ClickhouseFake
:ok = Sanbase.ClickhouseFake.start()

Ecto.Adapters.SQL.Sandbox.mode(Sanbase.Repo, :manual)

# Nothing listens on port 1. Without this the agent base URL falls back to the dev
# default (127.0.0.1:2024) whenever a test has not set one, and a runner's request task
# that outlives its test (it is unlinked) would create threads on a developer's LIVE
# agent server. Tests that need a server point base_url at their own fake one.
Application.put_env(
  :sanbase,
  Sanbase.DeepResearch,
  Keyword.put(
    Application.get_env(:sanbase, Sanbase.DeepResearch, []),
    :base_url,
    "http://127.0.0.1:1"
  )
)

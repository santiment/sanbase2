import Config

# We don't run a server during test. If one is required,
# you can enable the server option below.

config :phoenix, :stacktrace_depth, 20

config :sanbase,
  available_slugs_module: Sanbase.DirectAvailableSlugs

config :sanbase, Sanbase.EventBus,
  extra_subscribers: [
    Sanbase.EventBus.NoopSubscriber
  ],
  disabled_subscribers: [
    Sanbase.EventBus.KafkaExporterSubscriber,
    Sanbase.EventBus.BillingEventSubscriber,
    Sanbase.EventBus.MetricRegistrySubscriber,
    Sanbase.EventBus.NotificationsSubscriber,
    Sanbase.EventBus.AppNotificationsSubscriber,
    Sanbase.EventBus.UserEventsSubscriber
  ]

config :sanbase, Sanbase, url: {:system, "SANBASE_URL", ""}

config :sanbase, Sanbase.Billing.Plan.MetricVersionAccess, enforce: true

config :sanbase, SanbaseWeb.Prometheus, disabled: true

test_port =
  case System.get_env("MIX_TEST_PARTITION") do
    nil -> 4001
    partition -> 4001 + String.to_integer(partition)
  end

config :sanbase, SanbaseWeb.Endpoint,
  http: [port: test_port],
  server: true,
  website_url: {:system, "WEBSITE_URL", "http://localhost:#{test_port}"},
  backend_url: {:system, "BACKEND_URL", "http://localhost:#{test_port}"}

config :ex_aws,
  access_key_id: "test_id",
  secret_access_key: "test_secret",
  region: "eu-central-1"

config :sanbase, Sanbase.PresignedS3Url.S3,
  access_key_id: "test_id",
  secret_access_key: "test_secret"

config :sanbase, Sanbase.Messaging.Insight, enabled: "false"

# No debug logs in tests (mostly one line per SQL query): a failing test's
# captured logs would be flooded, also in tests tagged `capture_log: true`, which
# keep every level. Tests that need debug logs raise the level themselves.
config :logger, level: :info

# Print only warnings and errors during test. Do not log JSON in tests.
config :logger, :console,
  format: "$time $metadata[$level] $message\n",
  level: :warning

config :sanbase, Sanbase.RepoReader, projects_data_endpoint_secret: "no_secret"

config :sanbase, Sanbase.ApiCallLimit,
  quota_size: 5,
  quota_size_max_offset: 5

config :sanbase, Sanbase.Accounts.Interaction,
  interaction_cooldown_seconds: 0,
  datetime_module: Sanbase.Interaction.DateTime

# Mockery.Macro.mockable/2 returns its proxy in tests. Detecting the test env
# through Mix.env/0 is deprecated.
config :mockery, enable: true

# Test adapter that allows mocking
config :tesla, adapter: Tesla.Mock

# The logger is causing issues with mocking otherwise. Not really sure why
config :tesla, Tesla.Middleware.Logger, debug: false

config :sanbase, Sanbase.KafkaExporter, producer: Sanbase.InMemoryKafka.Producer

config :sanbase, Sanbase.EventBus.KafkaExporterSubscriber,
  buffering_max_messages: 0,
  can_send_after_interval: 0,
  kafka_flush_timeout: 0

config :sanbase, Sanbase.EventBus.MetricRegistrySubscriber,
  metric_registry_change_handler:
    {Sanbase.EventBus.MetricRegistrySubscriber, :on_metric_registry_change_test_env},
  metric_tag_change_handler:
    {Sanbase.EventBus.MetricRegistrySubscriber, :on_metric_tag_change_test_env}

config :sanbase, Sanbase.ExternalServices.RateLimiting.Server,
  implementation_module: Sanbase.ExternalServices.RateLimiting.TestServer

config :sanbase, Sanbase.ExternalServices.RateLimiting.PriorityServer, bypass: true

config :sanbase, Sanbase.Metric.Registry.ChangeSuggestion, debug_applying_changes: true

# Default-off in test. Tests that need the real RehydratingCache path (e.g.
# `project_available_metrics_test.exs`) flip this back to true in their `setup`
# block and start a per-test `Sanbase.Cache.RehydratingCache.Supervisor` via
# `start_supervised!`.
config :sanbase, :use_rehydrating_cache, false

# Run Subscription.maybe_cancel_async synchronously so the sandbox-owning test
# process owns the DB checkout. Async Task outlives the test and crashes with
# `owner ... exited` when it tries to query after sandbox teardown.
config :sanbase, :subscribe_cancel_async?, false

# Repo connections per test VM. TEST_POOL_SIZE sets it; without it:
#
#   * a partitioned run (MIX_TEST_PARTITION set) uses 6 (5 async modules per
#     partition): the 4 local partitions of test_parallel.sh share the
#     machine's CPUs and its Postgres, and more concurrency made them slower
#     (the Jenkinsfile sets TEST_POOL_SIZE=20: each CI partition has its own
#     machine and Postgres);
#   * a plain `mix test` is the only VM, so it uses 20.
#
# Every running async test module holds one connection for its whole run (the
# sandbox owner), and nothing else checks one out (the sandbox is in :manual
# mode, and the sync modules run after the async ones). So ExUnit runs
# pool_size - 1 async modules at once (test_helper.exs reads :test_max_cases),
# keeping one connection spare. More concurrent modules than connections make
# tests queue for one and fail with a queue_timeout on a loaded machine.
test_pool_size =
  cond do
    pool_size = System.get_env("TEST_POOL_SIZE") -> String.to_integer(pool_size)
    System.get_env("MIX_TEST_PARTITION") -> 6
    true -> 20
  end

config :sanbase, :test_max_cases, max(test_pool_size - 1, 1)

# Postgrex caches the database's types per database and keeps the cache for 3
# minutes after the last connection closes. On a fresh database `mix test` runs
# `ecto.load --skip-if-loaded`, whose check connects before the schema exists
# and caches only the built-in types. The test run then reuses that cache and
# loads the enum types on first use, while many async tests run queries at
# once; a query can then fail with "type `subscription_type` can not be handled
# by the types module". Drop the cache once its connections close, so the test
# run loads every type when it connects.
config :postgrex, :type_server_reap_after, 0

# Configure postgres database
config :sanbase, Sanbase.Repo,
  pool: Ecto.Adapters.SQL.Sandbox,
  username: "postgres",
  password: "postgres",
  database: "sanbase_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool_size: test_pool_size,
  ssl: false

config :sanbase, Sanbase.ClickhouseRepo,
  clickhouse_repo_enabled?: false,
  pool: Ecto.Adapters.SQL.Sandbox,
  database: "sanbase_test",
  pool_size: 1

clickhouse_read_only_opts = [
  clickhouse_repo_enabled?: false,
  pool: Ecto.Adapters.SQL.Sandbox,
  database: "sanbase_test",
  pool_size: 1
]

config :sanbase, Sanbase.ClickhouseRepo.ReadOnly, clickhouse_read_only_opts
config :sanbase, Sanbase.ClickhouseRepo.FreeUser, clickhouse_read_only_opts
config :sanbase, Sanbase.ClickhouseRepo.SanbaseProUser, clickhouse_read_only_opts
config :sanbase, Sanbase.ClickhouseRepo.SanbaseMaxUser, clickhouse_read_only_opts
config :sanbase, Sanbase.ClickhouseRepo.BusinessProUser, clickhouse_read_only_opts
config :sanbase, Sanbase.ClickhouseRepo.BusinessMaxUser, clickhouse_read_only_opts

config :sanbase, Sanbase.Accounts.Hmac, secret_key: "Non_empty_key_used_in_tests_only"

config :sanbase, Sanbase.Accounts.User.UniswapStaking, retry_delays_ms: [0, 0]

config :sanbase, Sanbase.ExternalServices.Coinmarketcap, sync_enabled: false

config :sanbase, Sanbase.ExternalServices.Etherscan.RateLimiter,
  scale: 1000,
  limit: 5,
  time_between_requests: 1000

config :sanbase, Sanbase.ExternalServices.Coinmarketcap.TickerFetcher, sync_enabled: false

config :sanbase, SanbaseWeb.Graphql.AuthPlug,
  basic_auth_username: "user",
  basic_auth_password: "pass"

config :sanbase, Sanbase.InternalServices.Ethauth, url: "http://localhost"

config :waffle,
  storage: Waffle.Storage.Local,
  storage_dir: "/tmp/sanbase/filestore-test/",
  # Note: without using storage_dir_prefix: "/", a local "tmp/..." dir is used instead of "/tmp/..."
  storage_dir_prefix: "/"

config :sanbase, SanbaseWeb.Plug.VerifyStripeWebhook, webhook_secret: "stripe_webhook_secret"
config :sanbase, SanbaseWeb.MailjetController, webhook_secret: "test_mailjet_secret"

config :sanbase, Sanbase.Alert, email_channel_enabled: {:system, "EMAIL_CHANNEL_ENABLED", "true"}

config :sanbase, Oban.Scrapers,
  name: :oban_scrapers,
  testing: :manual

config :sanbase, Oban.Web,
  name: :oban_web,
  testing: :manual

config :sanbase, Oban.Admin,
  name: :oban_admin,
  testing: :manual

config :sanbase, Sanbase.Cryptocompare.Price.HistoricalScheduler,
  enabled?: {:system, "CRYPTOCOMPARE_HISTORICAL_OHLCV_PRICES_SCHEDULER_ENABLED", "true"}

config :sanbase, Sanbase.Hyperliquid.Bbo.WebsocketScraper,
  enabled?: "false",
  coalesce_window_ms: "1000"

# Never reach out to Hyperliquid to verify coins during tests.
config :sanbase, Sanbase.Hyperliquid.Bbo.CoinUniverse, verify_on_write?: "false"

# So the router can read it compile time
System.put_env("TELEGRAM_ENDPOINT_RANDOM_STRING", "random_string")

config :sanbase, Sanbase.Telegram,
  bot_username: "SantimentAlertsBotTest",
  telegram_endpoint: "random_string",
  token: "token"

# Increase the limits in test env so they are not hit unless
# the limit is intentionally lowered by using Application.put_env
config :sanbase, Sanbase.Comment,
  creation_limit_hour: 1000,
  creation_limit_day: 1000,
  creation_limit_minute: 1000

# Increase the limits in test env so they are not hit unless
# the limit is intentionally lowered by using Application.put_env
config :sanbase, Sanbase.Insight.Post,
  creation_limit_hour: 1000,
  creation_limit_day: 1000,
  creation_limit_minute: 1000

# Increase the limits in test env so they are not hit unless a test
# intentionally lowers them via Application.put_env on Sanbase.MCP.Restrictions.
config :sanbase, Sanbase.MCP.Restrictions,
  global: %{
    free: %{minute: 10_000, hour: 10_000, day: 10_000, month: 10_000},
    pro: %{minute: 10_000, hour: 10_000, day: 10_000, month: 10_000},
    max: %{minute: 10_000, hour: 10_000, day: 10_000, month: 10_000}
  },
  combined_trends: %{
    free: %{minute: 10_000, hour: 10_000, day: 10_000, month: 10_000},
    pro: %{minute: 10_000, hour: 10_000, day: 10_000, month: 10_000},
    max: %{minute: 10_000, hour: 10_000, day: 10_000, month: 10_000}
  }

# The memory collector GenServer must not run during tests; the modules are
# tested by calling them directly
config :sanbase, Sanbase.Monitoring.MemoryCollector, enabled: false

# Configure test environment for OpenAI client mocking
config :sanbase, :openai_client, Sanbase.AI.MockOpenAIClient

# Tests must never hit OpenAI for retrieval reranking. Tests that exercise
# rerank semantics should inject a stub reranker via opts.
config :sanbase, Sanbase.Knowledge.Reranker, default: Sanbase.Knowledge.Reranker.Noop

if(File.exists?("config/test.secret.exs")) do
  import_config "test.secret.exs"
end

# Chat and wallet login tests send many requests from 127.0.0.1; the rate limit has
# its own tests.
config :sanbase, SanbaseWeb.Graphql.Middlewares.PublicRateLimit,
  chat_message: [anonymous: [], authenticated: []],
  eth_login_challenge: [anonymous: [], authenticated: []]

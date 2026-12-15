import Config

if config_env() in [:dev, :test] do
  # In order to properly work while developing locally,
  # load the .env file before doing the configuration
  Sanbase.EnvConfigLoader.auto_load()
end

config :ueberauth, Ueberauth.Strategy.Google.OAuth,
  client_id: System.get_env("GOOGLE_OAUTH_CLIENT_ID"),
  client_secret: System.get_env("GOOGLE_OAUTH_CLIENT_SECRET")

config :ueberauth, Ueberauth.Strategy.Twitter.OAuth,
  consumer_key: System.get_env("TWITTER_OAUTH_CONSUMER_KEY"),
  consumer_secret: System.get_env("TWITTER_OAUTH_CONSUMER_SECRET")

config :sanbase, Sanbase.TemplateMailer,
  adapter: Swoosh.Adapters.Mailjet,
  api_key: System.get_env("MAILJET_API_KEY"),
  secret: System.get_env("MAILJET_API_SECRET")

# Mailjet list that the API-client onboarding email is triggered from. Defaults
# to the dev list; production must set MAILJET_API_BUSINESS_ONBOARDING_LIST_ID to
# the production list id so dev/stage never write to the production list.
#
# Mailjet list that users who accept marketing emails are subscribed to. There is
# no dev list, so it is unset by default (subscribe/unsubscribe calls no-op) and
# only production sets MAILJET_MARKETING_NEWSLETTER_LIST_ID (10331431).
config :sanbase, Sanbase.Email.MailjetApi,
  api_business_onboarding_list_id:
    System.get_env("MAILJET_API_BUSINESS_ONBOARDING_LIST_ID", "10331324"),
  marketing_newsletter_list_id: System.get_env("MAILJET_MARKETING_NEWSLETTER_LIST_ID")

# Launch cutoff for API Business onboarding list reconcile. Subscriptions with
# inserted_at before this datetime are never backfilled into the Mailjet list.
# Override with MAILJET_API_BUSINESS_ONBOARDING_SINCE when needed.
config :sanbase, Sanbase.Email.ApiBusinessOnboardingList,
  api_business_onboarding_since:
    System.get_env("MAILJET_API_BUSINESS_ONBOARDING_SINCE", "2026-07-22T00:00:00Z")

# Only used to delete a user's data, see Sanbase.Accounts.Deletion. The PostHog key is
# a personal API key with the `person:write` scope, not the public project key. The
# Google service account needs the Editor role on the Analytics properties; the value
# is its JSON key, plain or base64-encoded.
config :sanbase, Sanbase.PostHog,
  personal_api_key: System.get_env("POSTHOG_PERSONAL_API_KEY"),
  project_id: System.get_env("POSTHOG_PROJECT_ID"),
  host: System.get_env("POSTHOG_HOST", "https://eu.posthog.com")

config :sanbase, Sanbase.GoogleAnalytics,
  property_ids: System.get_env("GA_PROPERTY_IDS"),
  service_account_json: System.get_env("GA_SERVICE_ACCOUNT_JSON")

config :sanbase, Sanbase.SimpleMailer,
  adapter: Swoosh.Adapters.AmazonSES,
  region: "eu-west-1",
  access_key: System.get_env("AWS_SES_ACCESS_KEY_ID"),
  secret: System.get_env("AWS_SES_SECRET_ACCESS_KEY"),
  configuration_set: System.get_env("AWS_SES_CONFIGURATION_SET")

config :sanbase, SanbaseWeb.SESController, webhook_secret: System.get_env("SES_WEBHOOK_SECRET")

if mailjet_webhook_secret = System.get_env("MAILJET_WEBHOOK_SECRET") do
  config :sanbase, SanbaseWeb.MailjetController, webhook_secret: mailjet_webhook_secret
end

config :sanbase, Sanbase.SmartContracts.SanrNFT,
  alchemy_api_key: System.get_env("ALCHEMY_API_KEY")

# Deep research agent (LangGraph). The LiveView connects directly to the agent's
# HTTP/SSE API. Keys left unset fall back to the agent server's own .env defaults
# (per-run `configurable` only overrides what we send).
config :sanbase, Sanbase.DeepResearch,
  # No literal defaults here — unset means "fall back to the module attribute in
  # Sanbase.DeepResearch.Config", so each default has exactly one home.
  base_url: System.get_env("DRA_BASE_URL"),
  assistant_id: System.get_env("DRA_ASSISTANT_ID"),
  # Optional bearer token for the agent server (unset = no auth header).
  auth_token: System.get_env("DRA_AUTH_TOKEN"),
  # Shows the model-tier dropdown in the research UI.
  tiering_dropdown_enabled: System.get_env("DRA_TIERING_DROPDOWN_ENABLED") == "true",
  # Models are selected by tier NAME only (extra-low | low | mid | high) — the
  # models behind each name live in the agent's code (MODEL_TIERS in config.py).
  # Per-model env vars (DRA_RESEARCH_MODEL etc.) are no longer honored anywhere.
  model_tier: System.get_env("DRA_MODEL_TIER"),
  openrouter_api_key: System.get_env("OPENROUTER_API_KEY"),
  tavily_api_key: System.get_env("TAVILY_API_KEY"),
  # Catalog of MCP servers the research UI can connect to. Each entry:
  # %{key, label, url, auth}, where auth says how THAT server authenticates —
  # :santiment_apikey (only ours accepts a Santiment key), :bearer (with a
  # token: field) or :none. Add more entries (local or remote) here — no code
  # changes needed. See Sanbase.DeepResearch.McpServers.
  mcp_servers: [
    %{
      key: "santiment",
      label: "Santiment",
      url: System.get_env("DRA_MCP_URL", "http://localhost:4000/mcp"),
      auth: :santiment_apikey,
      # Dev override: send this fixed key instead of the logged-in user's key.
      # Needed when a local UI points at a remote MCP (the local user's key is
      # unknown to the remote DB). Unset (the default) = current user's key.
      apikey_override: System.get_env("DRA_MCP_APIKEY")
    }
  ]

# CSV string of extra emails to treat as "team members" in the MCP admin
# views. The @santiment.net domain is excluded unconditionally; this
# variable lets us add gmail/personal accounts of teammates.
config :sanbase, Sanbase.MCP.ToolInvocation, team_emails: System.get_env("MCP_TEAM_EMAILS", "")

kafka_url = System.get_env("KAFKA_URL", "blockchain-kafka-kafka")
kafka_port = System.get_env("KAFKA_PORT", "9092")
kafka_enabled = System.get_env("REAL_KAFKA_ENABLED", "true")

kafka_endpoints =
  if kafka_enabled == "true" do
    # Locally KAFKA_PORT can be '30911, 30912, 30913'
    kafka_port
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.map(fn port ->
      {kafka_url, String.to_integer(port)}
    end)
  else
    []
  end

config :brod,
  clients: [
    kafka_client: [
      endpoints: kafka_endpoints,
      auto_start_producers: true,
      # brod's default 3 x 500ms retries crash the producer during leader elections.
      # 10 x 1s keeps the total under the 30s KafkaExporter.flush/1 waits.
      default_producer_config: [max_retries: 10, retry_backoff_ms: 1_000]
    ]
  ]

config :langfuse_sdk,
  host: System.get_env("LANGFUSE_HOST"),
  secret_key: System.get_env("LANGFUSE_SECRET_KEY"),
  public_key: System.get_env("LANGFUSE_PUBLIC_KEY")

if backend_url = System.get_env("BACKEND_URL") do
  config :boruta, Boruta.Oauth, issuer: backend_url
end

if config_env() == :prod do
  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "localhost"
  port = String.to_integer(System.get_env("PORT") || "4000")
  parity_url = System.get_env("PARITY_URL")

  # Outermost layer of the timeout chain (see docs/timeouts.md).
  # web: cowboy 120s > async 105s > CH 85s. mcp: cowboy 180s > Anubis 150s.
  idle_timeout =
    if System.get_env("CONTAINER_TYPE") == "mcp", do: 180_000, else: 120_000

  config :sanbase, SanbaseWeb.Endpoint,
    url: [host: host, port: port],
    http: [
      :inet6,
      port: port,
      protocol_options: [
        max_header_name_length: 64,
        max_header_value_length: 8192,
        max_request_line_length: 16_384,
        max_headers: 100,
        idle_timeout: idle_timeout
      ]
    ],
    secret_key_base: secret_key_base,
    server: true,
    cache_static_manifest: "priv/static/cache_manifest.json",
    root: ".",
    version: Application.spec(:sanbase, :vsn),
    load_from_system_env: true,
    check_origin: [
      "//*.santiment.net",
      "//*.santiment.network",
      "//*.scorearena.ai",
      "//*.sanitize.page",
      "//*.sanbase-admin.stage.san",
      "//*.sanbase-admin.production.san"
    ]

  config :sanbase, Sanbase.Repo, ssl: [verify: :verify_none]

  db_url = System.get_env("DATABASE_URL")
  uri = URI.parse(db_url)
  [username, password] = String.split(uri.userinfo, ":")
  database = String.split(db_url, "/") |> List.last()

  config :libcluster,
    topologies: [
      postgres_topology: [
        strategy: Sanbase.Cluster.PostgresStrategy,
        config: [
          hostname: uri.host,
          username: username,
          password: password,
          database: database,
          port: 5432,
          parameters: [],
          ssl: [verify: :verify_none],
          channel_name: "sanbase_cluster"
        ]
      ]
    ]

  # See the comment in config/config.exs: the ethereumex HTTP client is Finch,
  # so the timeouts use the Finch/Mint option names.
  config :ethereumex,
    url: parity_url,
    http_options: [receive_timeout: 25_000],
    http_pool_options: %{default: [conn_opts: [transport_opts: [timeout: 25_000]]]},
    http_headers: [{"Content-Type", "application/json"}]

  git_commit = System.get_env("GIT_COMMIT")

  config :sentry,
    release: "sanbase:#{git_commit}",
    dsn: System.get_env("SENTRY_DSN"),
    environment_name: :prod,
    enable_source_code_context: true,
    root_source_code_path: File.cwd!(),
    tags: %{
      env: "production"
    },
    integrations: [
      oban: [
        # Capture errors:
        capture_errors: true,
        # Skip the failed attempts that are retried, for the workers listed there
        should_report_error_callback: &Sanbase.Sentry.ObanFilter.report?/2,
        # Monitor cron jobs:
        cron: [enabled: true]
      ]
    ]

  config :sanbase, Sanbase.Metric.Registry.Sync,
    sync_secret: System.get_env("METRIC_REGISTRY_SYNC_SECRET"),
    export_secret: System.get_env("METRIC_REGISTRY_EXPORT_SECRET")
end

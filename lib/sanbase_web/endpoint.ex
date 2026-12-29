defmodule SanbaseWeb.Endpoint do
  use Sentry.PlugCapture
  use Phoenix.Endpoint, otp_app: :sanbase
  use SanbaseWeb.Endpoint.ErrorHandler

  alias Sanbase.Utils.Config

  @session_options [
    store: :cookie,
    # 30 days
    max_age: 24 * 60 * 60 * 30,
    # Doesn't need to be a secret. Session cookies are signed by both secret_key_base and signing_salt
    # For reference: https://github.com/phoenixframework/phoenix/issues/2146
    signing_salt: "grT-As16"
  ]

  @websocket_allowed_origins [
    "//*.santiment.net",
    "//*.santiment.network",
    "//*.scorearena.ai",
    "//*.sanitize.page",
    "//*.sanbase-admin.stage.san",
    "//sanbase-admin.stage.san",
    "//*.sanbase-admin.production.san",
    "//sanbase-admin.production.san",
    "//localhost"
  ]

  socket("/socket", SanbaseWeb.UserSocket, websocket: [check_origin: @websocket_allowed_origins])

  socket("/live", Phoenix.LiveView.Socket,
    websocket: [
      connect_info: [
        session: {SanbaseWeb.LiveViewUtils, :session_options, [@session_options]}
      ],
      check_origin: @websocket_allowed_origins
    ]
  )

  # Serve at "/" the static files from "priv/static" directory.
  #
  # You should set gzip to true if you are running phoenix.digest
  # when deploying your static files in production.
  plug(Plug.Static,
    at: "/",
    from: :sanbase,
    gzip: false,
    only: SanbaseWeb.static_paths(),
    cache_control_for_etags: "public, max-age=86400, immutable"
  )

  # Prometheus /metrics endpoint
  plug(PromEx.Plug, prom_ex_module: SanbaseWeb.Prometheus)

  if Code.ensure_loaded?(Tidewave) do
    plug Tidewave
  end

  # Code reloading can be explicitly enabled under the
  # :code_reloader configuration of your endpoint.
  if code_reloading? do
    socket("/phoenix/live_reload/socket", Phoenix.LiveReloader.Socket)
    plug(Phoenix.CodeReloader)
    plug(Phoenix.LiveReloader)
  end

  plug(Plug.RequestId)
  # Real client IP behind Cloudflare. Before everything that reads conn.remote_ip.
  plug(SanbaseWeb.Plug.ClientIp)
  plug(SanbaseWeb.Plug.RequestContextPlug)
  # Logs like Plug.Logger but redacts the secrets embedded in some URL paths.
  plug(SanbaseWeb.Plug.RedactedLogger)

  # Reject compressed request bodies (`Content-Encoding: br`, `gzip`, ...) with 415 -
  # nothing in the stack decodes them. Header-only check, so it runs before every plug
  # that reads the body.
  plug(SanbaseWeb.Plug.RejectCompressedBody)

  # Before Plug.Parsers: it reads the request body, which can only be read once.
  plug(SanbaseWeb.Plug.VerifyStripeWebhook)

  # AWS SNS posts JSON with `Content-Type: text/plain`, which Plug.Parsers passes through
  # unparsed (pass: ["*/*"]). Rewritten to application/json, before Plug.Parsers, so SNS
  # webhooks are parsed.
  plug(SanbaseWeb.Plug.SnsContentType)

  # Deliberately bigger than the FileStore limit, which FileStore.validate/1 checks per file:
  # :file_length covers all files in a request, :length the parts kept in memory.
  parser_length =
    if System.get_env("CONTAINER_TYPE") in ["admin", "all"], do: 60_000_000, else: 15_000_000

  plug(
    Plug.Parsers,
    parsers: [
      :urlencoded,
      {:multipart, file_length: parser_length},
      :json,
      Absinthe.Plug.Parser
    ],
    pass: ["*/*"],
    json_decoder: Jason,
    # Room for the bigger report files uploaded via the admin panel - the file store allows
    # bigger files on the admin pod than on the web pod.
    length: parser_length
  )

  plug(Sentry.PlugContext)

  plug(Plug.MethodOverride)
  plug(Plug.Head)

  # Some things are configured at runtime in SanbaseWeb.Plug.SessionPlug.call
  plug(SanbaseWeb.Plug.SessionPlug, @session_options)

  plug(SanbaseWeb.Router)

  def website_url() do
    Config.module_get(__MODULE__, :website_url)
  end

  def project_url(slug) when is_binary(slug) do
    Path.join([frontend_url(), "charts?slug=#{slug}"])
  end

  def insight_url(insight_id) do
    website_url()
    |> Path.join("/insights/read")
    |> Path.join(to_string(insight_id))
  end

  def sonar_url() do
    website_url()
    |> Path.join("alerts")
  end

  def my_alerts_url() do
    sonar_url()
    |> Path.join("my-alerts")
  end

  def trending_word_url(word) when is_binary(word) do
    website_url()
    |> Path.join("labs/trends/explore")
    |> Path.join(word)
  end

  def trending_word_url(words) when is_list(words) do
    words_uri = words |> Enum.map(&~s/"#{&1}"/) |> Enum.join(" OR ") |> URI.encode()

    website_url()
    |> Path.join("labs/trends/explore")
    |> Path.join(words_uri)
  end

  def historical_balance_url(address, asset) when is_binary(address) and is_binary(asset) do
    website_url()
    |> Path.join("/labs/balance")
    |> Path.join("?" <> URI.encode_query("assets[]": asset, address: address))
  end

  def historical_balance_url(address, asset) do
    frontend_url() <> "/labs/balance?address=#{address}&assets[]=#{asset}"
  end

  def feed_url() do
    Config.module_get(__MODULE__, :website_url)
    |> Path.join("feed")
  end

  def user_account_url() do
    Config.module_get(__MODULE__, :website_url)
    |> Path.join("account")
  end

  def frontend_url() do
    Config.module_get(__MODULE__, :frontend_url)
  end

  def backend_url() do
    Config.module_get(__MODULE__, :backend_url)
  end

  def api_url() do
    backend_url() <> "/graphql"
  end

  def admin_url() do
    {domain, port} =
      case System.get_env("SANTIMENT_ROOT_DOMAIN") do
        nil -> {"localhost", System.get_env("PORT", "4000")}
        domain -> {domain, System.get_env("SANTIMENT_ADMIN_VPN_SERVICE_PORT", "31080")}
      end

    "http://#{domain}:#{port}"
  end

  def verify_url(email_candidate_token, email_candidate) do
    frontend_url() <>
      "/verify_email?" <>
      URI.encode_query(token: email_candidate_token, emailCandidate: email_candidate)
  end

  def show_alert_url(id) do
    sonar_url() <> "/#{id}"
  end

  def trending_words_datetime_url(datetime_iso) do
    frontend_url() <> "/labs/trends?datetime=#{datetime_iso}"
  end
end

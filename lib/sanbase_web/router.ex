defmodule SanbaseWeb.Router do
  # credo:disable-for-this-file Credo.Check.Refactor.ModuleDependencies
  use SanbaseWeb, :router

  import SanbaseWeb.AdminUserAuth

  # on_mount hooks that re-enforce the "Admin Panel" role on every LiveView
  # (re)connect. The HTTP plug pipeline only runs on the initial request, so
  # without these a LiveView websocket reconnect would not re-check the role.
  @admin_panel_on_mount [
    {SanbaseWeb.AdminUserAuth, :ensure_authenticated},
    {SanbaseWeb.AdminUserAuth, :extract_and_assign_current_user_roles},
    {SanbaseWeb.AdminUserAuth, :ensure_user_has_admin_panel_role}
  ]

  # For the LiveViews that grant or revoke privilege.
  @admin_panel_owner_on_mount [
    {SanbaseWeb.AdminUserAuth, :ensure_authenticated},
    {SanbaseWeb.AdminUserAuth, :extract_and_assign_current_user_roles},
    {SanbaseWeb.AdminUserAuth, :ensure_user_has_admin_panel_owner_role}
  ]

  # For the LiveViews that are nothing but a write form (mass notifications,
  # new promo trials). Admin Panel Viewer is read-only, so it is rejected here;
  # Editor and Owner pass (`Sanbase.Admin.Permissions.can?(:edit, ..)`). Pages
  # that mix reading and writing stay on `@admin_panel_on_mount` and check each
  # write event via `on_mount {SanbaseWeb.AdminEditPermission, {:write_events, [...]}}`.
  @admin_panel_editor_on_mount [
    {SanbaseWeb.AdminUserAuth, :ensure_authenticated},
    {SanbaseWeb.AdminUserAuth, :extract_and_assign_current_user_roles},
    {SanbaseWeb.AdminUserAuth, :ensure_user_has_admin_panel_editor_role}
  ]

  pipeline :admin_pod_only do
    plug(SanbaseWeb.Plug.AdminPodOnly)
  end

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:put_root_layout, {SanbaseWeb.Layouts, :root})
    plug(:protect_from_forgery)
    plug(:put_secure_browser_headers)
  end

  pipeline :basic_auth do
    plug(SanbaseWeb.Plug.BasicAuth)
  end

  pipeline :api do
    plug(:accepts, ["json"])
    plug(SanbaseWeb.Graphql.UploadVariablesPlug)
    plug(:fetch_session)
    plug(SanbaseWeb.Graphql.AuthPlug)
    plug(SanbaseWeb.Graphql.ContextPlug)
    plug(SanbaseWeb.Graphql.RequestHaltPlug)
  end

  pipeline :telegram do
    plug(SanbaseWeb.Plug.TelegramMatchPlug)
  end

  pipeline :bot_login do
    plug(:fetch_session)
    plug(SanbaseWeb.Plug.BotLoginPlug)
  end

  pipeline :admin_email_auth do
    plug(SanbaseWeb.Plug.AdminEmailAuthPlug)
  end

  pipeline :admin do
    plug(SanbaseWeb.GenericAdminAssignRoutes)
    plug(:put_layout, html: {SanbaseWeb.Layouts, :admin})
  end

  pipeline :oauth_api do
    plug(:accepts, ["json"])
  end

  # OAuth 2.0 metadata and protected resource discovery
  scope "/.well-known" do
    get("/oauth-authorization-server", SanbaseWeb.OAuthController, :metadata)
    get("/oauth-protected-resource", SanbaseWeb.OAuthController, :protected_resource)
    get("/glama.json", SanbaseWeb.WellKnownController, :glama)
    options("/oauth-authorization-server", SanbaseWeb.OAuthController, :preflight)
    options("/oauth-protected-resource", SanbaseWeb.OAuthController, :preflight)

    get(
      "/oauth-protected-resource/mcp_knowledge",
      SanbaseWeb.OAuthController,
      :knowledge_protected_resource
    )

    options("/oauth-protected-resource/mcp_knowledge", SanbaseWeb.OAuthController, :preflight)

    get(
      "/oauth-protected-resource/mcp_dev",
      SanbaseWeb.OAuthController,
      :dev_protected_resource
    )

    options("/oauth-protected-resource/mcp_dev", SanbaseWeb.OAuthController, :preflight)

    get("/oauth-protected-resource/mcp2", SanbaseWeb.OAuthController, :mcp2_protected_resource)
    options("/oauth-protected-resource/mcp2", SanbaseWeb.OAuthController, :preflight)
  end

  # OAuth 2.0 browser flow (authorize, consent, dev login)
  scope "/oauth", SanbaseWeb do
    pipe_through(:browser)

    get("/authorize", OAuthController, :authorize)
    post("/authorize", OAuthController, :authorize_consent)

    if Mix.env() in [:dev, :test] do
      get("/dev_login", OAuthDevLoginController, :show)
      post("/dev_login", OAuthDevLoginController, :submit)
    end
  end

  # OAuth 2.0 token endpoint and dynamic client registration (machine-to-machine, no GraphQL plugs)
  scope "/oauth", SanbaseWeb do
    pipe_through(:oauth_api)

    post("/token", OAuthController, :token)
    post("/register", OAuthController, :register)
    options("/token", OAuthController, :preflight)
    options("/register", OAuthController, :preflight)
  end

  pipeline :mcp_auth do
    plug(Sanbase.MCP.AuthPlug)
  end

  # AI bot review issues for a poller: admin pod (VPN) only, API key or OAuth
  # token, Admin Panel role.
  pipeline :ai_review_api do
    plug(:accepts, ["json"])
    plug(SanbaseWeb.Plug.AiReviewApiAuth)
  end

  scope "/admin_api/ai_review", SanbaseWeb.Admin do
    pipe_through([:admin_pod_only, :ai_review_api])

    get("/issues", AiReviewApiController, :index)
    get("/issues/:id", AiReviewApiController, :show)
    post("/issues/:id/resolve", AiReviewApiController, :resolve)
    post("/issues/:id/reopen", AiReviewApiController, :reopen)
  end

  scope "/mcp" do
    pipe_through(:mcp_auth)
    forward("/", Sanbase.MCP.StreamableHTTPPlug)
  end

  # v2 of the metrics MCP. It has no plan restrictions yet, so it is only for the team.
  # It serves the same data as the API, so unlike the other team servers it needs no scope
  # and takes API keys.
  pipeline :mcp2_auth do
    plug(Sanbase.MCP.TeamAuthPlug, resource_path: "/mcp2", access: Sanbase.MCP2.Access)
  end

  scope "/mcp2" do
    pipe_through(:mcp2_auth)
    forward("/", Sanbase.MCP2.StreamableHTTPPlug)
  end

  # Team-only knowledge MCP (FAQ, Academy, Insights, FAQ drafts)
  pipeline :mcp_knowledge_auth do
    plug(Sanbase.MCP.TeamAuthPlug,
      resource_path: "/mcp_knowledge",
      access: Sanbase.MCP.Knowledge.Access,
      scope: "mcp:knowledge"
    )
  end

  scope "/mcp_knowledge" do
    pipe_through(:mcp_knowledge_auth)
    forward("/", Sanbase.MCP.Knowledge.StreamableHTTPPlug)
  end

  # Team-only dev MCP (ClickHouse SQL, social messages from metrics-hub)
  pipeline :mcp_dev_auth do
    plug(Sanbase.MCP.TeamAuthPlug,
      resource_path: "/mcp_dev",
      access: Sanbase.MCP.Dev.Access,
      scope: "mcp:dev"
    )
  end

  scope "/mcp_dev" do
    pipe_through(:mcp_dev_auth)
    forward("/", Sanbase.MCP.Dev.StreamableHTTPPlug)
  end

  scope "/auth", SanbaseWeb do
    pipe_through(:browser)

    get("/delete", AuthController, :delete)
    get("/:provider", AuthController, :request)
    get("/:provider/callback", AuthController, :callback)
  end

  scope "/forms", SanbaseWeb do
    pipe_through(:browser)
    live("/", FormsLive)
    live("/suggest_ecosystems", SuggestEcosystemLabelsChangeLive)
    live("/suggest_github_organizations", SuggestGithubOrganizationsLive)
  end

  # Shared deep research sessions: any logged-in user on the admin pod may view
  # them — deliberately no admin-panel role plug (a sibling of /admin, not a
  # child, because that scope enforces the role at the conn level).
  scope "/deep_research", SanbaseWeb do
    pipe_through([
      :admin_pod_only,
      :browser,
      :assign_current_user_or_redirect,
      :assign_current_user_roles
    ])

    live_session :deep_research_shared,
      on_mount: [
        {SanbaseWeb.AdminUserAuth, :ensure_authenticated},
        {SanbaseWeb.AdminUserAuth, :extract_and_assign_current_user_roles}
      ] do
      live("/shared/:id", DeepResearchShareLive, :show)
    end
  end

  scope "/admin", SanbaseWeb do
    pipe_through([
      :admin_pod_only,
      :browser,
      :assign_current_user_or_redirect,
      :assign_current_user_roles,
      :ensure_user_has_admin_panel_role,
      :admin
    ])

    import Phoenix.LiveDashboard.Router

    get("/", GenericAdminController, :home)

    # Project Changelog routes
    live_session :project_changelog_admin, on_mount: @admin_panel_on_mount do
      live("/project_changelog", ProjectChangelogLive)
    end

    scope "/metric_registry" do
      live_session :require_authenticated_user,
        on_mount: [
          {SanbaseWeb.AdminUserAuth, :ensure_authenticated},
          {SanbaseWeb.AdminUserAuth, :extract_and_assign_current_user_roles},
          {SanbaseWeb.AdminUserAuth, :ensure_user_has_metric_registry_role}
        ] do
        live("/", MetricRegistryIndexLive)
        live("/change_suggestions", MetricRegistryChangeSuggestionsLive)
        live("/show/:id", MetricRegistryShowLive)
        live("/edit/:id", MetricRegistryFormLive, :edit)
        live("/history/:id", MetricRegistryHistoryLive)
        live("/diff/:id", MetricRegistryDiffLive)
        live("/new", MetricRegistryFormLive, :new)
        live("/sync", MetricRegistrySyncLive, :new)
        live("/sync_runs", MetricRegistrySyncRunsLive, :new)
        live("/sync_drift", MetricRegistrySyncDriftLive)
        live("/sync/:sync_type/:uuid", MetricRegistrySyncRunDetailsLive, :new)
        live("/display_order", MetricDisplayOrderLive)
        live("/display_order/show/:metric_id", MetricDisplayOrderShowLive)
        live("/display_order/edit/:metric_id", MetricDisplayOrderFormLive, :edit)
        live("/display_order/new", MetricDisplayOrderNewLive, :new)
        live("/categories", CategoryLive.Index)
        live("/categories/new", CategoryLive.Form, :new)
        live("/categories/edit/:id", CategoryLive.Form, :edit)
        live("/groups", GroupLive.Index)
        live("/groups/new", GroupLive.Form, :new)
        live("/groups/edit/:id", GroupLive.Form, :edit)
        live("/tags", TagLive.Index)
        live("/tags/manage", TagLive.TagIndex)
        live("/tags/new", TagLive.Form, :new)
        live("/tags/edit/:id", TagLive.Form, :edit)
        live("/changelog", MetricChangelogLive)

        live("/categorization", CategorizationLive.Index)
        live("/categorization/preview_sidebar", CategorizationLive.PreviewSidebar)
        live("/categorization/categories", Categorization.CategoryLive.Index)
        live("/categorization/categories/new", Categorization.CategoryLive.Form, :new)
        live("/categorization/categories/edit/:id", Categorization.CategoryLive.Form, :edit)
        live("/categorization/groups", Categorization.GroupLive.Index)
        live("/categorization/groups/new", Categorization.GroupLive.Form, :new)
        live("/categorization/groups/edit/:id", Categorization.GroupLive.Form, :edit)
        live("/categorization/metrics_order", CategorizationLive.MetricsOrder)
        live("/categorization/mappings/new", CategorizationLive.MappingForm, :new)
        live("/categorization/mappings/edit/:id", CategorizationLive.MappingForm, :edit)
        live("/categorization/ui_metadata/list/:mapping_id", CategorizationLive.UIMetadataList)
        live("/categorization/ui_metadata/new", CategorizationLive.UIMetadataForm, :new)
        live("/categorization/ui_metadata/edit/:id", CategorizationLive.UIMetadataForm, :edit)
      end
    end

    scope "/faq" do
      live_session :require_authenticated_user_faq,
        on_mount: @admin_panel_on_mount do
        live "/", Admin.FaqLive.Index, :index
        live "/new", Admin.FaqLive.Form, :new
        live "/ask", AskLive, :index
        live "/history", Admin.FaqLive.History, :index
        live "/history/:id", Admin.FaqLive.HistoryShow, :show
        live "/:id", Admin.FaqLive.Show, :show
        live "/:id/edit", Admin.FaqLive.Form, :edit
      end
    end

    scope "/deep_research" do
      live_session :deep_research_authenticated_user, on_mount: @admin_panel_on_mount do
        live("/", DeepResearchLive, :index)
        live("/:id", DeepResearchLive, :show)
      end
    end

    scope "/insight_categorization" do
      live_session :insight_categorization_authenticated_user,
        on_mount: @admin_panel_on_mount do
        live("/", Admin.InsightCategorizationLive)
      end
    end

    scope "/major_topics" do
      live_session :major_topics_authenticated_user,
        on_mount: @admin_panel_on_mount do
        live "/", Admin.MajorTopicsLive.Index, :index
        live "/:id", Admin.MajorTopicsLive.Show, :show
      end
    end

    scope "/ai_descriptions" do
      live_session :ai_descriptions_authenticated_user,
        on_mount: @admin_panel_on_mount do
        live("/", Admin.AiDescriptionLive)
      end
    end

    scope "/bundle_packages" do
      live_session :bundle_packages_admin, on_mount: @admin_panel_on_mount do
        live("/", Admin.BundlePackagesLive)
      end
    end

    scope "/bundle_subscriptions" do
      live_session :bundle_subscriptions_admin, on_mount: @admin_panel_on_mount do
        live("/", Admin.BundleSubscriptionsLive)
      end
    end

    scope "/subscription_grants" do
      live_session :subscription_grants_admin, on_mount: @admin_panel_on_mount do
        live("/", Admin.SubscriptionGrantsLive)
      end
    end

    scope "/monitored_users" do
      live_session :monitored_users_admin, on_mount: @admin_panel_on_mount do
        live("/", Admin.MonitoredUsersLive)
      end
    end

    scope "/user_deletions" do
      live_session :user_deletions_admin, on_mount: @admin_panel_on_mount do
        live("/", Admin.UserDeletionLive, :index)
        live("/:user_id", Admin.UserDeletionLive, :show)
      end
    end

    scope "/metric_versions" do
      live_session :metric_versions_admin, on_mount: @admin_panel_on_mount do
        live("/", Admin.MetricVersionsLive.Index, :index)
        live("/:id", Admin.MetricVersionsLive.Show, :show)
      end
    end

    scope "/bundle_offering" do
      live_session :bundle_offering_admin, on_mount: @admin_panel_on_mount do
        live("/", Admin.BundleOfferingLive)
      end
    end

    scope "/invoices" do
      live_session :invoices_authenticated_user,
        on_mount: @admin_panel_on_mount do
        live("/", Admin.InvoicesLive)
      end

      get("/download/:id", Admin.InvoiceDownloadController, :download)
    end

    scope "/disagreement_tweets" do
      live_session :disagreement_tweets_authenticated_user,
        on_mount: [
          {SanbaseWeb.AdminUserAuth, :ensure_authenticated},
          {SanbaseWeb.AdminUserAuth, :extract_and_assign_current_user_roles}
        ] do
        live("/", DisagreementTweetsLive)
      end
    end

    live_dashboard("/dashboard", metrics: SanbaseWeb.Telemetry, ecto_repos: [Sanbase.Repo])

    live_session :admin_panel_forms, on_mount: @admin_panel_on_mount do
      live("/admin_forms", AdminFormsLive)
      live("/monitored_twitter_handle_live", MonitoredTwitterHandleLive)
      live("/suggest_ecosystems_admin_live", SuggestEcosystemLabelsChangeAdminLive)
      live("/suggest_github_organizations_admin_live", SuggestGithubOrganizationsAdminLive)
      live("/upload_image_live", UploadImageLive)
      live("/uploaded_images_live", UploadedImagesLive)

      live "/notifications/broadcast/overview", NotificationsLive.BroadcastOverviewLive
      # Add route for scheduled deprecation notification UI
      live "/scheduled_deprecations", ScheduledDeprecationIndexLive, :index
      live "/scheduled_deprecations/new", ScheduledDeprecationLive, :new
    end

    resources("/reports", ReportController)
    resources("/custom_plans", CustomPlanController)

    get("/generic/search", GenericAdminController, :search)
    get("/generic/export", GenericAdminController, :export)
    # GET serves only read-only (`:show`) actions; anything that changes data
    # must be a POST. The admin scope skips `protect_from_forgery` (see
    # SanbaseWeb.Plug.AdminPodOnly), so GenericAdminController checks the CSRF
    # token of this POST itself.
    get("/generic/show_action", GenericAdminController, :show_action)
    post("/generic/show_action", GenericAdminController, :show_action)

    live_session :promo_trials_admin, on_mount: @admin_panel_on_mount do
      live "/promo_trials", Admin.PromoTrialLive.Index, :index
    end

    # These pages send notifications or start trials: Editor or Owner only.
    live_session :admin_panel_write_forms, on_mount: @admin_panel_editor_on_mount do
      live "/promo_trials/new", Admin.PromoTrialLive.Form, :new
      live "/notifications/manual/discord", NotificationsLive.ManualDiscordFormLive
      live "/notifications/manual/email", NotificationsLive.ManualEmailFormLive
      live "/notifications/broadcast", NotificationsLive.BroadcastNotificationFormLive
      live "/notifications/digest/:action", NotificationsLive.DigestFormLive
    end

    resources("/generic", GenericAdminController)

    live_session :admin_panel_misc, on_mount: @admin_panel_on_mount do
      live("/ses_events", Admin.SesEventsLive)
      live("/api_business_onboarding", Admin.ApiBusinessOnboardingLive)
      live("/mcp_tool_invocations", Admin.McpToolInvocationsLive)
      live("/ai_bot_review", Admin.AiBotReviewLive)
      live("/memory_stats", Admin.MemoryStatsLive)
      live("/user_stats", UserStatsLive)
      live("/subscriptions_dashboard", Admin.SubscriptionsDashboardLive)
      live("/credit_payments", Admin.CreditPaymentsLive)
      live("/business_clients", Admin.BusinessClientsLive)
      live("/business_clients/:user_id", Admin.BusinessClientLive)
      live("/user_overview", Admin.UserOverviewLive)
      live("/user_metrics_usage", Admin.UserMetricsUsageLive)
      live("/user_rankings", Admin.UserRankingsLive)
      live("/hyperliquid_api_access", Admin.HyperliquidApiAccessLive)
    end

    live_session :admin_panel_roles, on_mount: @admin_panel_owner_on_mount do
      live("/user_roles", Admin.UserRolesLive, :index)
    end

    get("/user_rankings/export", Admin.UserRankingsController, :export)
    get("/credit_payments/export", Admin.CreditPaymentsController, :export)
    get("/ai_bot_review/export", Admin.AiBotReviewController, :export)
    get("/business_clients/export/:what", Admin.BusinessClientsController, :export)
    get("/download_inactive_users_csv", InactiveUsersController, :download_csv)
  end

  scope "/" do
    pipe_through(:api)

    forward(
      "/graphql",
      Absinthe.Plug,
      json_codec: Jason,
      schema: SanbaseWeb.Graphql.Schema,
      document_providers: [
        SanbaseWeb.Graphql.DocumentProvider,
        Absinthe.Plug.DocumentProvider.Default
      ],
      analyze_complexity: true,
      max_complexity: 50_000,
      log_level: :info,
      before_send: {SanbaseWeb.Graphql.AbsintheBeforeSend, :before_send}
    )

    forward(
      "/graphiql",
      SanbaseWeb.Graphql.GraphiqlPlug,
      json_codec: Jason,
      schema: SanbaseWeb.Graphql.Schema,
      document_providers: [
        SanbaseWeb.Graphql.DocumentProvider,
        Absinthe.Plug.DocumentProvider.Default
      ],
      analyze_complexity: true,
      max_complexity: 50_000,
      interface: :santiment,
      log_level: :info,
      before_send: {SanbaseWeb.Graphql.AbsintheBeforeSend, :before_send}
    )
  end

  scope "/", SanbaseWeb do
    pipe_through([:telegram])

    post(
      "/telegram/:path",
      TelegramController,
      :index
    )
  end

  scope "/bot", SanbaseWeb do
    pipe_through([:bot_login])

    get(
      "/login/:path",
      BotLoginController,
      :index
    )

    get(
      "/login/:path/:user",
      BotLoginController,
      :index
    )
  end

  scope "/", SanbaseWeb do
    pipe_through([:browser])
    # A LiveView for exploring the available metrics and a GET
    # REST endpoint for downloading a CSV with the available metrics
    live("/available_metrics", AvailableMetricsLive)
    live("/available_metrics/:metric", MetricDetailsLive)
    # Public: what each plan unlocks, per metric, in Sanbase and via the API
    live("/metrics_access", MetricsAccessLive)

    get("/export_available_metrics", AvailableMetricsController, :export)
  end

  scope "/admin_auth", SanbaseWeb do
    pipe_through([:admin_pod_only, :browser, :admin_email_auth])
    get("/email_login", AdminAuthController, :handle_admin_email_auth)
  end

  scope "/", SanbaseWeb do
    pipe_through([:browser, :admin_pod_only])

    live_session :redirect_if_user_is_authenticated,
      on_mount: [{SanbaseWeb.AdminUserAuth, :redirect_if_user_is_authenticated}] do
      live("/admin_auth/login", AdminAuthenticateLive)
      get("/admin_auth/logout", AdminAuthController, :logout)
    end
  end

  scope "/", SanbaseWeb do
    get("/metric_registry_export", MetricRegistryController, :export_json)
    get("/metric_registry_dump", MetricRegistryController, :export_dump)
    post("/sync_metric_registry", MetricRegistryController, :sync)

    post(
      "/mark_metric_registry_sync_as_finished/:sync_uuid",
      MetricRegistryController,
      :mark_sync_as_completed
    )

    get("/api_metric_name_mapping", MetricNameController, :api_metric_name_mapping)
    get("/projects_data", DataController, :projects_data)
    get("/non_crypto_assets_data", DataController, :non_crypto_assets_data)
    get("/projects_twitter_handles", DataController, :projects_twitter_handles)
    get("/monitored_twitter_handles/:secret", DataController, :monitored_twitter_handles)
    get("/ecosystems_data", DataController, :ecosystems_data)
    get("/clickhouse_metrics_metadata", DataController, :clickhouse_metrics_metadata)

    get(
      "/ecosystem_github_organization_mapping",
      DataController,
      :ecosystem_github_organization_mapping
    )

    get("/santiment_team_members/:secret", DataController, :santiment_team_members)
    get("/cryptocompare_asset_mapping", CryptocompareAssetMappingController, :data)
    post("/stripe_webhook", StripeController, :webhook)
    post("/mailjet/webhook/:secret", MailjetController, :webhook)
    post("/ses/webhook/:secret", SESController, :webhook)

    post("/projects_data_validator_webhook/:secret", RepoReaderController, :validator_webhook)
    post("/projects_data_reader_webhook/:secret", RepoReaderController, :reader_webhook)
  end

  scope "/", SanbaseWeb do
    pipe_through(:api)

    get("/get_routed_conn", RootController, :get_routed_conn)
  end

  get("/", SanbaseWeb.RootController, :healthcheck)
  get("/healthcheck", SanbaseWeb.RootController, :healthcheck)
end

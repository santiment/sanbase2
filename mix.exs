defmodule Sanbase.Mixfile do
  use Mix.Project

  def project do
    [
      app: :sanbase,
      name: "Sanbase",
      version: "0.0.1",
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      compilers: [:yecc, :leex] ++ Mix.compilers(),
      listeners: if(Mix.env() == :dev, do: [Phoenix.CodeReloader], else: []),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps(),
      # Withhold hex packages published less than 14 days ago (supply-chain
      # attack mitigation). Requires Hex >= 2.5.0; older Hex ignores this key.
      # Versions already in mix.lock are not affected.
      hex: [cooldown: "14d"],
      # source_url: "https://github.com/santiment/sanbase2/",
      homepage_url: "https://app.santiment.net/projects",
      # Supress errors that should not be shown
      test_ignore_filters: [~r/test_seeds\.exs$/],
      # Mockery.Proxy.MacroProxy dispatches the mocked calls dynamically (tests only)
      elixirc_options: [no_warn_undefined: [Oban, Mockery.Proxy.MacroProxy]],
      dialyzer: [
        plt_ignore_apps: [:stripity_stripe]
      ]
    ]
  end

  def application do
    [
      mod: {Sanbase.Application, []},
      extra_applications: [
        :logger,
        :runtime_tools,
        :sasl,
        :os_mon,
        :event_bus
      ],
      included_applications: [:brod, :ueberauth_twitter, :nostrum]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(:dev), do: ["lib", "test/support"]

  defp elixirc_paths(_), do: ["lib"]

  defp deps() do
    [
      {:absinthe_phoenix,
       github: "IvanIvanoff/absinthe_phoenix", branch: "support-new-absinthe", override: true},
      {:absinthe_plug, "~> 1.5"},
      {:absinthe,
       github: "santiment/absinthe", branch: "memory-footprint-improvements", override: true},
      {:brod, "~> 4.0"},
      {:browser, "~> 0.5"},
      {:cachex, "~> 4.1"},
      {:cidr, "~> 1.1"},
      {:ecto_ch, "~> 0.11"},
      {:ch, "~> 0.9"},
      {:con_cache, "~> 1.0"},
      {:cowboy, "~> 2.0"},
      {:cowlib, ">= 2.22.0 and < 3.0.0", override: true},
      {:crc32cer, github: "zmstone/crc32cer", submodules: true, override: true},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dataloader, "~> 2.0.0"},
      {:db_connection, "~> 2.2", override: true},
      # decimal 3.1.2+ fixes CVE-2026-32686 and CVE-2026-97853 (no 2.x fix).
      # `number` (latest 1.0.5) still requires decimal ~> 2.0, hence the override.
      {:decimal, "~> 3.2", override: true},
      {:dialyxir, "~> 1.1", only: [:dev], runtime: false},
      {:mdex, "~> 0.14"},
      {:ecto_psql_extras, "~> 0.3"},
      {:ecto_sql, "~> 3.14"},
      # 3.14.3 fixes CVE-2026-118391
      {:ecto, "~> 3.14.3"},
      {:ethereumex, "~> 0.9"},
      {:esbuild, "~> 0.7", runtime: Mix.env() == :dev},
      {:tailwind, "~> 0.2", runtime: Mix.env() == :dev},
      {:tidewave, "~> 0.8", only: :dev},
      {:event_bus, "~> 1.7.0"},
      {:ex_abi, "~> 0.6"},
      {:ex_aws_s3, "~> 2.0"},
      {:ex_aws, "~> 2.7"},
      {:ex_aws_ses, "~> 2.4"},
      {:gen_smtp, "~> 1.2"},
      {:ex_json_schema, "~> 0.11.5"},
      {:ex_keccak, "~> 0.7"},
      {:ex_machina, "~> 2.2", only: [:dev, :test]},
      {:expletive, "~> 0.1.0"},
      {:faker,
       github: "santiment/faker", branch: "fix-latest-elixir-compile-errors", only: [:dev, :test]},
      {:finch, "~> 0.18"},
      {:floki, "~> 0.20"},
      {:fuzzy_compare, "~> 1.0"},
      {:gettext, "~> 1.0", override: true},
      {:guardian_db, "~> 3.0"},
      {:guardian, "~> 2.3"},
      {:gun, "~> 2.0", override: true},
      # hackney 4.9+ fixes CVE-2026-115693 (critical, present in 1.24/1.25).
      # The override is needed only because stripity_stripe is pinned to 3.2.x,
      # which declares hackney ~> 1.18. stripity_stripe 3.2 only uses hackney
      # APIs that still exist in 4.x (request/5 with :with_body, hackney_pool
      # child_spec, hackney_headers). Drop the override once stripity_stripe is
      # upgraded to 3.3+ (see the stripity_stripe comment below).
      {:hackney, "~> 4.10", override: true},
      {:hammer, "~> 7.0"},
      {:htmd, "~> 0.2.0"},
      {:html_sanitize_ex, "~> 1.4"},
      # Override because ueberauth_twitter 0.4.1 (latest) still declares httpoison ~> 1.0
      {:httpoison, "~> 3.0", override: true},
      {:jason, "~> 1.4"},
      {:jose, "~> 1.11"},
      {:kino_db, "~> 0.4", only: :dev},
      {:kino_vega_lite, "~> 0.1.9", only: :dev},
      {:lazy_html, ">= 0.1.0", only: :test},
      {:libcluster, "~> 3.0"},
      {:libcluster_postgres, "~> 0.2.0"},
      {:mint, "~> 1.0"},
      # mock ~> 0.3 requires meck ~> 0.9.2, but meck 0.9.x does not compile on
      # OTP 29 ('catch ...' is deprecated + warnings_as_errors). meck 1.x is
      # API-compatible with what mock uses, so override it.
      {:meck, "~> 1.2", only: [:dev, :test], override: true},
      {:mock, "~> 0.3", only: [:dev, :test]},
      # Per-test module stubs without meck's per-call recompilation or global
      # scope. :dev too, because elixirc_paths(:dev) compiles test/support.
      {:mimic, "~> 2.3", only: [:dev, :test]},
      {:mockery, "~> 2.2"},
      {:mogrify, "~> 0.8"},
      {:nimble_csv, "~> 1.1"},
      {:nimble_parsec, "~> 1.4"},
      {:norm, "~> 0.12"},
      {:nostrum, "~> 0.10"},
      {:number, "~> 1.0"},
      {:boruta, "~> 2.3"},
      {:oban, "~> 2.7"},
      {:observer_cli, "~> 2.0"},
      {:pgvector, "~> 0.3"},
      {:phoenix, "~> 1.8.0"},
      {:phoenix_ecto, "~> 4.1"},
      {:phoenix_html, "~> 4.0"},
      {:phoenix_html_helpers, "~> 1.0"},
      {:phoenix_live_dashboard, "~> 0.8"},
      {:phoenix_live_reload, "~> 1.6", only: :dev},
      {:phoenix_live_view, "~> 1.2", override: true},
      {:phoenix_pubsub, "~> 2.0"},
      {:plug_cowboy, "~> 2.7"},
      {:postgrex, "~> 0.19"},
      {:prom_ex, "~> 1.8"},
      {:req, "~> 0.5"},
      {:quantum, "~> 3.0"},
      {:remote_ip, "~> 1.0"},
      {:rexbug, ">= 1.0.0"},
      {:sentry, "~> 13.0"},
      {:stream_data, "~> 1.1", only: :test, override: true},
      # Pinned to 3.2.x: 3.3 moves the Stripe API version from 2022-11-15 to
      # 2025-11-17.clover (removes Invoice.payment_intent/paid/charge,
      # Subscription.current_period_end/start and Invoice.upcoming), which
      # needs a dedicated billing migration.
      {:stripity_stripe, "~> 3.2.0"},
      {:sweet_xml, "~> 0.6"},
      {:swoosh, "~> 1.7"},
      {:table_rex, "~> 4.0"},
      {:telemetry, "~> 1.1", override: true},
      {:tesla, "~> 1.0"},
      {:text_chunker, "~> 0.6"},
      {:timex, "~> 3.7"},
      {:ueberauth_google, "~> 0.10"},
      {:ueberauth_twitter, "~> 0.4"},
      # uuid was renamed to elixir_uuid
      {:elixir_uuid, "~> 1.2", override: true},
      {:vex, "~> 0.9", override: true},
      {:waffle, "~> 2.1"},
      {:websockex, "~> 0.5.1"},
      {:mox, "~> 1.2", only: :test},
      {:ex_audit, "~> 0.10.0"},
      {:anubis_mcp, "~> 1.0"},
      {:langfuse_sdk, github: "workera-ai/langfuse_sdk"}
    ]
  end

  defp aliases() do
    [
      "ecto.load": [
        "load_dotenv",
        "database_safety",
        "ecto.load -r Sanbase.Repo"
      ],
      "ecto.create": [
        "load_dotenv",
        "database_safety",
        "ecto.create -r Sanbase.Repo"
      ],
      "ecto.drop": [
        "load_dotenv",
        "database_safety",
        "ecto.drop -r Sanbase.Repo"
      ],
      "ecto.setup": [
        "load_dotenv",
        "database_safety",
        "ecto.drop -r Sanbase.Repo",
        "ecto.create -r Sanbase.Repo",
        "ecto.load -r Sanbase.Repo",
        # Empty tables, so no confirmation prompt
        "metric_registry.load"
      ],
      "ecto.migrate": [
        "load_dotenv",
        "database_safety",
        "ecto.migrate -r Sanbase.Repo",
        "ecto.dump -r Sanbase.Repo"
      ],
      "ecto.gen.migration": [
        "ecto.gen.migration -r Sanbase.Repo"
      ],
      "ecto.rollback": [
        "load_dotenv",
        "database_safety",
        "ecto.rollback -r Sanbase.Repo",
        "ecto.dump -r Sanbase.Repo"
      ],
      # The load test tasks insert and delete data. Same guard as the migrations;
      # each task also calls Sanbase.LoadTest.DbGuard, which is stricter.
      "load_test.setup": [
        "load_dotenv",
        "database_safety",
        "load_test.setup"
      ],
      "load_test.seed_projects": [
        "load_dotenv",
        "database_safety",
        "load_test.seed_projects"
      ],
      "load_test.cleanup": [
        "load_dotenv",
        "database_safety",
        "load_test.cleanup"
      ],
      "hex.outdated": [
        "hex.outdated --sort status"
      ],
      test: [
        "load_dotenv",
        "database_safety",
        "ecto.create -r Sanbase.Repo --quiet",
        "ecto.load -r Sanbase.Repo --skip-if-loaded --quiet",
        "run test/test_seeds.exs",
        "test"
      ]
    ] ++
      [
        # esbuild/assets building related
        setup: ["deps.get", "ecto.setup", "assets.setup", "assets.build"],
        "assets.setup": [
          "tailwind.install --if-missing",
          "esbuild.install --if-missing",
          "mcp.widgets.setup"
        ],
        "assets.build": [
          "tailwind default",
          "esbuild default",
          "esbuild graphiql",
          "mcp.widgets.build"
        ],
        "assets.deploy": [
          "tailwind default --minify",
          "esbuild default --minify",
          "esbuild graphiql --minify",
          "mcp.widgets.build",
          "phx.digest"
        ]
      ]
  end
end

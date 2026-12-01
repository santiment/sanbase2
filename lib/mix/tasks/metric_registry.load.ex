defmodule Mix.Tasks.MetricRegistry.Load do
  @shortdoc "Replace the local metric registry tables with the committed dump"

  @moduledoc """
  #{@shortdoc}

  Loads `priv/metric_registry_dump/` (see `Sanbase.Metric.Registry.Dump`) into the
  LOCAL dev database. The dumped tables, and every table referencing them (via
  TRUNCATE ... CASCADE), are wiped and refilled with the dump's rows and ids.

  ## Safety

  It only runs against a local dev/test database (`sanbase_dev` / `sanbase_test`
  on localhost). It refuses when the app env is not dev/test, when
  `DEPLOYMENT_ENVIRONMENT` is not dev/test, when `DATABASE_URL` is set, when the
  repo is not configured for a local host, or when the live connection is not a
  local one. See `Sanbase.Metric.Registry.Dump.LocalGuard`.

  When any of the affected tables has rows, it prints what will be deleted and
  asks you to type `yes`. Any other answer, or a closed stdin, aborts. There is no
  flag to skip the question. An empty database (e.g. right after `mix ecto.setup`) is loaded
  without asking.

  ## Usage

      mix metric_registry.load [--dry-run] [--dir DIR]

    * `--dry-run` - run the guards and print what would change. Writes nothing.
    * `--dir DIR` - load another dump directory. Defaults to
      `priv/metric_registry_dump`.

  After loading, restart a running server (or call
  `Sanbase.Metric.Registry.refresh_stored_terms/0` in it) to pick up the change.
  """

  use Mix.Task

  alias Sanbase.Metric.Registry.Dump
  alias Sanbase.Metric.Registry.Dump.LocalGuard

  @impl Mix.Task
  def run(args) do
    {opts, rest, invalid} = OptionParser.parse(args, strict: [dry_run: :boolean, dir: :string])
    if invalid != [], do: Mix.raise("Invalid options: #{inspect(invalid)}")
    # A forgotten --dir would otherwise load the default directory.
    if rest != [], do: Mix.raise("Unexpected arguments: #{inspect(rest)}. Use --dir DIR.")

    # The SQL debug logs of the repo would drown the plan and the question.
    Logger.configure(level: :info)

    # .env first: a DATABASE_URL set there must be seen by the guards.
    Mix.Task.run("load_dotenv")
    Mix.Task.run("app.config")

    # Fail on the configuration before connecting anywhere.
    LocalGuard.ensure_local_config!()
    start_repo!()

    tables = opts |> Keyword.get(:dir, Dump.default_dir()) |> Dump.read_dir!()
    plan = Dump.plan!(tables)
    print_plan(plan)

    cond do
      Keyword.get(opts, :dry_run, false) ->
        Mix.shell().info("Dry run - nothing was changed.")

      not plan.has_data? ->
        load!(tables, confirmed: false)

      confirmed?(plan) ->
        load!(tables, confirmed: true)

      true ->
        Mix.raise("Aborted - nothing was changed.")
    end
  end

  defp load!(tables, opts) do
    case Dump.load!(tables, opts) do
      {:ok, plan} ->
        if plan.ignored_columns != [] do
          Mix.shell().info([
            :yellow,
            "Columns in the dump that the local tables do not have (skipped): " <>
              Enum.join(plan.ignored_columns, ", "),
            :reset
          ])
        end

        Mix.shell().info([
          :green,
          "Loaded the metric registry dump into #{plan.database}.",
          :reset
        ])

        Mix.shell().info(
          "Restart a running server (or call Sanbase.Metric.Registry.refresh_stored_terms/0 " <>
            "in it) to pick up the change."
        )

      {:error, :confirmation_required, _plan} ->
        Mix.raise("The tables have data and the load was not confirmed - nothing was changed.")
    end
  end

  defp confirmed?(plan) do
    message = """

    This will DELETE ALL ROWS in the tables above (current row counts shown) in the
    local database #{plan.database}, and refill the dumped tables from the dump.
    Type 'yes' to continue:\
    """

    case IO.gets(message <> " ") do
      answer when is_binary(answer) -> String.trim(answer) == "yes"
      # :eof or an error: no terminal to answer from
      _ -> false
    end
  end

  defp print_plan(plan) do
    Mix.shell().info("Database: #{plan.database}\n")
    Mix.shell().info("Dumped tables (current rows -> rows in the dump):")

    for table <- plan.tables do
      Mix.shell().info(
        "  #{String.pad_trailing(table, 36)} #{plan.current_counts[table]} -> #{plan.dump_counts[table]}"
      )
    end

    if plan.cascade_tables != [] do
      Mix.shell().info("\nAlso wiped by the cascade (current rows -> 0):")

      for table <- plan.cascade_tables do
        Mix.shell().info("  #{String.pad_trailing(table, 36)} #{plan.current_counts[table]} -> 0")
      end
    end
  end

  # Only the repo is started, never the whole application.
  defp start_repo!() do
    {:ok, _} = Application.ensure_all_started([:postgrex, :ecto_sql])

    case Sanbase.Repo.start_link(pool_size: 2) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end
  end
end

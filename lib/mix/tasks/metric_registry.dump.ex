defmodule Mix.Tasks.MetricRegistry.Dump do
  @shortdoc "Refresh the committed metric registry dump from prod"

  @moduledoc """
  #{@shortdoc}

  Fetches the metric registry and the tables depending on it, and writes them to
  `priv/metric_registry_dump/` (see `Sanbase.Metric.Registry.Dump`). Commit the
  result. Nothing is written to any database.

  ## Usage

      mix metric_registry.dump [--source prod|local] [--url URL]
                               [--include-unreleased --dir DIR]

  Options:

    * `--source prod` (default) - fetch over HTTP from
      `https://api.santiment.net/metric_registry_dump`. Needs the
      `METRIC_REGISTRY_EXPORT_SECRET` env var (`.env` is loaded). No database
      credentials are used.
    * `--source local` - read the local dev database. Refused unless it is local.
    * `--url URL` - fetch from another sanbase instance's `/metric_registry_dump`
      endpoint (e.g. stage), instead of prod.
    * `--include-unreleased` - keep alpha and beta metrics. The repository is
      public, so this requires `--dir` pointing outside the committed dump
      directory.
    * `--dir DIR` - where to write. Defaults to `priv/metric_registry_dump`.
  """

  use Mix.Task

  alias Sanbase.Metric.Registry.Dump
  alias Sanbase.Metric.Registry.Dump.LocalGuard

  @prod_url "https://api.santiment.net/metric_registry_dump"
  @receive_timeout 120_000

  @impl Mix.Task
  def run(args) do
    {opts, rest, invalid} =
      OptionParser.parse(args,
        strict: [source: :string, url: :string, include_unreleased: :boolean, dir: :string]
      )

    if invalid != [], do: Mix.raise("Invalid options: #{inspect(invalid)}")
    # A forgotten --dir would otherwise write to the default directory.
    if rest != [], do: Mix.raise("Unexpected arguments: #{inspect(rest)}. Use --dir DIR.")

    include_unreleased? = Keyword.get(opts, :include_unreleased, false)
    dir = opts |> Keyword.get(:dir, Dump.default_dir()) |> Path.expand()

    # Not only the committed directory: anything inside the project can be committed by
    # accident (e.g. a subdirectory or an un-ignored tmp/).
    if include_unreleased? and inside_project?(dir) do
      Mix.raise(
        "--include-unreleased needs --dir outside the project (#{File.cwd!()}): " <>
          "the repository is public and the committed dump holds released metrics only."
      )
    end

    Logger.configure(level: :info)
    Mix.Task.run("load_dotenv")
    Mix.Task.run("app.config")

    {source, export} = fetch_export(opts)

    tables = Dump.tables_from_export!(export)
    tables = if include_unreleased?, do: tables, else: Dump.filter_released(tables)

    Dump.write_dir!(tables, dir, source: source, released_only: not include_unreleased?)

    Mix.shell().info([:green, "Wrote the metric registry dump to #{dir}", :reset])

    for table <- Dump.tables() do
      Mix.shell().info("  #{String.pad_trailing(table, 36)} #{length(tables[table])} rows")
    end
  end

  defp fetch_export(opts) do
    case {Keyword.get(opts, :source, "prod"), Keyword.get(opts, :url)} do
      {"local", nil} -> {"local", local_export()}
      {"prod", nil} -> {"prod", http_export(@prod_url)}
      {"prod", url} -> {URI.parse(url).host, http_export(url)}
      {"local", _url} -> Mix.raise("--url cannot be combined with --source local")
      {source, _url} -> Mix.raise("Unsupported --source #{inspect(source)}")
    end
  end

  defp inside_project?(dir) do
    project = Path.expand(File.cwd!())
    dir == project or String.starts_with?(dir, project <> "/")
  end

  defp local_export() do
    LocalGuard.ensure_local_config!()
    start_repo!()

    # One pinned connection: the live check runs on the same connection as the export,
    # a single statement, so it reads one snapshot.
    Sanbase.Repo.checkout(fn ->
      LocalGuard.ensure_local_connection!(Sanbase.Repo)
      Dump.export()
    end)
  end

  defp http_export(url) do
    secret =
      case System.get_env("METRIC_REGISTRY_EXPORT_SECRET") do
        secret when is_binary(secret) and secret != "" -> secret
        _ -> Mix.raise("The METRIC_REGISTRY_EXPORT_SECRET env var is not set")
      end

    {:ok, _} = Application.ensure_all_started(:req)

    Mix.shell().info("Fetching #{url}")

    # No redirects: following one would send the secret in the query to another URL.
    case Req.get(url,
           params: [secret: secret],
           receive_timeout: @receive_timeout,
           redirect: false
         ) do
      {:ok, %Req.Response{status: 200, body: %{} = body}} ->
        body

      {:ok, %Req.Response{status: status}} ->
        # The body is not printed: it is not useful and the URL carries the secret.
        Mix.raise("Fetching the metric registry dump failed with status #{status}")

      {:error, error} ->
        Mix.raise("Fetching the metric registry dump failed: #{Exception.message(error)}")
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

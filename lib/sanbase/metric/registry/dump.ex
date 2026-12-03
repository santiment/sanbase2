defmodule Sanbase.Metric.Registry.Dump do
  @moduledoc """
  A committed dump of the metric registry and the tables that depend on it.

  The dump replaces the old metric JSON files. It is produced from the real
  registry (prod by default) with `mix metric_registry.dump` and loaded into a
  local dev/test database with `mix metric_registry.load` and the test seeds.
  The application never reads it at runtime.

  ## Tables

  The dump covers a closed foreign-key graph, so every reference in it points to
  a row in it. The order below is the insert order (parents first):

    * `metric_categories`, `metric_groups`, `metric_tags`
    * `ui_metadata_categories`, `ui_metadata_groups`
    * `metric_registry`
    * `metric_category_mappings`, `metric_ui_metadata`, `metric_tag_mappings`
    * `metric_display_order`

  History and user data (changelog, change suggestions, sync runs,
  notifications) are not part of the dump.

  ## Format

  A directory with a `manifest.json` and one `<table>.json` file per table: a JSON
  array with one compact row per line, sorted by id, with all columns. Keys start
  with the defining ones (`metric`, `data_type`, `fixed_parameters`, ...) and end
  with bookkeeping (`id`, timestamps, sync state). Rows round-trip through
  Postgres' `to_jsonb` / `jsonb_populate_recordset`.
  """

  alias Sanbase.Metric.Registry.Dump.LocalGuard
  alias Sanbase.Repo

  @schema_version 1

  # Insert order: parents before children.
  @tables ~w(
    metric_categories
    metric_groups
    metric_tags
    ui_metadata_categories
    ui_metadata_groups
    metric_registry
    metric_category_mappings
    metric_ui_metadata
    metric_tag_mappings
    metric_display_order
  )

  @default_dir Path.join(["priv", "metric_registry_dump"])
  @manifest_file "manifest.json"

  @type rows :: [map()]
  @type tables :: %{optional(String.t()) => rows()}
  @type export :: %{String.t() => term()}

  @spec tables() :: [String.t()]
  def tables(), do: @tables

  @spec schema_version() :: pos_integer()
  def schema_version(), do: @schema_version

  @doc "The directory of the committed dump, relative to the project root."
  @spec default_dir() :: String.t()
  def default_dir(), do: @default_dir

  @doc """
  Export every dumped table, all rows and all columns. Used by the
  `/metric_registry_dump` endpoint and by `mix metric_registry.dump --source local`.
  Read-only.
  """
  @spec export() :: export()
  def export() do
    %{rows: [[tables]]} = Repo.query!(export_query())

    %{"schema_version" => @schema_version, "tables" => tables}
  end

  # One statement reads one snapshot, so no child row can miss its parent.
  defp export_query() do
    pairs =
      Enum.map_join(@tables, ",\n", fn table ->
        "'#{table}', (SELECT COALESCE(jsonb_agg(to_jsonb(t) ORDER BY t.id), '[]'::jsonb) " <>
          "FROM #{table} t)"
      end)

    "SELECT jsonb_build_object(\n#{pairs}\n)"
  end

  @doc """
  Validate an export (from `export/0` or the endpoint) and return its tables.
  """
  @spec tables_from_export!(export()) :: tables()
  def tables_from_export!(%{"schema_version" => @schema_version, "tables" => tables})
      when is_map(tables) do
    case @tables -- Map.keys(tables) do
      [] -> Map.take(tables, @tables)
      missing -> raise ArgumentError, "The export is missing tables: #{inspect(missing)}"
    end
  end

  def tables_from_export!(%{"schema_version" => version}) do
    raise ArgumentError,
          "Unsupported export schema version #{inspect(version)}, expected #{@schema_version}"
  end

  def tables_from_export!(_) do
    raise ArgumentError, "The export is not a metric registry dump"
  end

  @doc """
  Keep only the released metrics and the rows that belong to them.

  The vocabulary tables (categories, groups, tags, ui_metadata categories and
  groups) are kept whole. A mapping, ui_metadata or display order row is dropped
  when it references an unreleased metric - by registry id, through a dropped
  category mapping, or by name (`metric`, `registry_metric`). The names of a
  metric include its aliases and, for a template, every expanded name. Rows of
  code-module metrics, which are not in the registry, are kept.
  """
  @spec filter_released(tables()) :: tables()
  def filter_released(tables) do
    {registry, unreleased} =
      Enum.split_with(tables["metric_registry"], &(&1["status"] == "released"))

    unreleased_ids = MapSet.new(unreleased, & &1["id"])
    # A name shared with a released record is already public.
    unreleased_names =
      MapSet.difference(
        MapSet.new(Enum.flat_map(unreleased, &metric_names/1)),
        MapSet.new(Enum.flat_map(registry, &metric_names/1))
      )

    references_unreleased? = fn row ->
      MapSet.member?(unreleased_ids, row["metric_registry_id"]) or
        MapSet.member?(unreleased_names, row["metric"]) or
        MapSet.member?(unreleased_names, row["registry_metric"])
    end

    category_mappings = Enum.reject(tables["metric_category_mappings"], references_unreleased?)
    category_mapping_ids = MapSet.new(category_mappings, & &1["id"])

    ui_metadata =
      Enum.filter(tables["metric_ui_metadata"], fn row ->
        MapSet.member?(category_mapping_ids, row["metric_category_mapping_id"]) and
          not references_unreleased?.(row)
      end)

    tables
    |> Map.put("metric_registry", registry)
    |> Map.put("metric_category_mappings", category_mappings)
    |> Map.put("metric_ui_metadata", ui_metadata)
    |> Map.update!("metric_tag_mappings", &Enum.reject(&1, references_unreleased?))
    |> Map.update!("metric_display_order", &Enum.reject(&1, references_unreleased?))
  end

  defp expand_template(name, params) do
    case Sanbase.TemplateEngine.run(name, params: params) do
      {:ok, expanded_name} -> expanded_name
      _ -> name
    end
  rescue
    _ -> name
  end

  # The metric and alias names, plus their expansions for a template.
  defp metric_names(row) do
    names = [row["metric"] | Enum.map(row["aliases"] || [], & &1["name"])]

    case row["parameters"] do
      [_ | _] = parameters_list ->
        expanded =
          for name <- names, params <- parameters_list, is_map(params) do
            expand_template(name, params)
          end

        names ++ expanded

      _ ->
        names
    end
  end

  @doc """
  Write the dump into `dir`: a manifest and one file per table.
  Options:
    * `:source` - recorded in the manifest (e.g. "prod")
    * `:released_only` - recorded in the manifest
  """
  @spec write_dir!(tables(), String.t(), Keyword.t()) :: :ok
  def write_dir!(tables, dir, opts) do
    File.mkdir_p!(dir)

    for table <- @tables do
      rows = tables |> Map.fetch!(table) |> Enum.sort_by(& &1["id"])
      File.write!(Path.join(dir, "#{table}.json"), encode!(table, rows))
    end

    manifest =
      Jason.OrderedObject.new(
        schema_version: @schema_version,
        source: Keyword.fetch!(opts, :source),
        released_only: Keyword.fetch!(opts, :released_only),
        tables: Jason.OrderedObject.new(Enum.map(@tables, &{&1, length(tables[&1])}))
      )

    File.write!(Path.join(dir, @manifest_file), Jason.encode!(manifest, pretty: true) <> "\n")
  end

  @doc "Read a dump directory written by write_dir!/3."
  @spec read_dir!(String.t()) :: tables()
  def read_dir!(dir) do
    manifest_path = Path.join(dir, @manifest_file)

    unless File.exists?(manifest_path) do
      raise ArgumentError, "No metric registry dump found: #{manifest_path} does not exist"
    end

    case manifest_path |> File.read!() |> Jason.decode!() do
      %{"schema_version" => @schema_version} ->
        Map.new(@tables, fn table ->
          {table, dir |> Path.join("#{table}.json") |> File.read!() |> Jason.decode!()}
        end)

      %{"schema_version" => version} ->
        raise ArgumentError,
              "Unsupported dump schema version #{inspect(version)}, expected #{@schema_version}"
    end
  end

  defp encode!(_table, []), do: "[]\n"

  defp encode!(table, rows) do
    lines = Enum.map_join(rows, ",\n", &(&1 |> order_row_keys(table) |> Jason.encode!()))
    "[\n" <> lines <> "\n]\n"
  end

  # Defining keys first, bookkeeping last, the rest alphabetical.
  @leading_keys %{
    "metric_registry" => ~w(
      metric data_type fixed_parameters internal_metric human_readable_name status
      is_template parameters tables default_aggregation min_interval access
      sanbase_min_plan sanapi_min_plan selectors required_selectors aliases
    ),
    "metric_category_mappings" => ~w(metric_registry_id module metric category_id group_id),
    "metric_ui_metadata" => ~w(metric metric_category_mapping_id ui_human_readable_name),
    "metric_tag_mappings" => ~w(metric_registry_id module metric tag_id),
    "metric_display_order" => ~w(
      metric registry_metric metric_registry_id source_type code_module category_id group_id
    )
  }
  @default_leading_keys ~w(name)
  @trailing_keys ~w(id inserted_at updated_at is_verified sync_status last_sync_datetime)

  defp order_row_keys(row, table) do
    leading = Map.get(@leading_keys, table, @default_leading_keys)

    rank = fn key ->
      cond do
        key in leading -> {0, Enum.find_index(leading, &(&1 == key)), key}
        key in @trailing_keys -> {2, Enum.find_index(@trailing_keys, &(&1 == key)), key}
        true -> {1, 0, key}
      end
    end

    row
    |> Enum.sort_by(fn {key, _value} -> rank.(key) end)
    |> Enum.map(fn {key, value} -> {key, sort_keys(value)} end)
    |> Jason.OrderedObject.new()
  end

  defp sort_keys(map) when is_map(map) do
    map
    |> Enum.sort_by(fn {key, _value} -> key end)
    |> Enum.map(fn {key, value} -> {key, sort_keys(value)} end)
    |> Jason.OrderedObject.new()
  end

  defp sort_keys(list) when is_list(list), do: Enum.map(list, &sort_keys/1)
  defp sort_keys(value), do: value

  @doc """
  What a load would do to the local database: the current row counts of the
  dumped tables, the other tables the cascade would wipe with their row counts,
  and the row counts in the dump. Read-only; runs all the guards.
  """
  @spec plan!(tables()) :: map()
  def plan!(tables) do
    LocalGuard.ensure_local_config!()

    {:ok, plan} =
      Repo.transaction(fn ->
        LocalGuard.ensure_local_connection!(Repo)
        build_plan(tables)
      end)

    plan
  end

  @doc """
  Replace the local dumped tables with `tables`.

  Wipes the dumped tables and every table referencing them (TRUNCATE ... CASCADE),
  inserts the rows with their original ids and moves the id sequences past them.
  Everything runs in one transaction.

  Refuses to run unless the configuration and the live connection are a local
  dev/test database. When any of the affected tables has rows, it also refuses
  unless `confirmed: true` is given - `mix metric_registry.load` passes it after
  the user types `yes`. A disposable test database (`sanbase_test*` in the :test
  env) needs no confirmation, because the test seeds reload it on every run.
  """
  @spec load!(tables(), Keyword.t()) :: {:ok, map()} | {:error, :confirmation_required, map()}
  def load!(tables, opts \\ []) do
    confirmed? = Keyword.get(opts, :confirmed, false)
    LocalGuard.ensure_local_config!()

    Repo.transaction(
      fn ->
        LocalGuard.ensure_local_connection!(Repo)
        plan = build_plan(tables)

        if plan.has_data? and not confirmed? and
             not LocalGuard.disposable_test_database?(plan.database) do
          Repo.rollback({:confirmation_required, plan})
        end

        Repo.query!("TRUNCATE #{Enum.join(@tables, ", ")} RESTART IDENTITY CASCADE")

        ignored_columns =
          Enum.flat_map(@tables, fn table -> insert_rows!(table, Map.fetch!(tables, table)) end)

        Enum.each(@tables, &reset_id_sequence!/1)

        Map.put(plan, :ignored_columns, ignored_columns)
      end,
      timeout: :infinity
    )
    |> case do
      {:ok, plan} -> {:ok, plan}
      {:error, {:confirmation_required, plan}} -> {:error, :confirmation_required, plan}
    end
  end

  defp build_plan(tables) do
    %{rows: [[database]]} = Repo.query!("SELECT current_database()")
    cascade_tables = cascade_tables() -- @tables

    current = Map.new(@tables ++ cascade_tables, &{&1, count_rows(&1)})

    %{
      database: database,
      tables: @tables,
      cascade_tables: cascade_tables,
      current_counts: current,
      dump_counts: Map.new(@tables, &{&1, length(Map.fetch!(tables, &1))}),
      has_data?: Enum.any?(current, fn {_table, count} -> count > 0 end)
    }
  end

  # The tables TRUNCATE ... CASCADE also wipes (FK referrers, recursively).
  defp cascade_tables() do
    %{rows: rows} =
      Repo.query!(
        """
        WITH RECURSIVE refs(rel) AS (
          SELECT unnest($1::text[]::regclass[])
          UNION
          SELECT c.conrelid::regclass
          FROM pg_constraint c
          JOIN refs r ON c.confrelid = r.rel
          WHERE c.contype = 'f'
        )
        SELECT rel::text FROM refs
        """,
        [@tables]
      )

    rows |> List.flatten() |> Enum.map(&String.replace_prefix(&1, "public.", "")) |> Enum.sort()
  end

  defp count_rows(table) do
    %{rows: [[count]]} = Repo.query!("SELECT count(*) FROM #{table}")
    count
  end

  # Columns missing from the dump get their defaults; unknown ones are skipped.
  defp insert_rows!(_table, []), do: []

  defp insert_rows!(table, rows) do
    table_columns = table_columns(table)
    dump_columns = rows |> Enum.flat_map(&Map.keys/1) |> Enum.uniq()

    columns = Enum.filter(table_columns, &(&1 in dump_columns))
    ignored = Enum.reject(dump_columns, &(&1 in table_columns))

    columns_sql = Enum.map_join(columns, ", ", &~s("#{&1}"))

    Repo.query!(
      """
      INSERT INTO #{table} (#{columns_sql})
      SELECT #{columns_sql} FROM jsonb_populate_recordset(NULL::#{table}, $1::jsonb)
      """,
      [rows]
    )

    Enum.map(ignored, &"#{table}.#{&1}")
  end

  defp table_columns(table) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT column_name FROM information_schema.columns
        WHERE table_schema = current_schema() AND table_name = $1
        ORDER BY ordinal_position
        """,
        [table]
      )

    List.flatten(rows)
  end

  defp reset_id_sequence!(table) do
    Repo.query!(
      "SELECT setval(pg_get_serial_sequence($1, 'id'), COALESCE(MAX(id), 0) + 1, false) FROM #{table}",
      [table]
    )
  end
end

defmodule Sanbase.Metric.Registry.DumpTest do
  # Loading truncates shared tables (inside the sandbox transaction), so not async.
  use Sanbase.DataCase, async: false

  alias Sanbase.Metric.Registry
  alias Sanbase.Metric.Registry.Dump
  alias Sanbase.Repo

  defp empty_tables(), do: Map.new(Dump.tables(), &{&1, []})

  describe "filter_released/1" do
    test "keeps the released metrics and the rows that belong to them" do
      tables =
        empty_tables()
        |> Map.merge(%{
          "metric_tags" => [%{"id" => 1, "name" => "tag"}],
          "metric_registry" => [
            %{"id" => 1, "metric" => "released_metric", "status" => "released"},
            %{"id" => 2, "metric" => "beta_metric", "status" => "beta"},
            %{"id" => 3, "metric" => "alpha_metric", "status" => "alpha"},
            %{
              "id" => 4,
              "metric" => "alpha_template_{{days}}",
              "status" => "alpha",
              "aliases" => [%{"name" => "alpha_alias"}],
              "parameters" => [%{"days" => "7d"}]
            }
          ],
          "metric_category_mappings" => [
            %{"id" => 10, "metric_registry_id" => 1},
            %{"id" => 11, "metric_registry_id" => 2},
            %{"id" => 12, "metric_registry_id" => nil, "module" => "code"}
          ],
          "metric_ui_metadata" => [
            %{"id" => 20, "metric_category_mapping_id" => 10},
            %{"id" => 21, "metric_category_mapping_id" => 11},
            %{"id" => 22, "metric_category_mapping_id" => 12},
            %{"id" => 23, "metric_category_mapping_id" => 10, "metric" => "alpha_metric"}
          ],
          "metric_tag_mappings" => [
            %{"id" => 30, "metric_registry_id" => 1, "tag_id" => 1},
            %{"id" => 31, "metric_registry_id" => 3, "tag_id" => 1}
          ],
          "metric_display_order" => [
            %{"id" => 40, "metric_registry_id" => 2},
            %{"id" => 41, "metric_registry_id" => nil},
            # Imported rows reference the metric only by name
            %{"id" => 42, "metric_registry_id" => nil, "registry_metric" => "beta_metric"},
            %{"id" => 43, "metric_registry_id" => nil, "metric" => "alpha_template_7d"},
            %{"id" => 44, "metric_registry_id" => nil, "metric" => "alpha_alias"}
          ]
        })

      filtered = Dump.filter_released(tables)

      ids = fn table -> Enum.map(filtered[table], & &1["id"]) end

      assert ids.("metric_registry") == [1]
      assert ids.("metric_category_mappings") == [10, 12]
      assert ids.("metric_ui_metadata") == [20, 22]
      assert ids.("metric_tag_mappings") == [30]
      assert ids.("metric_display_order") == [41]
      # The vocabulary tables are kept whole
      assert filtered["metric_tags"] == tables["metric_tags"]
    end
  end

  describe "write_dir!/3 and read_dir!/1" do
    setup do
      dir =
        Path.join(
          System.tmp_dir!(),
          "metric_registry_dump_test_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      %{tmp_dir: dir}
    end

    test "round-trip, with rows sorted by id and keys sorted", %{tmp_dir: dir} do
      registry = [
        %{"id" => 2, "metric" => "b", "fixed_parameters" => %{"z" => 1, "a" => 2}},
        %{"metric" => "a", "id" => 1, "fixed_parameters" => %{}}
      ]

      tables = Map.put(empty_tables(), "metric_registry", registry)

      Dump.write_dir!(tables, dir, source: "test", released_only: true)

      assert Dump.read_dir!(dir)["metric_registry"] == Enum.sort_by(registry, & &1["id"])

      content = File.read!(Path.join(dir, "metric_registry.json"))
      # Sorted keys at every level
      assert content =~ ~r/"fixed_parameters".*"id".*"metric"/s
      assert content =~ ~r/"a": 2,\s+"z": 1/

      manifest = dir |> Path.join("manifest.json") |> File.read!() |> Jason.decode!()

      assert %{"schema_version" => 1, "source" => "test", "released_only" => true} = manifest
      assert manifest["tables"]["metric_registry"] == 2
    end

    test "refuses an unknown schema version", %{tmp_dir: dir} do
      Dump.write_dir!(empty_tables(), dir, source: "test", released_only: true)
      File.write!(Path.join(dir, "manifest.json"), ~s({"schema_version": 999}))

      assert_raise ArgumentError, ~r/schema version 999/, fn -> Dump.read_dir!(dir) end
    end

    test "refuses a directory without a dump", %{tmp_dir: dir} do
      assert_raise ArgumentError, ~r/No metric registry dump found/, fn -> Dump.read_dir!(dir) end
    end
  end

  describe "tables_from_export!/1" do
    test "refuses an export that is missing tables or has another version" do
      assert_raise ArgumentError, ~r/missing tables/, fn ->
        Dump.tables_from_export!(%{"schema_version" => 1, "tables" => %{}})
      end

      assert_raise ArgumentError, ~r/schema version/, fn ->
        Dump.tables_from_export!(%{"schema_version" => 2, "tables" => empty_tables()})
      end
    end
  end

  describe "export/0 and load!/2" do
    test "load restores exactly what was exported, ids and sequences included" do
      tables = Dump.export() |> Dump.tables_from_export!()
      assert length(tables["metric_registry"]) > 100

      # Change the local state: delete one metric, edit another
      [first, second | _] = Registry.all()
      Repo.delete!(first)
      {:ok, _} = second |> Ecto.Changeset.change(human_readable_name: "Edited") |> Repo.update()

      assert {:ok, plan} = Dump.load!(tables)
      assert plan.dump_counts["metric_registry"] == length(tables["metric_registry"])
      assert plan.ignored_columns == []

      assert Dump.export() |> Dump.tables_from_export!() == tables

      # The id sequence is moved past the loaded ids, so new rows do not collide
      max_id = tables["metric_registry"] |> Enum.map(& &1["id"]) |> Enum.max()

      %{rows: [[next_id]]} =
        Repo.query!("SELECT nextval(pg_get_serial_sequence('metric_registry', 'id'))")

      assert next_id > max_id
    end

    test "the plan lists the tables the cascade wipes" do
      plan = Dump.plan!(empty_tables())

      assert plan.database =~ ~r/^sanbase_test/
      assert "metric_registry_changelog" in plan.cascade_tables
      assert "notifications" in plan.cascade_tables
      refute Enum.any?(plan.cascade_tables, &(&1 in Dump.tables()))
    end

    test "the committed dump loads" do
      tables = Dump.read_dir!(Dump.default_dir())

      assert {:ok, plan} = Dump.load!(tables)
      assert plan.ignored_columns == []
      assert length(Registry.all()) == length(tables["metric_registry"])
    end
  end
end

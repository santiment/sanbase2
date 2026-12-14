defmodule SanbaseWeb.MetricRegistryControllerTest do
  use SanbaseWeb.ConnCase, async: false

  alias Sanbase.Utils.Config

  setup do
    secret = Config.module_get(Sanbase.Metric.Registry.Sync, :export_secret)
    %{secret: secret}
  end

  describe "POST /sync_metric_registry" do
    test "returns 403 without secret", %{conn: conn} do
      conn
      |> post("/sync_metric_registry", %{"content" => "[]"})
      |> response(403)
    end
  end

  describe "GET /metric_registry_export" do
    test "returns JSONL of all registry entries when secret is valid", %{
      conn: conn,
      secret: secret
    } do
      body =
        conn
        |> get("/metric_registry_export", %{"secret" => secret})
        |> response(200)

      entries =
        body
        |> String.split("\n", trim: true)
        |> Enum.map(&Jason.decode!/1)

      assert length(entries) > 1
      assert Enum.all?(entries, &is_map/1)
      assert Enum.all?(entries, &Map.has_key?(&1, "metric"))
      assert Enum.all?(entries, &Map.has_key?(&1, "internal_metric"))
    end

    test "returns 403 without secret", %{conn: conn} do
      conn
      |> get("/metric_registry_export")
      |> response(403)
    end

    test "returns 403 with wrong secret", %{conn: conn} do
      conn
      |> get("/metric_registry_export", %{"secret" => "not_the_secret"})
      |> response(403)
    end

    test "does not accept sync_secret", %{conn: conn} do
      sync_secret = Config.module_get(Sanbase.Metric.Registry.Sync, :sync_secret)
      export_secret = Config.module_get(Sanbase.Metric.Registry.Sync, :export_secret)
      assert sync_secret != export_secret

      conn
      |> get("/metric_registry_export", %{"secret" => sync_secret})
      |> response(403)
    end
  end

  describe "GET /metric_registry_dump" do
    test "returns every dumped table with all columns when the secret is valid", %{
      conn: conn,
      secret: secret
    } do
      body =
        conn
        |> get("/metric_registry_dump", %{"secret" => secret})
        |> json_response(200)

      assert body["schema_version"] == Sanbase.Metric.Registry.Dump.schema_version()

      assert Enum.sort(Map.keys(body["tables"])) ==
               Enum.sort(Sanbase.Metric.Registry.Dump.tables())

      [row | _] = body["tables"]["metric_registry"]
      # All columns, including the ones the sync export leaves out
      for column <- ~w(id metric internal_metric status inserted_at updated_at sync_status) do
        assert Map.has_key?(row, column), column
      end
    end

    test "returns 403 without secret", %{conn: conn} do
      conn
      |> get("/metric_registry_dump")
      |> response(403)
    end

    test "returns 403 with wrong secret", %{conn: conn} do
      conn
      |> get("/metric_registry_dump", %{"secret" => "not_the_secret"})
      |> response(403)
    end

    test "does not accept sync_secret", %{conn: conn} do
      sync_secret = Config.module_get(Sanbase.Metric.Registry.Sync, :sync_secret)

      conn
      |> get("/metric_registry_dump", %{"secret" => sync_secret})
      |> response(403)
    end
  end

  describe "POST /mark_metric_registry_sync_as_finished/:sync_uuid" do
    test "returns 403 when params are missing", %{conn: conn} do
      sync_uuid = Ecto.UUID.generate()

      conn
      |> post("/mark_metric_registry_sync_as_finished/#{sync_uuid}", %{
        "secret" => "not_the_secret"
      })
      |> response(403)
    end

    test "returns 403 without secret", %{conn: conn} do
      sync_uuid = Ecto.UUID.generate()

      conn
      |> post("/mark_metric_registry_sync_as_finished/#{sync_uuid}", %{"actual_changes" => "[]"})
      |> response(403)
    end
  end
end

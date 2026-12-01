defmodule SanbaseWeb.MetricRegistryController do
  use SanbaseWeb, :controller

  require Logger

  def sync(conn, %{"secret" => secret} = params) do
    case valid_secret?(secret, get_sync_secret()) do
      true ->
        try do
          case Sanbase.Metric.Registry.Sync.apply_sync(
                 Map.take(params, [
                   "content",
                   "confirmation_endpoint",
                   "sync_uuid",
                   "is_dry_run",
                   "started_by"
                 ])
               ) do
            :ok ->
              conn
              |> resp(200, "OK")
              |> send_resp()

            {:error, error} ->
              Logger.error("Metric registry sync failed: #{inspect(error)}")

              Sentry.capture_message("Metric registry sync failed",
                level: :error,
                fingerprint: ["metric_registry_sync", "error"],
                extra: %{sync_uuid: params["sync_uuid"], error: inspect(error)}
              )

              conn
              |> resp(500, "Error Syncing: #{inspect(error)}")
              |> send_resp()
          end
        rescue
          e ->
            Logger.error("""
            Exception trying to sync metric registry: #{Exception.message(e)}

            #{Exception.format_stacktrace(__STACKTRACE__)}
            """)

            Sentry.capture_exception(e,
              stacktrace: __STACKTRACE__,
              fingerprint: ["metric_registry_sync", "exception"],
              extra: %{sync_uuid: params["sync_uuid"]}
            )

            conn
            |> resp(500, "Error syncing: #{Exception.message(e)}")
            |> send_resp()
        end

      false ->
        conn
        |> resp(403, "Unauthorized")
        |> send_resp()
    end
  end

  def mark_sync_as_completed(conn, %{
        "sync_uuid" => sync_uuid,
        "actual_changes" => actual_changes,
        "secret" => secret
      }) do
    case valid_secret?(secret, get_sync_secret()) do
      true ->
        # The code fetches the sync by the UUID and checks there if the sync is dry run or not
        case Sanbase.Metric.Registry.Sync.mark_sync_as_completed(sync_uuid, actual_changes) do
          {:ok, _} ->
            conn
            |> resp(200, "OK")
            |> send_resp()

          {:error, reason} ->
            conn
            |> resp(500, "Error marking sync as finished. Reason: #{reason}")
            |> send_resp()
        end

      false ->
        conn
        |> resp(403, "Unauthorized")
        |> send_resp()
    end
  end

  def mark_sync_as_completed(conn, _params) do
    conn
    |> resp(403, "Unauthorized")
    |> send_resp()
  end

  def export_json(conn, %{"secret" => secret}) do
    case valid_secret?(secret, get_export_secret()) do
      true ->
        conn
        |> put_resp_content_type("application/x-ndjson")
        |> resp(200, get_metric_registry_json())
        |> send_resp()

      false ->
        conn
        |> resp(403, "Unauthorized")
        |> send_resp()
    end
  end

  def export_json(conn, _params) do
    conn
    |> resp(403, "Unauthorized")
    |> send_resp()
  end

  # The full metric registry dump (the registry and the tables depending on it, all
  # columns) consumed by `mix metric_registry.dump`. Read-only.
  def export_dump(conn, %{"secret" => secret}) do
    case valid_secret?(secret, get_export_secret()) do
      true ->
        conn
        |> put_resp_content_type("application/json")
        |> resp(200, Jason.encode!(Sanbase.Metric.Registry.Dump.export()))
        |> send_resp()

      false ->
        conn
        |> resp(403, "Unauthorized")
        |> send_resp()
    end
  end

  def export_dump(conn, _params) do
    conn
    |> resp(403, "Unauthorized")
    |> send_resp()
  end

  defp get_metric_registry_json() do
    Sanbase.Metric.Registry.all()
    |> Enum.map(&transform/1)
    |> Enum.map(&Jason.encode!/1)
    |> Enum.intersperse("\n")
  end

  # Do not explode calendar structs into maps -- Jason encodes them
  # as ISO8601 strings, the same way they are encoded in the sync content
  defp transform(%DateTime{} = data), do: data
  defp transform(%NaiveDateTime{} = data), do: data
  defp transform(%Date{} = data), do: data

  defp transform(struct) when is_struct(struct) do
    struct
    |> Map.from_struct()
    |> Map.drop([:__meta__, :inserted_at, :updated_at, :change_suggestions])
    |> Map.new(fn {k, v} -> {k, transform(v)} end)
  end

  defp transform(list) when is_list(list), do: Enum.map(list, &transform/1)
  defp transform(map) when is_map(map), do: Map.new(map, fn {k, v} -> {k, transform(v)} end)
  defp transform(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> transform()
  defp transform(data), do: data

  defp get_sync_secret() do
    Sanbase.Utils.Config.module_get(Sanbase.Metric.Registry.Sync, :sync_secret)
  end

  defp get_export_secret() do
    Sanbase.Utils.Config.module_get(Sanbase.Metric.Registry.Sync, :export_secret)
  end

  # An empty configured secret must not let an empty `?secret=` through.
  defp valid_secret?(secret, expected)
       when is_binary(secret) and is_binary(expected) and expected != "" do
    Plug.Crypto.secure_compare(secret, expected)
  end

  defp valid_secret?(_secret, _expected), do: false
end

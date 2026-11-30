defmodule SanbaseWeb.Plug.RedactedLoggerTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SanbaseWeb.Plug.RedactedLogger

  test "redacts secret path segments" do
    assert RedactedLogger.redact_path("/telegram/s3cr3t") == "/telegram/[REDACTED]"
    assert RedactedLogger.redact_path("/bot/login/s3cr3t") == "/bot/login/[REDACTED]"

    assert RedactedLogger.redact_path("/bot/login/s3cr3t/user") ==
             "/bot/login/[REDACTED]/[REDACTED]"

    assert RedactedLogger.redact_path("/mailjet/webhook/s3cr3t") == "/mailjet/webhook/[REDACTED]"
    assert RedactedLogger.redact_path("/ses/webhook/s3cr3t") == "/ses/webhook/[REDACTED]"

    assert RedactedLogger.redact_path("/santiment_team_members/s3cr3t") ==
             "/santiment_team_members/[REDACTED]"

    assert RedactedLogger.redact_path("/monitored_twitter_handles/s3cr3t") ==
             "/monitored_twitter_handles/[REDACTED]"

    assert RedactedLogger.redact_path("/projects_data_reader_webhook/s3cr3t") ==
             "/projects_data_reader_webhook/[REDACTED]"

    assert RedactedLogger.redact_path("/projects_data_validator_webhook/s3cr3t") ==
             "/projects_data_validator_webhook/[REDACTED]"
  end

  # The router matches on `conn.path_info`, which has the empty segments dropped,
  # so these paths still reach the secret routes and must be redacted too.
  test "redacts secrets in paths with empty segments" do
    for path <- [
          "//telegram/s3cr3t",
          "/telegram//s3cr3t",
          "/telegram/s3cr3t/",
          "//bot/login//s3cr3t",
          "/mailjet//webhook/s3cr3t",
          "//ses/webhook//s3cr3t"
        ] do
      redacted = RedactedLogger.redact_path(path)
      refute redacted =~ "s3cr3t", "secret leaked for #{path}: #{redacted}"
      assert redacted =~ "[REDACTED]"
    end
  end

  # Path params with these names carry a secret. A new router route that uses
  # one of them fails this test until RedactedLogger redacts it.
  @secret_params ~w(secret path)

  # The router URL-decodes the segments before matching
  test "redacts secrets when the route prefix is URL-encoded" do
    assert RedactedLogger.redact_path("/%74elegram/s3cr3t") == "/%74elegram/[REDACTED]"

    assert RedactedLogger.redact_path("/mailjet/%77ebhook/s3cr3t") ==
             "/mailjet/%77ebhook/[REDACTED]"

    assert RedactedLogger.redact_path("/bot/%6Cogin/s3cr3t/user") ==
             "/bot/%6Cogin/[REDACTED]/[REDACTED]"

    # An encoded slash stays inside its segment, as in the router
    assert RedactedLogger.redact_path("/a%2Ftelegram/x") == "/a%2Ftelegram/x"
    # Malformed encoding does not raise
    assert RedactedLogger.redact_path("/%zz/x") == "/%zz/x"
  end

  test "every router route with a secret path param is redacted" do
    routes =
      for %{path: route_path} <- SanbaseWeb.Router.__routes__(),
          segments = String.split(route_path, "/", trim: true),
          Enum.any?(segments, &(&1 in Enum.map(@secret_params, fn p -> ":" <> p end))),
          uniq: true,
          do: segments

    # Guards against the filter above silently matching nothing
    assert ["telegram", ":path"] in routes

    for segments <- routes do
      path =
        Enum.map_join(segments, "/", fn
          ":" <> name -> if name in @secret_params, do: "s3cr3t", else: "x"
          segment -> segment
        end)

      redacted = RedactedLogger.redact_path("/" <> path)

      refute redacted =~ "s3cr3t",
             "secret leaked for route /#{Enum.join(segments, "/")}: #{redacted}. " <>
               "Add the route to SanbaseWeb.Plug.RedactedLogger."
    end
  end

  test "the request log line does not contain the secret" do
    for path <- [
          "/telegram/s3cr3t",
          "//telegram/s3cr3t",
          "/telegram//s3cr3t",
          "/%74elegram/s3cr3t"
        ] do
      # Full URL, otherwise a leading "//" is parsed as the start of a host
      conn = Plug.Test.conn(:post, "http://www.example.com" <> path)
      opts = RedactedLogger.init(log: :warning)

      log =
        capture_log(fn ->
          conn
          |> RedactedLogger.call(opts)
          |> Plug.Conn.send_resp(200, "ok")
        end)

      assert log =~ "POST"
      assert log =~ "[REDACTED]"
      refute log =~ "s3cr3t", "secret leaked for #{path}: #{log}"
    end
  end

  test "leaves other paths untouched" do
    for path <- ["/", "/graphql", "/telegram", "/bot/login", "/mailjet/other/x", "/api/v1/x"] do
      assert RedactedLogger.redact_path(path) == path
    end
  end
end

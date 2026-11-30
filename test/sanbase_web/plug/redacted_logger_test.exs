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

  test "the request log line does not contain the secret" do
    for path <- ["/telegram/s3cr3t", "//telegram/s3cr3t", "/telegram//s3cr3t"] do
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

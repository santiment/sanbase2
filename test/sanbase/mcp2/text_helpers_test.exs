defmodule Sanbase.MCP2.TextHelpersTest do
  use ExUnit.Case, async: true

  alias Sanbase.MCP2.Csv
  alias Sanbase.MCP2.TimeWindow

  doctest Sanbase.MCP2.Csv
  doctest Sanbase.MCP2.TimeWindow

  test "quotes and line breaks in a CSV value do not break the row" do
    assert Csv.lines(["a"], [["x \"y\"\n z"]]) == ["a", ~s("x ""y"" z")]
  end

  test "both ends of the window accept dates, datetimes and utc_now" do
    assert TimeWindow.parse("2026-01-01", "2026-01-02T10:00:00Z") ==
             {:ok, {~U[2026-01-01 00:00:00Z], ~U[2026-01-02 10:00:00Z]}}

    assert {:ok, {from, to}} = TimeWindow.parse("utc_now-7d", "utc_now")
    assert DateTime.diff(to, from) == 7 * 86_400

    assert TimeWindow.parse("2026-01-01T02:00:00+02:00", "2026-01-02T00:00:00") ==
             {:ok, {~U[2026-01-01 00:00:00Z], ~U[2026-01-02 00:00:00Z]}}
  end

  test "wrong windows are rejected" do
    for {from, to, message} <- [
          {nil, "utc_now", "from is required"},
          {"utc_now-1d", nil, "to is required"},
          {"yesterday", "utc_now", "from is not a datetime"},
          {"utc_now-7", "utc_now", "from is not a datetime"},
          {"utc_now-0d", "utc_now", "from is not a datetime"},
          {"2026-01-02", "2026-01-01", "from must be before to"}
        ] do
      assert {:error, %{code: :invalid_argument, message: error}} = TimeWindow.parse(from, to)
      assert error =~ message
    end
  end
end

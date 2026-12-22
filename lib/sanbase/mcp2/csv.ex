defmodule Sanbase.MCP2.Csv do
  @moduledoc "The CSV tables in the tool responses."

  @doc """
  One line per row, the first one has the column names.

  ## Examples

      iex> Sanbase.MCP2.Csv.lines(["slug", "name"], [["a", "One, Inc"], ["b", nil]])
      ["slug,name", "a,\\"One, Inc\\"", "b,"]
  """
  @spec lines([String.t()], [[String.t() | number() | nil]]) :: [String.t()]
  def lines(columns, rows), do: Enum.map([columns | rows], &line/1)

  defp line(values), do: Enum.map_join(values, ",", &(&1 |> to_string() |> escape()))

  # A line break would look like a new row
  defp escape(value) do
    value = String.replace(value, ~r/\s*[\r\n]+\s*/, " ")

    if String.contains?(value, [",", "\""]),
      do: ~s("#{String.replace(value, "\"", "\"\"")}"),
      else: value
  end
end

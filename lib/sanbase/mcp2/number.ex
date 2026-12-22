defmodule Sanbase.MCP2.Number do
  @moduledoc "Numbers as the tools print them."

  @doc """
  A plain decimal, never in scientific notation and without trailing zeros.

  ## Examples

      iex> Sanbase.MCP2.Number.format(12_350_000.0)
      "12350000"

      iex> Sanbase.MCP2.Number.format(0.0000084213)
      "0.0000084213"

      iex> Sanbase.MCP2.Number.format(-1.5)
      "-1.5"
  """
  @spec format(number()) :: String.t()
  def format(value) when is_integer(value), do: Integer.to_string(value)

  def format(value) when is_float(value) do
    value
    |> Decimal.from_float()
    |> Decimal.normalize()
    |> Decimal.to_string(:normal)
    |> then(&if(&1 == "-0", do: "0", else: &1))
  end
end

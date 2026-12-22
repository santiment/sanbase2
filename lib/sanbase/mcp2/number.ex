defmodule Sanbase.MCP2.Number do
  @moduledoc "Numbers as the tools print them."

  @units [{1.0e12, "T"}, {1.0e9, "B"}, {1.0e6, "M"}, {1.0e3, "K"}]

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
  @spec format(number() | Decimal.t()) :: String.t()
  def format(value) when is_integer(value), do: Integer.to_string(value)
  def format(value) when is_float(value), do: value |> Decimal.from_float() |> format()

  def format(%Decimal{} = value) do
    value
    |> Decimal.normalize()
    |> Decimal.to_string(:normal)
    |> then(&if(&1 == "-0", do: "0", else: &1))
  end

  @doc """
  A number with 6 significant digits. The integer part is never rounded.

  ## Examples

      iex> Sanbase.MCP2.Number.significant(Decimal.new("57.8041930855196"))
      "57.8042"

      iex> Sanbase.MCP2.Number.significant(0.00000842134567)
      "0.00000842135"

      iex> Sanbase.MCP2.Number.significant(12_345_678.9)
      "12345679"
  """
  @spec significant(number() | Decimal.t()) :: String.t()
  def significant(value) do
    value = to_decimal(value)

    if Decimal.compare(Decimal.abs(value), 100_000) == :lt,
      do:
        Decimal.Context.with(%Decimal.Context{precision: 6}, fn -> Decimal.add(value, 0) end)
        |> format(),
      else: value |> Decimal.round(0) |> format()
  end

  @doc """
  A rounded number for a snapshot, where the scale matters and not the digits.

  ## Examples

      iex> Sanbase.MCP2.Number.compact(3_123_456_789)
      "3.12B"

      iex> Sanbase.MCP2.Number.compact(-1_985_400.28)
      "-1.99M"

      iex> Sanbase.MCP2.Number.compact(999_999)
      "1M"

      iex> Sanbase.MCP2.Number.compact(12.5)
      "12.5"
  """
  @spec compact(number() | Decimal.t()) :: String.t()
  def compact(value) do
    value = to_float(value)

    # 999,999 rounds up to 1M and not to 1000K
    case Enum.find(@units, fn {size, _} -> abs(value) >= size * 0.999995 end) do
      nil -> format(Float.round(value, 2))
      {size, unit} -> format(Float.round(value / size, 2)) <> unit
    end
  end

  @doc """
  ## Examples

      iex> Sanbase.MCP2.Number.change(4.812)
      "+4.8"

      iex> Sanbase.MCP2.Number.change(Decimal.new("-2.06"))
      "-2.1"
  """
  @spec change(number() | Decimal.t()) :: String.t()
  def change(value) do
    rounded = value |> to_float() |> Float.round(1)
    if(rounded > 0, do: "+", else: "") <> format(rounded)
  end

  defp to_decimal(value) when is_float(value), do: Decimal.from_float(value)
  defp to_decimal(value), do: Decimal.new(value)

  defp to_float(%Decimal{} = value), do: Decimal.to_float(value)
  defp to_float(value), do: value / 1
end

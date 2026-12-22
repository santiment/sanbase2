defmodule Sanbase.MCP2.Error do
  @moduledoc """
  A failed tool call: a stable code, a one sentence cause and lines that say how
  to fix it. Rendered as text and tagged `[permanent]` or `[transient]`, see
  `Sanbase.MCP.ToolError`.
  """

  alias Sanbase.MCP.ToolError

  @enforce_keys [:code, :message]
  defstruct [:code, :message, hints: [], permanence: :permanent]

  @type t :: %__MODULE__{
          code: atom(),
          message: String.t(),
          hints: [String.t()],
          permanence: :permanent | :transient
        }

  @similarity_threshold 0.75

  @doc "An error that the same arguments will always produce."
  @spec permanent(atom(), String.t(), [String.t()]) :: t()
  def permanent(code, message, hints \\ []),
    do: %__MODULE__{code: code, message: message, hints: hints}

  @doc "An error that may go away when the call is retried."
  @spec transient(atom(), String.t(), [String.t()]) :: t()
  def transient(code, message, hints \\ []),
    do: %__MODULE__{code: code, message: message, hints: hints, permanence: :transient}

  @spec to_text(t()) :: String.t()
  def to_text(%__MODULE__{} = error) do
    first_line = ToolError.tag(error.permanence, "#{error.code}: #{error.message}")

    Enum.join([first_line | error.hints], "\n")
  end

  @doc """
  The candidates most similar to `value`, best first. Case is ignored.

  ## Examples

      iex> Sanbase.MCP2.Error.closest("markt", ["Social", "Market"])
      ["Market"]

      iex> Sanbase.MCP2.Error.closest("zzz", ["Social", "Market"])
      []
  """
  @spec closest(String.t(), [String.t()], pos_integer()) :: [String.t()]
  def closest(value, candidates, count \\ 5) do
    value = String.downcase(value)

    candidates
    |> Enum.map(&{String.jaro_distance(value, String.downcase(&1)), &1})
    |> Enum.filter(fn {similarity, _} -> similarity >= @similarity_threshold end)
    |> Enum.sort_by(fn {similarity, candidate} -> {-similarity, candidate} end)
    |> Enum.take(count)
    |> Enum.map(fn {_, candidate} -> candidate end)
  end
end

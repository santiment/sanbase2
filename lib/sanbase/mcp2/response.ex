defmodule Sanbase.MCP2.Response do
  @moduledoc """
  The text layout shared by all v2 tools: one text block with a `# tool · ...`
  header line, the body, and a `## notes` section when there is something to add.
  """

  alias Anubis.Server.Frame
  alias Anubis.Server.Response
  alias Sanbase.MCP2.Error

  @type section :: String.t() | [String.t()]

  @spec ok(String.t(), Frame.t()) :: {:reply, Response.t(), Frame.t()}
  def ok(text, %Frame{} = frame), do: {:reply, Response.text(Response.tool(), text), frame}

  @spec error(Error.t(), Frame.t()) :: {:reply, Response.t(), Frame.t()}
  def error(%Error{} = error, %Frame{} = frame),
    do: {:reply, Response.error(Response.tool(), Error.to_text(error)), frame}

  @doc """
  Build the text of a response.

  ## Examples

      iex> Sanbase.MCP2.Response.render(["search_metrics", "2 of 2"], ["- a", "- b"], ["next_offset: 2"])
      "# search_metrics · 2 of 2\\n- a\\n- b\\n## notes\\n- next_offset: 2"

      iex> Sanbase.MCP2.Response.render(["search_metrics", nil], "- a", [])
      "# search_metrics\\n- a"
  """
  @spec render([String.t() | nil], section(), [String.t() | nil]) :: String.t()
  def render(header_parts, body, notes) do
    header = "# " <> (header_parts |> Enum.reject(&is_nil/1) |> Enum.join(" · "))

    notes_section =
      case Enum.reject(notes, &is_nil/1) do
        [] -> []
        notes -> ["## notes" | Enum.map(notes, &"- #{&1}")]
      end

    [header, body, notes_section] |> List.flatten() |> Enum.join("\n")
  end

  @doc "The note that points to the next page, nil when there is none."
  @spec next_offset(non_neg_integer(), non_neg_integer(), non_neg_integer()) :: String.t() | nil
  def next_offset(offset, returned, total) when returned > 0 and offset + returned < total,
    do: "next_offset: #{offset + returned}"

  def next_offset(_offset, _returned, _total), do: nil
end

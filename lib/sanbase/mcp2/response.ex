defmodule Sanbase.MCP2.Response do
  @moduledoc """
  The text layout shared by all v2 tools: one text block with a `# tool · ...`
  header line, the body, and a `## notes` section when there is something to add.
  """

  alias Anubis.Server.Frame
  alias Anubis.Server.Response
  alias Sanbase.MCP2.Error
  alias Sanbase.MCP2.Widgets

  @type section :: String.t() | [String.t()]

  @spec ok(String.t(), Frame.t()) :: {:reply, Response.t(), Frame.t()}
  def ok(text, %Frame{} = frame), do: {:reply, Response.text(Response.tool(), text), frame}

  @doc """
  The text, with data for the widget of the tool.

  Some clients show the model the structured content instead of the text. So only the clients
  that can draw the widget get it.
  """
  @spec with_widget(String.t(), map(), Frame.t()) :: {:reply, Response.t(), Frame.t()}
  def with_widget(text, data, %Frame{} = frame) do
    {:reply, response, frame} = ok(text, frame)

    if Widgets.supported?(frame),
      do: {:reply, %{response | structured_content: data}, frame},
      else: {:reply, response, frame}
  end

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

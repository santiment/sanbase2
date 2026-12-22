defmodule Sanbase.Knowledge.AcademyMetricDoc do
  @moduledoc """
  Reads the structured part of an Academy metric page: what the metric is, how to read
  it, its unit and which metric names the page documents.

  The pages share a layout (`## Definition` or `## Description`, `## Measuring Unit`,
  `## Full List of Metrics`), so this is plain parsing with no model involved. A field
  the page does not have is left out and reported in `parse_warnings`.

  The result is stored as is in `academy_articles.metric_doc`. Whether a name is a live
  metric is for the reader of the doc to check, as metrics come and go between reindexes.
  """

  alias Sanbase.Knowledge.AcademyMarkdown

  # Bump when the output of `parse/1` changes. The pages are then fetched and parsed
  # again, without new chunks and embeddings.
  @version 2

  @metric_pages_prefix "src/content/docs/resources/metrics/"
  # Reference pages about access, latency and the like. They name metrics as examples.
  @not_metric_pages [@metric_pages_prefix <> "details/", @metric_pages_prefix <> "index.mdx"]

  @definition_headings ["definition", "description", "overview"]
  @unit_headings ["measuring unit", "measuring units"]
  @api_headings ["sanapi", "api", "full list of metrics", "change metrics", "available metrics"]
  # "Use Case" sections are left out: they tell about single past events.
  @interpretation_heading ~r/interpret|how to read|usage guide|good to know|intuitive/

  @max_text_length 700
  @name ~r/^[a-z0-9][a-z0-9_.]+$/
  @name_list_item ~r/^\s*[-*]\s+((?:`[a-z0-9_.]+`(?:\s*(?:,|and|&)\s*)?)+)\s*(?:[-–—:]+\s*(.*))?$/s

  @type t :: %{String.t() => term()}

  def version(), do: @version

  @doc "Whether the file of the academy repository describes metrics."
  @spec metric_page?(String.t()) :: boolean()
  def metric_page?(github_path) do
    String.starts_with?(github_path, @metric_pages_prefix) and
      not String.starts_with?(github_path, @not_metric_pages)
  end

  @doc """
  Parse the raw page, frontmatter included. The keys are strings, as they come back from
  the database.
  """
  @spec parse(String.t()) :: t()
  def parse(markdown) when is_binary(markdown) do
    sections = markdown |> AcademyMarkdown.clean() |> sections()

    # A few pages start with the definition and give it no heading
    definition =
      first_text(sections, &(&1 in @definition_headings)) || first_text(sections, &(&1 == ""))

    items = sections |> Enum.flat_map(fn {_heading, lines} -> named_items(lines) end)
    unit_lines = lines_under(sections, &(&1 in @unit_headings))
    {unit, unit_note} = unit(unit_lines)
    metric_names = metric_names(markdown, sections, items)

    doc = %{
      "summary" => frontmatter_description(markdown),
      "definition" => definition,
      "interpretation" => first_text(sections, &Regex.match?(@interpretation_heading, &1)),
      "unit" => unit,
      "unit_note" => unit_note,
      "metric_units" => unit_lines |> named_items() |> texts_by_name(),
      "metric_definitions" =>
        sections
        |> definitions_under_headings(metric_names)
        |> Map.merge(definitions_in_lists(sections)),
      "metric_names" => metric_names
    }

    Map.put(doc, "parse_warnings", warnings(doc))
  end

  # Sections

  # [{downcased heading, lines}], the text above the first heading is under "".
  defp sections(markdown) do
    {sections, _in_code?} =
      markdown
      |> String.split("\n")
      |> Enum.reduce({[{"", []}], false}, fn line, {[{heading, lines} | rest] = acc, in_code?} ->
        fence? = String.match?(line, ~r/^\s*(```|~~~)/)

        case not in_code? and not fence? and Regex.run(~r/^\#{1,6}\s+(.+?)\s*#*\s*$/, line) do
          [_, title] ->
            {[{title |> AcademyMarkdown.clean_heading() |> String.downcase(), []} | acc], false}

          _ ->
            {[{heading, [line | lines]} | rest], in_code? != fence?}
        end
      end)

    sections
    |> Enum.map(fn {heading, lines} -> {heading, Enum.reverse(lines)} end)
    |> Enum.reverse()
  end

  defp lines_under(sections, heading_matches?) do
    Enum.find_value(sections, [], fn {heading, lines} ->
      if heading_matches?.(heading) and Enum.any?(lines, &(String.trim(&1) != "")), do: lines
    end)
  end

  defp first_text(sections, heading_matches?),
    do: sections |> lines_under(heading_matches?) |> plain_text() |> shorten()

  # Text

  # Prose only: the code blocks, formulas, tables and quotes do not read well in one line.
  defp plain_text(lines) do
    lines
    |> Enum.join("\n")
    |> String.replace(~r/^\s*(```|~~~).*?^\s*\1\s*$/ms, "")
    |> String.replace(~r/\$\$.*?\$\$/s, "")
    |> String.split(~r/\n\s*\n/)
    |> Enum.reject(&String.match?(&1, ~r/^\s*(\||>|-{3,}\s*$)/))
    |> Enum.map_join(" ", &inline/1)
    |> inline()
  end

  defp inline(text) do
    text
    |> String.replace(~r/\{\/\*.*?\*\/\}/s, "")
    |> String.replace(~r/!\[[^\]]*\]\([^)]*\)/, "")
    |> String.replace(~r/\[([^\]]*)\]\((?:<[^>]*>|(?:[^()]|\([^()]*\))*)\)/, "\\1")
    |> String.replace(~r/(\*\*|__)(.+?)\1/s, "\\2")
    |> String.replace("`", "")
    |> String.replace(~r/^\s*[-*]\s+/m, "")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end

  @doc "Cut the text after the last whole sentence that fits. Nil when there is no text."
  @spec shorten(String.t(), pos_integer()) :: String.t() | nil
  def shorten(text, max_length \\ @max_text_length)
  def shorten("", _max_length), do: nil

  def shorten(text, max_length) do
    if String.length(text) <= max_length do
      text
    else
      cut = String.slice(text, 0, max_length)

      case Regex.run(~r/^.*[.!?](?=\s)/s, cut) do
        [sentences] -> sentences
        nil -> String.trim_trailing(cut) <> "..."
      end
    end
  end

  # The first paragraph is the unit, what follows explains it. A list gives the units of
  # different metrics, so there is no unit of the whole page.
  defp unit(lines) do
    if not Enum.any?(lines, &String.match?(&1, ~r/^\s*[-*]\s+/)) do
      {unit, note} =
        lines
        |> Enum.drop_while(&(String.trim(&1) == ""))
        |> Enum.split_while(&(String.trim(&1) != ""))

      {unit |> plain_text() |> shorten(120), note |> plain_text() |> shorten(300)}
    else
      # Without metric names in the list the reader has to match them, so show it all
      {nil, if(named_items(lines) == [], do: lines |> list_text() |> shorten(300))}
    end
  end

  defp list_text(lines),
    do:
      lines
      |> Enum.join("\n")
      |> String.replace(~r/\n\s*[-*]\s+/, "; ")
      |> String.trim_leading("; ")
      |> inline()

  # Metric names

  # The "- `name` - text" and "- `name_a` and `name_b` - text" list items. The text of an
  # item can go on over the next, indented lines.
  defp named_items(lines) do
    lines
    |> Enum.chunk_while(
      nil,
      fn line, item ->
        cond do
          String.match?(line, ~r/^\s*[-*]\s+/) -> {:cont, item, line}
          item && String.match?(line, ~r/^\s+\S/) -> {:cont, item <> " " <> String.trim(line)}
          true -> {:cont, item, nil}
        end
      end,
      &{:cont, &1, nil}
    )
    |> Enum.reject(&is_nil/1)
    |> Enum.flat_map(fn item ->
      case Regex.run(@name_list_item, item) do
        [_, names | text] ->
          text = text |> List.first() |> to_string() |> inline() |> shorten()
          for [_, name] <- Regex.scan(~r/`([^`]+)`/, names), name?(name), do: {name, text}

        nil ->
          []
      end
    end)
  end

  defp definitions_in_lists(sections) do
    sections
    |> Enum.reject(fn {heading, _lines} -> heading in @unit_headings end)
    |> Enum.flat_map(fn {_heading, lines} -> named_items(lines) end)
    |> texts_by_name()
  end

  # "### Active Deposits" on a page of several metrics defines `active_deposits`
  defp definitions_under_headings(sections, metric_names) do
    for {heading, lines} <- sections,
        name = String.replace(heading, ~r/[^a-z0-9.]+/, "_"),
        name in metric_names,
        text = lines |> plain_text() |> shorten(),
        into: %{},
        do: {name, text}
  end

  defp texts_by_name(items) do
    items
    |> Enum.reject(fn {_name, text} -> is_nil(text) end)
    |> Enum.uniq_by(&elem(&1, 0))
    |> Map.new()
  end

  # Only the places where a page says "this is one of my metrics". A name in the middle
  # of a sentence is often a metric of another page.
  defp metric_names(markdown, sections, items) do
    in_queries = Regex.scan(~r/getMetric\s*\(\s*metric:\s*"([^"]+)"/, markdown)

    in_api_sections =
      for {heading, lines} <- sections,
          heading in @api_headings or String.starts_with?(heading, "sanapi"),
          line <- lines,
          match <- Regex.scan(~r/`([^`\s]+)`|^\s*[-*]\s+([a-z0-9_.]+)\s*$/, line),
          do: match

    (in_queries ++ in_api_sections)
    |> Enum.map(&List.last/1)
    |> Enum.concat(Enum.map(items, &elem(&1, 0)))
    |> Enum.filter(&name?/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp name?(name), do: String.match?(name, @name)

  # Frontmatter

  defp frontmatter_description(markdown) do
    with [_, frontmatter] <- Regex.run(~r/\A\s*---\r?\n(.*?)\r?\n---/s, markdown),
         [_, description] <- Regex.run(~r/^description:[ \t]*(.+)$/m, frontmatter) do
      description
      |> String.trim()
      |> String.trim("\"")
      |> String.trim("'")
      |> inline()
      |> shorten()
    else
      _ -> nil
    end
  end

  defp warnings(doc) do
    for {field, warning} <- [
          {"summary", "no description in the frontmatter"},
          {"definition", "no Definition or Description section"},
          {"unit", "no Measuring Unit section"},
          {"metric_names", "no metric names"}
        ],
        doc[field] in [nil, []],
        field != "unit" or (doc["metric_units"] == %{} and is_nil(doc["unit_note"])),
        do: warning
  end
end

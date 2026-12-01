defmodule Sanbase.ExAudit.Patch do
  @moduledoc """
  Renders an `ExAudit.Diff` patch as safe HTML.

  Primitive changes are rendered as `old → new`. List changes (embeds like docs,
  tables and selectors, or lists like parameters) are rendered one element per
  line, marked `+` (added), `−` (removed) or `~` (changed), with the element
  index. Embedded structs are shown by their non-nil fields only, so
  `%Doc{link: "https://..."}` is shown as just the (clickable) link.

  NOTE: The Tailwind classes used here must also appear somewhere under
  lib/sanbase_web, as lib/sanbase is not scanned by Tailwind.
  """

  import PhoenixHTMLHelpers.Tag, only: [content_tag: 2, content_tag: 3]

  def format_patch(%{patch: patch}) when is_map(patch) do
    changes =
      Enum.map(patch, fn {field, change} ->
        content_tag(:li, [
          content_tag(:strong, text(to_string(field))),
          text(": "),
          format_change(change)
        ])
      end)

    content_tag(:ul, changes, class: "list-disc list-inside")
  end

  def format_patch(_), do: Phoenix.HTML.raw("")

  defp format_change({:changed, {:primitive_change, old, new}}),
    do: [text(inspect(old)), text(" → "), text(inspect(new))]

  defp format_change({:changed, [_ | _] = list_changes}) do
    content_tag(:ul, Enum.map(list_changes, &format_list_change/1), class: "ml-4")
  end

  # Braces keep the grouping visible when maps are nested: `a: {b: 1 → 2, c: 3 → 4}`
  defp format_change({:changed, nested}) when is_map(nested),
    do: [text("{"), format_nested(nested), text("}")]

  defp format_change({:added, value}), do: marked(:added, nil, format_element(value))
  defp format_change({:removed, value}), do: marked(:removed, nil, format_element(value))
  defp format_change(other), do: text(inspect(other))

  defp format_list_change({:added_to_list, index, value}),
    do: content_tag(:li, marked(:added, index, format_element(value)))

  defp format_list_change({:removed_from_list, index, value}),
    do: content_tag(:li, marked(:removed, index, format_element(value)))

  defp format_list_change({:changed_in_list, index, changes}),
    do: content_tag(:li, marked(:changed, index, format_element_change(changes)))

  defp format_list_change(other), do: content_tag(:li, text(inspect(other)))

  # The diff of two list elements: either a map of field changes (embeds, maps)
  # or a primitive change (strings, numbers)
  defp format_element_change({:primitive_change, old, new}),
    do: [format_element(old), text(" → "), format_element(new)]

  defp format_element_change(changes) when is_map(changes) and not is_struct(changes),
    do: format_nested(changes)

  defp format_element_change(other), do: text(inspect(other))

  defp format_nested(changes) do
    changes
    |> Enum.map(fn {key, change} -> [text(to_string(key)), text(": "), format_change(change)] end)
    |> Enum.intersperse(text(", "))
  end

  defp marked(kind, index, content) do
    {sign, class} =
      case kind do
        :added -> {"+", "text-success"}
        :removed -> {"−", "text-error"}
        :changed -> {"~", "text-warning"}
      end

    index_tag =
      if index, do: content_tag(:span, text("[#{index}] "), class: "opacity-60"), else: ""

    content_tag(:span, [text(sign <> " "), index_tag, content], class: class)
  end

  defp format_element("http" <> _ = url) do
    if String.starts_with?(url, ["http://", "https://"]) do
      content_tag(:a, text(url),
        href: url,
        target: "_blank",
        rel: "noopener noreferrer",
        class: "link break-all"
      )
    else
      text(url)
    end
  end

  defp format_element(value) when is_binary(value), do: text(value)

  defp format_element(%{__struct__: module} = struct) do
    if String.Chars.impl_for(struct) do
      # DateTime, Date, etc.
      text(to_string(struct))
    else
      # Embedded schemas like Doc, Table, Selector: show only the set fields and
      # when there is a single one, only its value
      struct
      |> Map.from_struct()
      |> Map.drop([:__meta__])
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> case do
        [{_key, value}] -> format_element(value)
        fields -> format_fields(fields, module)
      end
    end
  end

  defp format_element(map) when is_map(map) do
    map
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> format_fields(nil)
  end

  defp format_element(value), do: text(inspect(value))

  defp format_fields([], module), do: text(if(module, do: inspect(module), else: "%{}"))

  defp format_fields(fields, _module) do
    fields
    |> Enum.map(fn {k, v} -> [text(to_string(k)), text(": "), format_element(v)] end)
    |> Enum.intersperse(text(", "))
  end

  defp text(string), do: Phoenix.HTML.html_escape(string)
end

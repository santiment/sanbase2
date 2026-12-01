defmodule SanbaseWeb.Graphql.Resolvers.HistogramValuesResolver do
  @moduledoc ~s"""
  Resolves the `values` field of `histogramData`, which is of the union type `ValueList`.

  The concrete type of the union is decided by the shape of the data. If the query
  selects fields only on union members that differ from the concrete type, GraphQL
  would silently return an empty object (`values: {}`). Instead of that, return an
  error that explains which type the data is and how to query it.
  """

  @doc ~s"""
  Pick the concrete `ValueList` union member based on the shape of the data.
  Empty data resolves to `:float_list`.
  """
  @spec resolve_type(map()) :: atom()
  def resolve_type(%{data: [value | _]}) when is_number(value), do: :float_list
  def resolve_type(%{data: [value | _]}) when is_binary(value), do: :string_list

  def resolve_type(%{data: [%{range: [r | _], value: value} | _]})
      when is_number(r) and is_number(value),
      do: :float_range_float_value_list

  def resolve_type(%{data: [%{range: [%DateTime{} | _], value: value} | _]})
      when is_number(value),
      do: :datetime_range_float_value_list

  def resolve_type(%{data: [%{address: address, label: label, value: value} | _]})
      when is_binary(label) and is_binary(address) and is_number(value),
      do: :string_address_string_label_float_value_list

  def resolve_type(%{data: [%{address: address, value: value} | _]})
      when is_binary(address) and is_number(value),
      do: :string_address_float_value_list

  def resolve_type(%{
        data: [%{datetime: %DateTime{}, value: [%{staking_pool: pool, valuation: v} | _]} | _]
      })
      when is_binary(pool) and is_number(v),
      do: :eth2_staking_pools_validators_count_over_time_list

  def resolve_type(%{data: [%{label: label, value: value} | _]})
      when is_binary(label) and is_number(value),
      do: :string_label_float_value_list

  def resolve_type(%{data: []}), do: :float_list

  @doc ~s"""
  Resolver for the `values` field of the `histogram_data` object.

  Returns an error if the data is not empty, the query does not select any field
  on the concrete type the data resolves to, but selects fields on other union
  members.

  Meta fields like `__typename` are not counted as selected fields, and
  selections omitted via `@skip`/`@include` are not counted either.
  """
  def values(%{values: %{data: data} = values} = parent, _args, resolution) do
    # Empty data resolves to FloatList, which is likely not what the query selects,
    # but there's nothing to lose, so do not return an error in that case.
    with false <- data == [],
         type = resolve_type(values),
         [] <- selected_fields(resolution, type),
         [_ | _] = selected_types <- other_selected_types(resolution, type) do
      {:error, mismatch_error(Map.get(parent, :metric), type, selected_types, resolution)}
    else
      _ -> {:ok, values}
    end
  end

  def values(parent, _args, _resolution), do: {:ok, Map.get(parent, :values)}

  # Private functions

  # The fields the query selects on the given union member type. Absinthe's projection
  # handles inline fragments, named fragments and the @skip/@include directives.
  defp selected_fields(resolution, type) do
    resolution
    |> Absinthe.Resolution.project(type)
    |> Enum.reject(&String.starts_with?(&1.name, "__"))
  end

  # The names of the other union members on which the query selects fields
  defp other_selected_types(resolution, type) do
    %{types: member_types} = Absinthe.Schema.lookup_type(resolution.schema, :value_list)

    for member_type <- member_types,
        member_type != type,
        selected_fields(resolution, member_type) != [] do
      %{name: name} = Absinthe.Schema.lookup_type(resolution.schema, member_type)
      name
    end
  end

  defp mismatch_error(metric, type, selected_types, resolution) do
    %{name: type_name} = Absinthe.Schema.lookup_type(resolution.schema, type)

    metric_str = if metric, do: "Metric '#{metric}'", else: "The metric"
    selected_str = " (selected: #{Enum.join(selected_types, ", ")})"

    """
    #{metric_str} returns histogram data of type #{type_name}, but the query does not \
    select any fields on it#{selected_str}, so the data would be returned empty. \
    Query it like this: values { #{fragment_suggestion(type, resolution)} }\
    """
  end

  defp fragment_suggestion(type, resolution) do
    %{name: type_name} = object = Absinthe.Schema.lookup_type(resolution.schema, type)
    "... on #{type_name} { #{object_fields_str(object, resolution)} }"
  end

  defp object_fields_str(%Absinthe.Type.Object{fields: fields}, resolution) do
    fields
    |> Map.values()
    |> Enum.reject(&String.starts_with?(&1.name, "__"))
    |> Enum.sort_by(& &1.name)
    |> Enum.map_join(" ", fn field ->
      name = resolution.adapter.to_external_name(field.name, :field)

      inner_type =
        Absinthe.Schema.lookup_type(resolution.schema, Absinthe.Type.unwrap(field.type))

      case inner_type do
        %Absinthe.Type.Object{} -> "#{name} { #{object_fields_str(inner_type, resolution)} }"
        _ -> name
      end
    end)
  end
end

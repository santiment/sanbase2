defmodule SanbaseWeb.Graphql.DocumentProvider.Utils do
  @compile {:inline,
            cache_key_from_params: 2, variables_from_params: 1, params_variables_to_map: 1}

  @doc ~s"""
  Extract the query and variables from the params map and genenrate a cache key from them
  The query is fetched as is.
  The variables that are valid datetime types (have the `from` or `to` name and valid value)
  are converted to Elixir DateTime type before being used. This is done because
  the datetimes are rounded so all datetimes in a N minute buckets have the same cache key

  The other param types are not cast as they would be used the same way in both
  places where the cache key is calculated.
  """
  @spec cache_key_from_params(map(), map()) :: any()
  def cache_key_from_params(params, permissions) do
    query = Map.get(params, "query", "")
    variables = variables_from_params(params)

    SanbaseWeb.Graphql.Cache.cache_key({query, permissions}, variables,
      ttl: 120,
      max_ttl_offset: 90
    )
  end

  @doc ~s"""
  Return the top-level fields that the document executes. These are its queries or
  mutations.

  Only the operation that is executed is taken. A document can hold more than one
  operation and the request names the one to run.

  The top-level selections of an operation are not only fields - the queries can also
  be wrapped in inline fragments and fragment spreads, which are expanded here.

  The selections excluded by `@skip` and `@include` are not returned, as they are not
  executed.

  This also runs for documents that failed validation, so there can be no operation to
  execute and a spread can name a fragment that is not defined or that is part of a
  cycle. Such spreads expand to no fields.

  Every fragment is expanded only once, so the fields of a fragment that is spread more
  than once are returned once.
  """
  @spec root_fields(Absinthe.Blueprint.t(), Keyword.t()) :: [
          Absinthe.Blueprint.Document.Field.t()
        ]
  def root_fields(%Absinthe.Blueprint{fragments: fragments} = blueprint, opts \\ []) do
    case Absinthe.Blueprint.current_operation(blueprint) do
      %{selections: selections} ->
        expand_selections(selections, fragments, opts)

      nil ->
        []
    end
  end

  @doc ~s"""
  Return the fields reachable from `selections` by expanding inline fragments and named
  fragment spreads against `fragments` (a list of fragments or a map keyed by fragment name).

  Every fragment is expanded at most once, so cycles stop and diamond fragment graphs do
  not cause exponential work.

  ## Options
    - `:skip_excluded?` - when `true` (default), selections flagged `:skip` by `@skip` /
      `@include` are omitted and skipped spreads do not mark their fragment as expanded.
  """
  @spec expand_selections(
          [Absinthe.Blueprint.Document.selection_t()],
          [Absinthe.Blueprint.Document.Fragment.Named.t()] | map(),
          Keyword.t()
        ) :: [Absinthe.Blueprint.Document.Field.t()]
  def expand_selections(selections, fragments, opts \\ []) do
    skip_excluded? = Keyword.get(opts, :skip_excluded?, true)
    fragments_map = if is_map(fragments), do: fragments, else: Map.new(fragments, &{&1.name, &1})
    {fields, _fragments_map} = do_expand_selections(selections, fragments_map, skip_excluded?)

    fields
  end

  # A fragment is removed from the map when it is expanded and the map is threaded
  # through the whole traversal. Every fragment is expanded at most once per call,
  # so a cycle stops and fragments that spread each other many times cannot make the
  # work grow exponentially. Spreading a fragment again would only repeat its fields.
  #
  # When `skip_excluded?` is true, a skipped spread does not remove its fragment from
  # the map, so a later spread of the same fragment that is not skipped still expands it.
  defp do_expand_selections(selections, fragments_map, skip_excluded?) do
    Enum.flat_map_reduce(selections, fragments_map, fn
      # Set by the Absinthe directives phase for `@skip(if: true)` and
      # `@include(if: false)`
      %{flags: %{skip: _}}, fragments_map when skip_excluded? ->
        {[], fragments_map}

      %Absinthe.Blueprint.Document.Field{} = field, fragments_map ->
        {[field], fragments_map}

      %Absinthe.Blueprint.Document.Fragment.Inline{selections: selections}, fragments_map ->
        do_expand_selections(selections, fragments_map, skip_excluded?)

      %Absinthe.Blueprint.Document.Fragment.Spread{name: name}, fragments_map ->
        case Map.pop(fragments_map, name) do
          {%{selections: selections}, fragments_map} ->
            do_expand_selections(selections, fragments_map, skip_excluded?)

          {nil, fragments_map} ->
            {[], fragments_map}
        end

      _, fragments_map ->
        {[], fragments_map}
    end)
  end

  defp variables_from_params(params) do
    params_variables_to_map(params)
    |> Enum.map(fn
      {key, value} when is_binary(value) ->
        case DateTime.from_iso8601(value) do
          {:ok, datetime, _} -> {key, datetime}
          _ -> {key, value}
        end

      pair ->
        pair
    end)
    |> Map.new()
  end

  defp params_variables_to_map(params) do
    case Map.get(params, "variables") do
      map when is_map(map) -> map
      vars when is_binary(vars) and vars != "" -> vars |> Jason.decode!()
      _ -> %{}
    end
  end
end

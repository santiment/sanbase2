defmodule SanbaseWeb.Graphql.DocumentProvider do
  @moduledoc ~s"""
  Custom Absinthe DocumentProvider for more effective caching.

  Absinthe phases have one main difference compared to plugs - all phases must run
  and cannot be halted. But phases can be jumped over by returning
  `{:jump, result, destination_phase}`

  This module makes use of 2 new phases - a `CacheDocument` phase and `Idempotent`
  phase.

  If the value is present in the cache it is put in the blueprint and the execution
  jumps to the Idempotent phase, effectively skipping the Absinthe's Resolution
  and Result phases. Result is the last phase in the pipeline so the Idempotent
  phase is inserted after it.

  If the value is not present in the cache, the Absinthe's default Resolution and
  Result phases are being executed and the new DocumentCache and Idempotent phases
  are doing nothing.

  In the end there's a `before_send` hook that adds the result into the cache.
  """
  @behaviour Absinthe.Plug.DocumentProvider

  alias SanbaseWeb.Graphql.Cache

  @doc false
  @impl true
  def pipeline(%Absinthe.Plug.Request.Query{pipeline: pipeline}) do
    pipeline
    |> Absinthe.Pipeline.insert_before(
      Absinthe.Phase.Document.Validation.Result,
      SanbaseWeb.Graphql.Phase.Document.Validation.MaxDepth
    )
    |> Absinthe.Pipeline.insert_before(
      Absinthe.Phase.Document.Validation.Result,
      SanbaseWeb.Graphql.Phase.Document.Validation.ProvidedNonNullArgumentsInFragments
    )
    |> Absinthe.Pipeline.insert_before(
      Absinthe.Phase.Document.Complexity.Analysis,
      SanbaseWeb.Graphql.Phase.Document.Complexity.Preprocess
    )
    |> Absinthe.Pipeline.insert_before(
      Absinthe.Phase.Document.Execution.Resolution,
      SanbaseWeb.Graphql.Phase.Document.Execution.CacheDocument
    )
    |> Absinthe.Pipeline.insert_after(
      Absinthe.Phase.Document.Result,
      SanbaseWeb.Graphql.Phase.Document.Execution.Idempotent
    )
    |> transform_for_persistent_term_backend()
  end

  @doc false
  @impl true
  def process(%Absinthe.Plug.Request.Query{document: nil} = query, _), do: {:cont, query}
  def process(%Absinthe.Plug.Request.Query{document: _} = query, _), do: {:halt, query}

  defp transform_for_persistent_term_backend(pipeline) do
    Enum.map(pipeline, fn
      Absinthe.Phase.Schema.InlineFunctions ->
        {Absinthe.Phase.Schema.InlineFunctions, inline_always: true}

      {Absinthe.Phase.Schema.Compile, options} ->
        {Absinthe.Phase.Schema.PopulatePersistentTerm, options}

      phase ->
        phase
    end)
  end
end

defmodule SanbaseWeb.Graphql.Phase.Document.Execution.CacheDocument do
  @moduledoc ~s"""
  Custom phase for obtaining the result from cache.
  In case the value is not present in the cache, the default Resolution and Result
  phases are ran. Otherwise the custom Resolution phase is ran and Result is jumped
  over.

  When calculating the cache key only some of the fields in the whole blueprint are
  taken into account. They are defined in the module attribute @cache_fields
  The only values that are converted to something else during constructing
  of the cache key are:
  - DateTime - It is rounded by TTL so all datetiems in a range yield the same cache key
  - Struct - All structs are converted to plain maps
  """
  use Absinthe.Phase

  alias SanbaseWeb.Graphql.Cache
  alias Sanbase.Billing.Subscription
  alias Sanbase.Billing.Subscription.Grant
  alias Sanbase.Billing.Plan.Bundle.Entitlement

  @compile inline: [add_cache_key_to_blueprint: 2, queries_in_request: 1]

  @cached_queries SanbaseWeb.Graphql.AbsintheBeforeSend.cached_queries()

  @spec run(Absinthe.Blueprint.t(), Keyword.t()) :: Absinthe.Phase.result_t()
  def run(bp_root, _) do
    queries_in_request = queries_in_request(bp_root)

    context = bp_root.execution.context

    cond do
      not Enum.any?(queries_in_request, &(&1 in @cached_queries)) ->
        {:ok, bp_root}

      # A shared access token widens what its holder can see. Neither read nor stored,
      # so its results never reach anyone else.
      Map.has_key?(context, :resolved_shared_access_token) ->
        {:ok, bp_root}

      true ->
        # Add keys that can affect the data the user can have access to. The user id
        # makes every logged-in user's entries their own: the response can hold their
        # votes, their own email, their private entities and more. Anonymous users
        # share entries.
        current_user = get_in(context, [:auth, :current_user])

        additional_keys_hash =
          {current_user && current_user.id, context.permissions, context[:is_moderator],
           context.requested_product_id, subscription_cache_key(context.auth.subscription),
           context.auth.plan, context.auth.auth_method,
           current_user && current_user.metric_access_level,
           current_user && current_user.available_metrics_lookback_days}
          |> Sanbase.Cache.hash()

        # The ttl/max_ttl_offset might be rewritten in case `caching_params`
        # are provided. The rewriting happens in the absinthe before_send function
        cache_key =
          SanbaseWeb.Graphql.Cache.cache_key(
            {"bp_root", additional_keys_hash},
            sanitize_blueprint(executed_document(bp_root)),
            ttl: 30,
            max_ttl_offset: 30
          )

        bp_root = add_cache_key_to_blueprint(bp_root, cache_key)

        case Cache.get(cache_key) do
          nil ->
            {:ok, bp_root}

          result ->
            # Storing it again `touch`es it, restarting the TTL timer - the same value
            # would be stored forever.
            Process.put(:do_not_cache_query, true)

            {:jump, %{bp_root | result: result},
             SanbaseWeb.Graphql.Phase.Document.Execution.Idempotent}
        end
    end
  end

  # Private functions

  defp queries_in_request(blueprint) do
    blueprint
    |> SanbaseWeb.Graphql.DocumentProvider.Utils.root_fields()
    |> Enum.map(fn %{name: name} -> Sanbase.Utils.Inflect.camelize(name, :lower) end)
  end

  # A document can hold more than one operation and the request names the one to
  # execute. The others are dropped, so the same document executed with a different
  # operation gets a different cache key.
  defp executed_document(%{operations: operations} = blueprint) do
    %{blueprint | operations: Enum.filter(operations, & &1.current)}
  end

  defp add_cache_key_to_blueprint(
         %{execution: %{context: context} = execution} = blueprint,
         cache_key
       ) do
    %{
      blueprint
      | execution: %{execution | context: Map.put(context, :query_cache_key, cache_key)}
    }
  end

  # Only the fields the cache key needs, so values interpolated into the query string can
  # be cached. Datetimes are rounded, so every one in a bucket gives the same key.
  defp sanitize_blueprint(%DateTime{} = dt), do: dt

  defp sanitize_blueprint({:argument_data, %{function: %{} = function}} = tuple) do
    function
    |> Sanbase.WatchlistFunction.watchlist_references()
    |> maybe_do_not_cache_watchlists()

    tuple
  end

  defp sanitize_blueprint({:argument_data, %{selector: %{base_projects: [_ | _]}} = data} = tuple) do
    data
    |> Sanbase.Project.ListSelector.watchlist_base_projects()
    |> maybe_do_not_cache_watchlists()

    tuple
  end

  defp sanitize_blueprint({:argument_data, _} = tuple), do: tuple

  # The Absinthe directives phase flags a field or a fragment with `skip` or `include`
  # after it evaluates `@skip` and `@include`. Their arguments can be variables, so the
  # same document can execute different selections. The values of the flags are module
  # names and the other flags do not affect the result.
  defp sanitize_blueprint({:flags, flags}) when is_map(flags) do
    {:flags, flags |> Map.take([:skip, :include]) |> Map.keys()}
  end

  defp sanitize_blueprint({a, b}), do: {a, sanitize_blueprint(b)}

  @cache_fields [
    :name,
    :argument_data,
    :selection_set,
    :selections,
    :fragments,
    :operations,
    :alias,
    :flags,
    :type_condition
  ]
  defp sanitize_blueprint(map) when is_map(map) do
    Map.take(map, @cache_fields)
    |> Enum.map(&sanitize_blueprint/1)
    |> Map.new()
  end

  defp sanitize_blueprint(list) when is_list(list) do
    Enum.map(list, &sanitize_blueprint/1)
  end

  defp sanitize_blueprint(data), do: data

  # What the access restrictions depend on, so a changed subscription gets new entries
  defp subscription_cache_key(nil), do: nil

  defp subscription_cache_key(%Subscription{} = subscription) do
    {subscription.plan_id, subscription.status,
     subscription |> Subscription.bundle_entitlement() |> Entitlement.cache_key(),
     subscription |> Subscription.grant() |> Grant.cache_key()}
  end

  # A private watchlist is accessible only by its owner, so a result built from it
  # depends on the user and must not be cached for everyone. Public watchlists give
  # the same result to everyone, so it can be cached.
  defp maybe_do_not_cache_watchlists([]), do: :ok

  defp maybe_do_not_cache_watchlists(references) do
    if not Sanbase.UserList.all_public?(references),
      do: Process.put(:do_not_cache_query, true)

    :ok
  end
end

defmodule SanbaseWeb.Graphql.Phase.Document.Execution.Idempotent do
  @moduledoc ~s"""
  A phase that does nothing and is inserted after the Absinthe's Result phase.
  `CacheDocument` phase jumps to this `Idempotent` phase if it finds the needed
  value in the cache so the Absinthe's Resolution and Result phases are skipped.
  """
  use Absinthe.Phase
  @spec run(Absinthe.Blueprint.t(), Keyword.t()) :: Absinthe.Phase.result_t()
  def run(bp_root, _), do: {:ok, bp_root}
end

defmodule SanbaseWeb.Graphql.Phase.Document.Validation.MaxDepth do
  @moduledoc """
  Rejects GraphQL documents whose selection nesting exceeds @max_depth.

  The existing complexity analyzer bounds total cost but does not stop a
  client from sending a deeply-nested query that hits a single expensive
  resolver repeatedly or exploits cycles in the schema. An explicit depth
  cap blocks introspection/DoS attempts that bypass complexity scoring.
  """
  use Absinthe.Phase

  @max_depth 15

  @spec run(Absinthe.Blueprint.t(), Keyword.t()) :: Absinthe.Phase.result_t()
  def run(bp_root, _) do
    fragments = Map.new(bp_root.fragments || [], fn f -> {f.name, f} end)

    max =
      bp_root.operations
      |> Enum.map(&operation_depth(&1, fragments))
      |> Enum.max(fn -> 0 end)

    if max > @max_depth do
      error = %Absinthe.Phase.Error{
        phase: __MODULE__,
        message: "Query exceeds maximum nesting depth of #{@max_depth}"
      }

      {:ok, Absinthe.Phase.put_error(bp_root, error)}
    else
      {:ok, bp_root}
    end
  end

  defp operation_depth(%{selections: selections}, fragments) do
    {depth, _memo} = selections_depth(selections, fragments, %{}, MapSet.new())

    1 + depth
  end

  defp operation_depth(_, _), do: 0

  # The depth is how many levels the selections add below the place they are at. It is
  # the same wherever a fragment is spread, so it is computed once per fragment and kept
  # in `memo`. Without it fragments that spread each other many times make the walker do
  # exponential work.
  defp selections_depth(selections, fragments, memo, in_progress) do
    Enum.reduce(selections, {0, memo}, fn node, {max_depth, memo} ->
      {depth, memo} = node_depth(node, fragments, memo, in_progress)

      {max(max_depth, depth), memo}
    end)
  end

  # Named fragment spreads carry no inline selections, so they resolve against
  # bp_root.fragments. The fragments being walked are tracked in `in_progress` so a
  # cyclic fragment graph cannot loop the walker. Such a document is rejected by the
  # validation of the fragment cycles, so its depth does not have to be exact. Without
  # resolving the spreads a query chains them to arbitrary depth while this phase
  # reports 0.
  defp node_depth(
         %Absinthe.Blueprint.Document.Fragment.Spread{name: name},
         fragments,
         memo,
         in_progress
       ) do
    cond do
      is_map_key(memo, name) ->
        {Map.fetch!(memo, name), memo}

      MapSet.member?(in_progress, name) ->
        {0, memo}

      fragment = Map.get(fragments, name) ->
        {depth, memo} =
          selections_depth(fragment.selections, fragments, memo, MapSet.put(in_progress, name))

        {depth, Map.put(memo, name, depth)}

      true ->
        {0, memo}
    end
  end

  defp node_depth(%{selections: inner}, fragments, memo, in_progress)
       when is_list(inner) and inner != [] do
    {depth, memo} = selections_depth(inner, fragments, memo, in_progress)

    {depth + 1, memo}
  end

  defp node_depth(_, _fragments, memo, _in_progress), do: {0, memo}
end

defmodule SanbaseWeb.Graphql.Phase.Document.Complexity.Preprocess do
  use Absinthe.Phase

  alias SanbaseWeb.Graphql.DocumentProvider.Utils

  @metric_complexity_fields [
    "timeseries_data",
    "timeseries_data_json",
    "timeseries_data_per_slug",
    "timeseries_data_per_slug_json",
    "aggregated_timeseries_data"
  ]

  @spec run(Absinthe.Blueprint.t(), Keyword.t()) :: Absinthe.Phase.result_t()
  def run(bp_root, _) do
    fragments_map = Map.new(bp_root.fragments || [], &{&1.name, &1})

    # Absinthe's complexity analysis evaluates every field in the current operation
    # (including skipped ones), and walks fragments before the operation. Map each
    # metric subfield by its `source_location` so complexity lookup is order-independent
    # and never leaks into unrelated queries (like `historyPrice`) or other operations.
    # Non-skipped occurrences take precedence when a fragment is shared across `getMetric`
    # fields, while unshared skipped `getMetric` fields still keep their metric weight.
    non_skipped = metric_fields_by_location(bp_root, fragments_map, skip_excluded?: true)
    all = metric_fields_by_location(bp_root, fragments_map, skip_excluded?: false)
    metrics_by_location = Map.merge(all, non_skipped)

    if map_size(metrics_by_location) > 0 do
      Process.put(:__metric_name_from_get_metric_api__, metrics_by_location)
    else
      Process.delete(:__metric_name_from_get_metric_api__)
    end

    {:ok, bp_root}
  end

  defp metric_fields_by_location(bp_root, fragments_map, opts) do
    bp_root
    |> Utils.root_fields(opts)
    |> Enum.filter(&get_metric_field?/1)
    |> Enum.group_by(fn %{name: name, alias: alias} -> alias || name end)
    |> Enum.reduce(%{}, fn {_response_key, fields}, acc ->
      # Absinthe merges sibling fields with the same response key into the last one
      # (keeping its arguments while flattening every sibling's selections into it).
      # Attribute every metric subfield in the group to all metrics in the group so
      # complexity analysis uses the highest weight among them.
      metrics = Enum.map(fields, & &1.argument_data.metric) |> Enum.uniq()

      Enum.reduce(fields, acc, fn %{selections: selections}, acc ->
        put_metric_subfields(acc, selections, fragments_map, metrics, opts)
      end)
    end)
  end

  defp get_metric_field?(%{name: name, argument_data: %{metric: _}, selections: selections})
       when is_list(selections) do
    Sanbase.Utils.Inflect.underscore(name) == "get_metric"
  end

  defp get_metric_field?(_), do: false

  defp put_metric_subfields(acc, selections, fragments_map, metrics, opts) do
    selections
    |> Utils.expand_selections(fragments_map, opts)
    |> Enum.reduce(acc, fn
      %{name: name, source_location: source_location}, acc when not is_nil(source_location) ->
        if Sanbase.Utils.Inflect.underscore(name) in @metric_complexity_fields do
          Map.update(acc, source_location, metrics, fn existing ->
            Enum.uniq(metrics ++ existing)
          end)
        else
          acc
        end

      _, acc ->
        acc
    end)
  end
end

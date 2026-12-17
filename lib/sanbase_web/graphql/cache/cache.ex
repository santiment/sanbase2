defmodule SanbaseWeb.Graphql.Cache do
  @moduledoc ~s"""
  Provides the macro `cache_resolve` that replaces the Absinthe's `resolve` and
  caches the result of the resolver for a some time instead of precalculating itt
  each time.
  """

  alias __MODULE__, as: CacheMod
  alias SanbaseWeb.Graphql.CachexProvider, as: CacheProvider
  alias Sanbase.Billing.Subscription
  alias Sanbase.Billing.Subscription.Grant
  alias Sanbase.Billing.Plan.Bundle.Entitlement
  alias Sanbase.Accounts.User

  @ttl 300
  @max_ttl_offset 120
  # Upper bound of an entry's TTL (base + offset), in seconds
  @max_total_ttl 3600
  @cache_name :graphql_cache

  @compile {:inline,
            wrap: 2,
            wrap: 3,
            from: 2,
            resolver: 3,
            store: 2,
            store: 3,
            get_or_store: 2,
            get_or_store: 3,
            cache_modify_middleware: 3,
            cache_key: 2,
            convert_values: 2}

  def child_spec(opts) do
    CacheProvider.child_spec(opts)
  end

  @doc ~s"""
  Macro that's used instead of Absinthe's `resolve`. This resolver can perform
  the following operations:
  1. Get the value from a cache if it is persisted. The resolver function is not
  evaluated at all in this case
  2. Evaluate the resolver function and store the value in the cache if it is
  not present there
  3. Handle the `Absinthe.Middlewar.Async` and `Absinthe.Middleware.Dataloader`
  middlewares. In order to handle them, the functions that executes the actual
  evaluation is wrapped in a function that handles the cache interactions

  There are 2 options for the passed function:
  1. It can be a captured named function because its name is extracted
  and used in the cache key.
  2. If the function is anonymous or a different name should be used, a second
  parameter with that name must be passed.

  Just like `resolve` coming from Absinthe, `cache_resolve` supports the `{:ok, value}`
  and `{:error, reason}` result tuples. The `:ok` tuples are cached while the `:error`
  tuples are not.

  But `cache_resolve` knows how to handle a third type of response format. When
  `{:nocache, {:ok, value}}` is returned as the result the cache does **not** cache
  the value and just returns `{:ok, value}`. This is particularly useful when
  the result can't be constructed but returning an error will crash the whole query.
  In such cases a default/filling value can be passed (0, nil, "No data", etc.)
  and the next query will try to resolve it again

  ## What the resolver sees

  An entry is shared by every caller with the same key, so the resolver is called with
  only what the key covers. By default that is an anonymous caller: no current user, the
  FREE plan, no moderator flag. Each option puts something in the key and gives it to
  the resolver:

  - `include_plan_in_key: true` - the plan name
  - `include_subscription_in_key: true` - the plan and the subscription
  - `include_user_details_in_key: true` - the user's metric access level and lookback
    days, on a user without an id
  - `include_user_id_in_key: true` - the whole context, for results that belong to the
    current user

  A private watchlist in the arguments also puts the user id in the key, so then the
  resolver gets the whole context as well. The field, its parent type and the parent
  (a struct by its type and id, any other map in full) are always in the key.

  A parent that is a plain map is in the key in full, as nothing says which of its fields
  the resolver reads. For a field on the rows of a long list that is one entry per row
  even when the rows share what the resolver reads - the `project` of 5,000 signals over
  20 slugs. `parent_key: [:slug]` names the fields of the parent the resolver reads, so
  only they are in the key. It has no effect on a struct parent.
  """

  defmacro cache_resolve(captured_mfa_ast, opts \\ []) do
    quote do
      middleware(
        Absinthe.Resolution,
        CacheMod.from(unquote(captured_mfa_ast), unquote(opts))
      )
    end
  end

  @doc ~s"""
  Exposed as sometimes it can be useful to use it outside the macros.

  Gets a function, name and arguments and returns a new function that:
  1. On execution checks if the value is present in the cache and returns it
  2. If it's not in the cache it gets executed and the value is stored in the cache.

  NOTE: `cached_func` is a function with arity 0. That means if you want to use it
  in your code and you want some arguments you should use it like this:
    > Cache.wrap(
    >   fn ->
    >     fetch_last_price_record(pair)
    >   end,
    >   :fetch_price_last_record, %{pair: pair}
    > ).()
  """
  def wrap(cached_func, name, args \\ %{}, opts \\ []) do
    fn ->
      CacheProvider.get_or_store(
        @cache_name,
        cache_key(name, args, opts),
        cached_func,
        &cache_modify_middleware/3
      )
    end
  end

  @doc "Clears the whole cache. Slow."
  def clear_all(), do: CacheProvider.clear_all(@cache_name)

  @doc " The size of the cache in megabytes"
  def size(), do: CacheProvider.size(@cache_name)

  @doc """
  The true byte size of all compressed values in the cache.

  O(n) table walk (~40ms per 200k entries) — meant to be called on demand,
  never from hot paths or tight polling loops. See `CachexProvider.payload_bytes/1`
  for why this cannot be a maintained counter.
  """
  def payload_bytes(), do: CacheProvider.payload_bytes(@cache_name)

  @doc "The number of entries in the cache"
  def count(), do: CacheProvider.count(@cache_name)

  @doc "The the value for a given key form the cache"
  def get(key), do: CacheProvider.get(@cache_name, key)

  @doc false
  def from(captured_mfa, opts) when is_function(captured_mfa) do
    # Public so it can be used by the resolve macros. You should not use it.
    case Keyword.pop(opts, :fun_name) do
      {nil, opts} ->
        info = :erlang.fun_info(captured_mfa)
        resolver(captured_mfa, {info[:module], info[:name]}, opts)

      {fun_name, opts} ->
        resolver(captured_mfa, fun_name, opts)
    end
  end

  # Context keys a cached resolver gets as they are. None of them change the returned
  # data per caller (`:request_context` carries `user_id`/`remote_ip` only for ClickHouse
  # `activity_traces_hidden` privacy masking and is stripped from cache keys by
  # `Sanbase.Cache.RequestContextStripper` - resolvers must not read caller identity from
  # it). Anything else in the context, now or added later, is left out unless the cache
  # key covers it - see `resolver_context/4`.
  @shared_context_keys [
    :loader,
    :query_cache_key,
    :request_context,
    :origin_url,
    :origin_host,
    :origin_host_parts,
    :rate_limiting_enabled
  ]

  # The product the request is for and the product of the subscription. The access
  # restrictions differ per product, and only `include_subscription_in_key: true` puts
  # the product ids in the key (see `generate_subscription_args/2`; the codes are derived
  # from the ids), so only then does the resolver get them.
  @product_context_keys [
    :product_id,
    :product_code,
    :requested_product_id,
    :requested_product,
    :subscription_product_id,
    :subscription_product
  ]

  @doc false
  # Public for testing. The context a cached resolver is called with: only what the
  # cache key covers. Without any `include_*_in_key` option the resolver sees an
  # anonymous caller, so a forgotten option gives everyone the anonymous result instead
  # of serving one user's result to another. Only when the key identifies the user is
  # the whole context passed.
  def resolver_context(context, opts, user_details_args, user_scoped?)

  def resolver_context(context, _opts, _user_details_args, true), do: context

  def resolver_context(context, opts, user_details_args, false) do
    auth = Map.get(context, :auth) || %{}
    subscription? = Keyword.get(opts, :include_subscription_in_key, false)
    plan? = subscription? or Keyword.get(opts, :include_plan_in_key, false)

    shared_auth =
      %{auth_method: :none, subscription: nil, plan: "FREE"}
      |> merge_if(plan?, %{plan: auth[:plan]})
      |> merge_if(subscription?, %{
        subscription: shared_subscription(auth[:subscription]),
        auth_method: auth[:auth_method]
      })
      |> put_user_details(user_details_args)

    context
    |> Map.filter(fn {key, _} -> key in @shared_context_keys or internal_key?(key) end)
    |> Map.merge(%{
      auth: shared_auth,
      permissions: User.Permissions.no_permissions(),
      is_moderator: false
    })
    |> merge_if(subscription?, Map.take(context, @product_context_keys))
  end

  defp merge_if(map, true, other), do: Map.merge(map, other)
  defp merge_if(map, false, _other), do: map

  # A subscription with only the fields the key holds (see `generate_subscription_args/2`).
  # No id, user, Stripe data or sales note, so it identifies no one. A resolver that
  # needs another field must add it to the key as well.
  defp shared_subscription(nil), do: nil

  defp shared_subscription(%Subscription{} = subscription) do
    %Subscription{
      bundle_entitlement: Entitlement.shared(subscription.bundle_entitlement),
      grant: Grant.shared(subscription.grant)
    }
  end

  # A user with only the fields the key holds. No id, so it identifies no one.
  defp put_user_details(auth, []), do: auth

  defp put_user_details(auth, user_details_args) do
    user = %User{
      metric_access_level: Keyword.fetch!(user_details_args, :metric_access_level),
      available_metrics_lookback_days:
        Keyword.fetch!(user_details_args, :available_metrics_lookback_days)
    }

    Map.put(auth, :current_user, user)
  end

  # Absinthe's and the middlewares' own keys, such as `:__query_argument_atom_name__`
  defp internal_key?(key) when is_atom(key), do: String.starts_with?(Atom.to_string(key), "__")
  defp internal_key?(_key), do: false

  # Private functions

  defp resolver(resolver_fn, name, opts) do
    fn
      %{} = root, args, resolution ->
        context = resolution.context

        user_details_args = generate_user_details_args(context, opts)

        # Both identify the user: the user id itself, or a private watchlist in the
        # selector, which is resolved only for its owner.
        user_scoped_args =
          generate_user_id_args(context, opts) ++
            generate_watchlist_selector_args(context, args)

        user_scoped? =
          Keyword.has_key?(user_scoped_args, :user_id) or
            Keyword.get(user_scoped_args, :watchlist_access, "shared") != "shared"

        cache_key =
          cache_key(
            {name, field_key(resolution), root_key(root, Keyword.get(opts, :parent_key)),
             generate_subscription_args(context, opts), user_details_args ++ user_scoped_args},
            args,
            opts
          )

        resolution = %{
          resolution
          | context: resolver_context(context, opts, user_details_args, user_scoped?)
        }

        fun = fn -> resolver_fn.(root, args, resolution) end

        # Caching is disabled per query: all_projects_by_function sets the
        # do_not_cache_query: true process key when base_projects depends on a watchlist.
        # Only resolvers passing `honor_do_no_cache_flag: true` react to it, so it disables
        # the caching that matters rather than all of it.
        skip_cache? =
          Keyword.get(opts, :honor_do_not_cache_flag, false) and
            Process.get(:do_not_cache_query) == true

        case skip_cache? do
          true -> fun.()
          false -> get_or_store(cache_key, fun)
        end
    end
  end

  # The field being resolved, so the same resolver used for two fields or two types
  # never shares an entry.
  defp field_key(%{parent_type: parent_type, definition: definition}) do
    {identifier(parent_type), identifier(Map.get(definition || %{}, :schema_node))}
  end

  defp field_key(_resolution), do: nil

  defp identifier(%{identifier: identifier}), do: identifier
  defp identifier(_), do: nil

  # The parent the field is resolved on. A stored struct is identified by its type and
  # non-nil id/slug/word; an unsaved struct with none of those set (such as a built-only
  # `%BlockchainAddress{id: nil, address: ..., infrastructure_id: ...}`) is kept in full
  # so distinct unsaved entities do not collide. Any other map is built by the parent
  # resolver and can carry data of its own, like the labels of a watchlist's address, so
  # all of it is in the key - unless `parent_key: fields` names the fields the resolver
  # reads, and then only they are.
  defp root_key(%module{} = struct, _parent_key) do
    ids =
      struct
      |> Map.take([:id, :slug, :word])
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    if map_size(ids) == 0, do: struct, else: {module, ids}
  end

  defp root_key(%{} = map, nil), do: map
  defp root_key(%{} = map, fields) when is_list(fields), do: Map.take(map, fields)

  defp generate_user_details_args(%{auth: %{current_user: %{} = user}}, opts) do
    case Keyword.get(opts, :include_user_details_in_key, false) do
      false ->
        []

      true ->
        case {user.metric_access_level, user.available_metrics_lookback_days} do
          {level, lookback_days} when level in ["alpha", "beta"] or not is_nil(lookback_days) ->
            [metric_access_level: level, available_metrics_lookback_days: lookback_days]

          # Everyone else gets the same result as an anonymous user
          _ ->
            []
        end
    end
  end

  defp generate_user_details_args(_context, _opts), do: []

  # `include_user_id_in_key: true` is for results that belong to the current user.
  defp generate_user_id_args(context, opts) do
    with true <- Keyword.get(opts, :include_user_id_in_key, false),
         user_id when not is_nil(user_id) <-
           get_in(context, [:auth, :current_user, Access.key(:id)]) do
      [user_id: user_id]
    else
      _ -> []
    end
  end

  defp generate_watchlist_selector_args(context, args) do
    references =
      Sanbase.Project.Selector.watchlist_references(args) ++
        Sanbase.Project.ListSelector.watchlist_base_projects(args) ++
        Sanbase.WatchlistFunction.watchlist_references(Map.get(args, :function))

    case references do
      [] -> []
      _ -> [watchlist_access: watchlist_access_key(references, context)]
    end
  end

  defp watchlist_access_key(references, context) do
    if Sanbase.UserList.all_public?(references),
      do: "shared",
      else: "user_id:#{get_in(context, [:auth, :current_user, Access.key(:id)])}"
  end

  defp generate_subscription_args(context, opts) do
    case Keyword.get(opts, :include_subscription_in_key, false) do
      false ->
        generate_plan_args(context, opts)

      true ->
        subscription = get_in(context, [:auth, :subscription])

        # Everything the access restrictions are computed from
        [
          plan: get_in(context, [:auth, :plan]),
          auth_method: get_in(context, [:auth, :auth_method]),
          requested_product_id: context[:requested_product_id],
          subscription_product_id: context[:subscription_product_id],
          bundle_entitlement:
            Subscription.bundle_entitlement(subscription) |> Entitlement.cache_key(),
          grant: Subscription.grant(subscription) |> Grant.cache_key()
        ]
    end
  end

  # Only for results that depend on nothing but the plan name. Anything using the
  # access restrictions must use `include_subscription_in_key: true` instead.
  defp generate_plan_args(context, opts) do
    case Keyword.get(opts, :include_plan_in_key, false) do
      false -> []
      true -> [plan: get_in(context, [:auth, :plan])]
    end
  end

  def store(cache_name \\ @cache_name, cache_key, value) do
    CacheProvider.store(cache_name, cache_key, value)
  end

  def get_or_store(cache_name \\ @cache_name, cache_key, resolver_fn) do
    CacheProvider.get_or_store(
      cache_name,
      cache_key,
      resolver_fn,
      &cache_modify_middleware/3
    )
  end

  # `cache_modify_middleware` runs only inside `get_or_store`, which serializes concurrent
  # access, so calling `store` explicitly is race-free.
  defp cache_modify_middleware(cache_name, cache_key, {:ok, value} = result) do
    CacheProvider.store(cache_name, cache_key, result)

    {:ok, value}
  end

  defp cache_modify_middleware(
         cache_name,
         cache_key,
         {:middleware, Absinthe.Middleware.Async = midl, {fun, opts}}
       ) do
    caching_fun = fn ->
      CacheProvider.get_or_store(cache_name, cache_key, fun, &cache_modify_middleware/3)
    end

    {:middleware, midl, {caching_fun, opts}}
  end

  defp cache_modify_middleware(
         cache_name,
         cache_key,
         {:middleware, Absinthe.Middleware.Dataloader = midl, {loader, callback}}
       ) do
    caching_callback = fn loader_arg ->
      CacheProvider.get_or_store(
        cache_name,
        cache_key,
        fn -> callback.(loader_arg) end,
        &cache_modify_middleware/3
      )
    end

    {:middleware, midl, {loader, caching_callback}}
  end

  # Helper functions

  def cache_key(name, args, opts \\ []) do
    base_ttl = args[:caching_params][:base_ttl] || Keyword.get(opts, :ttl, @ttl)

    max_ttl_offset =
      args[:caching_params][:max_ttl_offset] ||
        Keyword.get(opts, :max_ttl_offset, @max_ttl_offset)

    # `caching_params` come from the client, so the TTL is bounded on both
    # sides: base_ttl + offset is never above @max_total_ttl.
    base_ttl = base_ttl |> max(1) |> min(@max_total_ttl)
    max_ttl_offset = max_ttl_offset |> min(@max_total_ttl - base_ttl) |> max(1)

    # Used to randomize the TTL for lists of objects like list of projects
    additional_args = Map.take(args, [:slug, :id, :word])

    # Using phash2 as a random number between 0 and max_ttl_offset is needed.
    # collisions are allowed and do not lead to errors
    ttl = base_ttl + ({name, additional_args} |> :erlang.phash2(max_ttl_offset))

    if args[:caching_params] do
      # This is used in the Absinthe's before_send function
      Process.put(:__change_absinthe_before_send_caching_ttl__, ttl)
    end

    args = args |> convert_values(ttl)

    # The key does not depend on the wall clock: an entry is reachable for its
    # whole TTL. (It used to contain a time bucket, so a leaked lock could not
    # pin a key forever. The lock's release guard and the unlocked fallback of
    # the provider cover that now, and the bucket made still-valid entries
    # unreachable every time it rolled over.)
    cache_key =
      {__MODULE__, :__internal_graphql_api_caching__, name, args}
      |> Sanbase.Cache.hash()

    {cache_key, ttl}
  end

  # Values as used in the cache. `%DateTime{}` is special-cased so all datetimes in a
  # @ttl sized window are treated the same.
  defp convert_values(%DateTime{} = v, ttl), do: div(DateTime.to_unix(v, :second), ttl)
  defp convert_values(%_{} = v, _), do: Map.from_struct(v)

  defp convert_values(args, ttl) when is_list(args) or is_map(args) do
    args
    |> Enum.map(fn
      {k, v} ->
        [k, convert_values(v, ttl)]

      data ->
        convert_values(data, ttl)
    end)
  end

  defp convert_values(v, _), do: v
end

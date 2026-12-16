defmodule SanbaseWeb.Graphql.CacheKeyTest do
  @moduledoc ~s"""
  Each resolver call returns a unique value, so a call served from the cache returns
  the value of an earlier one.
  """
  use SanbaseWeb.ConnCase, async: false

  import Sanbase.Factory

  alias SanbaseWeb.Graphql.Cache
  alias Sanbase.Accounts.User
  alias Sanbase.Billing.Subscription
  alias Sanbase.Billing.Subscription.Grant
  alias Sanbase.Billing.Plan.Bundle.Entitlement

  defp resolver(opts) do
    fun = fn _root, _args, _resolution -> {:ok, System.unique_integer()} end
    # The cache is cleared before each test, so one name for all resolvers is enough
    Cache.from(fun, Keyword.put(opts, :fun_name, :cache_key_test_resolver))
  end

  defp resolve(resolver, context), do: resolver.(%{}, %{}, %{source: %{}, context: context})

  defp subscription_context(overrides \\ []) do
    %{
      auth: %{plan: Keyword.get(overrides, :plan, "PRO"), subscription: overrides[:subscription]},
      requested_product_id: Keyword.get(overrides, :requested_product_id, 1),
      subscription_product_id: Keyword.get(overrides, :subscription_product_id, 1)
    }
  end

  describe "include_subscription_in_key: true" do
    test "the same subscription context is served from the cache" do
      resolver = resolver(include_subscription_in_key: true)

      assert resolve(resolver, subscription_context()) ==
               resolve(resolver, subscription_context())
    end

    test "differs per plan, requested product and subscription product" do
      for overrides <- [
            [plan: "FREE"],
            [requested_product_id: 2],
            [subscription_product_id: 2]
          ] do
        resolver = resolver(include_subscription_in_key: true)
        cached = resolve(resolver, subscription_context())

        refute resolve(resolver, subscription_context(overrides)) == cached,
               "#{inspect(overrides)} must be part of the cache key"
      end
    end

    test "differs per bundle entitlement" do
      resolver = resolver(include_subscription_in_key: true)

      bundle = fn packages ->
        %Subscription{
          bundle_entitlement: %Entitlement{packages: packages, package_snapshot_version: 1}
        }
      end

      social =
        resolve(resolver, subscription_context(plan: "BUNDLE", subscription: bundle.(["social"])))

      market =
        resolve(resolver, subscription_context(plan: "BUNDLE", subscription: bundle.(["market"])))

      refute social == market
    end

    test "differs per grant" do
      resolver = resolver(include_subscription_in_key: true)

      granted = %Subscription{
        grant: %Grant{
          full_history_packages: ["market"],
          full_history_metrics: ["price_usd"],
          package_snapshot_version: 1
        }
      }

      without_grant = resolve(resolver, subscription_context(subscription: %Subscription{}))
      with_grant = resolve(resolver, subscription_context(subscription: granted))

      refute without_grant == with_grant
    end
  end

  describe "include_plan_in_key: true" do
    test "differs per plan only" do
      resolver = resolver(include_plan_in_key: true)
      cached = resolve(resolver, subscription_context())

      refute resolve(resolver, subscription_context(plan: "FREE")) == cached

      # Nothing else of the subscription is part of the key
      for overrides <- [
            [requested_product_id: 2],
            [subscription_product_id: 2],
            [subscription: %Subscription{grant: %Grant{full_history_packages: ["market"]}}]
          ] do
        assert resolve(resolver, subscription_context(overrides)) == cached
      end
    end

    test "without any option the plan is not part of the key" do
      resolver = resolver([])

      assert resolve(resolver, subscription_context()) ==
               resolve(resolver, subscription_context(plan: "FREE"))
    end
  end

  defp user_context(user), do: %{auth: %{current_user: user}}

  describe "include_user_details_in_key: true" do
    test "differs per metric access level and lookback days" do
      resolver = resolver(include_user_details_in_key: true)

      released = resolve(resolver, user_context(%User{metric_access_level: "released"}))
      alpha = resolve(resolver, user_context(%User{metric_access_level: "alpha"}))

      lookback =
        resolve(
          resolver,
          user_context(%User{metric_access_level: "released", available_metrics_lookback_days: 7})
        )

      assert Enum.uniq([released, alpha, lookback]) == [released, alpha, lookback]
      assert resolve(resolver, user_context(%User{metric_access_level: "alpha"})) == alpha
    end

    test "released users without a lookback override share the anonymous entry" do
      resolver = resolver(include_user_details_in_key: true)

      anonymous = resolve(resolver, %{auth: %{}})

      assert resolve(resolver, user_context(%User{metric_access_level: "released"})) == anonymous
      # An unknown level is treated as released by the resolvers
      assert resolve(resolver, user_context(%User{metric_access_level: "unknown"})) == anonymous

      for user <- [
            %User{metric_access_level: "alpha"},
            %User{metric_access_level: "beta"},
            %User{metric_access_level: "released", available_metrics_lookback_days: 7}
          ] do
        refute resolve(resolver, user_context(user)) == anonymous
      end
    end

    test "a nil current user is treated as anonymous instead of raising" do
      resolver = resolver(include_user_details_in_key: true)

      assert resolve(resolver, %{auth: %{current_user: nil}}) == resolve(resolver, %{})
    end
  end

  defp resolve_field(resolver, root, {parent_type, field}) do
    resolution = %{
      source: root,
      context: %{},
      parent_type: %{identifier: parent_type},
      definition: %{schema_node: %{identifier: field}}
    }

    resolver.(root, %{}, resolution)
  end

  describe "the key namespace" do
    test "the same resolver on two fields or types does not share an entry" do
      resolver = resolver([])

      user_balance = resolve_field(resolver, %{}, {:user, :san_balance})
      eth_account_balance = resolve_field(resolver, %{}, {:eth_account, :san_balance})
      other_field = resolve_field(resolver, %{}, {:user, :other_field})

      assert Enum.uniq([user_balance, eth_account_balance, other_field]) ==
               [user_balance, eth_account_balance, other_field]

      assert resolve_field(resolver, %{}, {:user, :san_balance}) == user_balance
    end

    test "two resolver functions with the same name do not share an entry" do
      fun = fn _root, _args, _resolution -> {:ok, System.unique_integer()} end
      first = Cache.from(fun, fun_name: {ModuleA, :san_balance})
      second = Cache.from(fun, fun_name: {ModuleB, :san_balance})

      refute resolve(first, %{}) == resolve(second, %{})
    end

    test "structs of different types with the same id do not share an entry" do
      resolver = resolver([])

      user = resolve_field(resolver, %User{id: 42}, {:any, :san_balance})

      eth_account =
        resolve_field(resolver, %Sanbase.Accounts.EthAccount{id: 42}, {:any, :san_balance})

      refute user == eth_account
      assert resolve_field(resolver, %User{id: 42, email: "other"}, {:any, :san_balance}) == user
    end

    test "unsaved structs with nil id do not collide" do
      resolver = resolver([])
      field = {:blockchain_address_db_stored, :labels}

      first =
        resolve_field(
          resolver,
          %Sanbase.BlockchainAddress{id: nil, address: "0x1", infrastructure_id: 1},
          field
        )

      second =
        resolve_field(
          resolver,
          %Sanbase.BlockchainAddress{id: nil, address: "0x2", infrastructure_id: 1},
          field
        )

      refute first == second

      assert resolve_field(
               resolver,
               %Sanbase.BlockchainAddress{id: nil, address: "0x1", infrastructure_id: 1},
               field
             ) == first
    end

    test "a map root is part of the key in full" do
      resolver = resolver([])
      field = {:blockchain_address_ephemeral, :labels}

      owner_labels = resolve_field(resolver, %{id: 1, labels: [%{name: "secret"}]}, field)
      no_labels = resolve_field(resolver, %{id: 1, labels: []}, field)

      refute owner_labels == no_labels
    end

    test "parent_key: fields keys a map root by those fields only" do
      resolver = resolver(parent_key: [:slug])
      field = {:raw_signal, :project}

      first = resolve_field(resolver, %{slug: "bitcoin", datetime: 1, value: 10}, field)

      assert resolve_field(resolver, %{slug: "bitcoin", datetime: 2, value: 20}, field) == first
      refute resolve_field(resolver, %{slug: "ethereum", datetime: 1, value: 10}, field) == first
    end

    test "parent_key: fields does not change how a struct root is keyed" do
      resolver = resolver(parent_key: [:email])
      field = {:any, :san_balance}

      first = resolve_field(resolver, %User{id: 1, email: "same"}, field)

      refute resolve_field(resolver, %User{id: 2, email: "same"}, field) == first
    end
  end

  describe "the context a cached resolver sees" do
    defp seen_context(opts, context) do
      fun = fn _root, _args, resolution ->
        {:ok, {System.unique_integer(), resolution.context}}
      end

      resolver = Cache.from(fun, Keyword.put(opts, :fun_name, :seen_context_test_resolver))
      {:ok, {_, seen}} = resolver.(%{}, %{}, %{source: %{}, context: context})
      seen
    end

    defp full_context() do
      user = %User{id: 7, email: "user@example.com", metric_access_level: "alpha"}

      %{
        auth: %{
          auth_method: :user_token,
          current_user: user,
          plan: "PRO",
          subscription: %Subscription{
            id: 1,
            user_id: 7,
            stripe_id: "sub_secret",
            status: :trialing,
            bundle_entitlement: %Entitlement{
              packages: ["market"],
              metric_access: %{"accessible" => ["price_usd"]},
              api_call_limits: %{"month" => 1_000_000},
              package_snapshot_version: 3
            },
            grant: %Grant{
              full_history_packages: ["market"],
              full_history_metrics: ["price_usd"],
              package_snapshot_version: 3,
              extra_api_calls_per_month: 50_000,
              note: "INV-1 for Acme Corp",
              granted_by_id: 42,
              granted_at: ~U[2026-12-01 10:00:00Z]
            }
          }
        },
        permissions: %{sanbase: true},
        is_moderator: true,
        resolved_shared_access_token: %{metrics: []},
        remote_ip: {127, 0, 0, 1},
        jwt_tokens: %{access_token: "secret"},
        device_data: %{},
        some_future_key: :private,
        loader: :the_loader,
        requested_product_id: 1,
        subscription_product_id: 2,
        __query_argument_atom_name__: {:metric, "price_usd"}
      }
    end

    test "without options the caller is anonymous" do
      seen = seen_context([], full_context())

      assert seen.auth == %{auth_method: :none, subscription: nil, plan: "FREE"}
      assert seen.is_moderator == false
      assert seen.permissions == User.Permissions.no_permissions()

      for key <- [
            :resolved_shared_access_token,
            :remote_ip,
            :jwt_tokens,
            :device_data,
            :some_future_key,
            :subscription_product_id
          ] do
        refute Map.has_key?(seen, key), "#{key} must not reach a shared cached resolver"
      end

      # The product is in the key only with `include_subscription_in_key: true`
      for key <- [:product_id, :product_code, :requested_product_id, :requested_product] do
        refute Map.has_key?(seen, key), "#{key} must not reach a resolver keyed without it"
      end

      # What does not identify the caller is kept
      assert seen.loader == :the_loader
      assert seen.__query_argument_atom_name__ == {:metric, "price_usd"}
    end

    test "include_plan_in_key: true adds the plan only" do
      seen = seen_context([include_plan_in_key: true], full_context())

      assert seen.auth == %{auth_method: :none, subscription: nil, plan: "PRO"}
    end

    test "include_subscription_in_key: true adds the subscription but no user" do
      seen = seen_context([include_subscription_in_key: true], full_context())

      assert %{plan: "PRO", auth_method: :user_token, subscription: subscription} = seen.auth

      # Only the fields the key holds, nothing that identifies the customer
      assert subscription == %Subscription{
               bundle_entitlement: %Entitlement{
                 packages: ["market"],
                 metric_access: %{"accessible" => ["price_usd"]},
                 api_call_limits: nil,
                 package_snapshot_version: 3
               },
               grant: %Grant{
                 full_history_packages: ["market"],
                 full_history_metrics: ["price_usd"],
                 package_snapshot_version: 3,
                 extra_api_calls_per_month: 0
               }
             }

      refute Map.has_key?(seen.auth, :current_user)
      assert seen.subscription_product_id == 2
      assert seen.requested_product_id == 1
    end

    test "include_user_details_in_key: true adds only the access level and lookback" do
      seen = seen_context([include_user_details_in_key: true], full_context())

      assert %User{id: nil, email: nil, metric_access_level: "alpha"} = seen.auth.current_user
    end

    test "include_user_id_in_key: true passes the whole context" do
      assert seen_context([include_user_id_in_key: true], full_context()) == full_context()
    end

    test "a private watchlist in the selector passes the whole context" do
      owner = insert(:user)
      watchlist = insert(:watchlist, is_public: false, user: owner)

      fun = fn _root, _args, resolution ->
        {:ok, {System.unique_integer(), resolution.context}}
      end

      resolver = Cache.from(fun, fun_name: :watchlist_context_test_resolver)
      context = %{auth: %{current_user: owner}}

      args = %{selector: %{watchlist_id: watchlist.id}}
      {:ok, {_, seen}} = resolver.(%{}, args, %{source: %{}, context: context})

      assert seen == context
    end
  end
end

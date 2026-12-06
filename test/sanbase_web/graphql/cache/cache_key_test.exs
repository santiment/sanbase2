defmodule SanbaseWeb.Graphql.CacheKeyTest do
  @moduledoc ~s"""
  The cache key of `cache_resolve` must contain everything the cached result depends
  on, or one user's result is served to another. Each resolver call here returns a
  unique value, so a call served from the cache returns the value of an earlier one.
  """
  use SanbaseWeb.ConnCase, async: false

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
end

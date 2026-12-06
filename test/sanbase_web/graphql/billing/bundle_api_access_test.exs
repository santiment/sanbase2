defmodule Sanbase.Billing.BundleApiAccessTest do
  @moduledoc ~s"""
  Bundle access over a **real GraphQL request**, authenticated with a real API
  key, through the whole plug pipeline.

  ## Why this exists separately from the unit tests

  The unit tests hand an entitlement directly to the access checker, so they prove
  the decision logic. They cannot prove the step before it: that a live request
  digs the entitlement out of its context and passes it along. If that plumbing
  broke, every unit test would still pass while every real request from a paying
  customer failed.

  This test is the one that would catch it. It asserts on refusal *messages* and
  returned data, not on internal calls, so it stays honest about what a customer
  would actually see.

  ## The scenarios are derived from the packages

  `@packaged_metrics` says which metric belongs to which package, and every test
  works out its expectations from the packages the subscription bought. A
  social+development customer must reach the social and development metrics and be
  refused the market and onchain ones - and the test says so by construction
  rather than by a hand-maintained list.
  """

  use SanbaseWeb.ConnCase, async: false

  import Sanbase.Factory
  import SanbaseWeb.Graphql.TestHelpers

  alias Sanbase.Accounts.Apikey
  alias Sanbase.Billing.Plan.Bundle
  alias Sanbase.Billing.Plan.Bundle.PackageSnapshot
  alias Sanbase.Billing.Plan.Bundle.Resolver
  alias Sanbase.Billing.Subscription
  alias Sanbase.Billing.Subscription.Item
  alias Sanbase.Metric.Category.MetricCategory
  alias Sanbase.Metric.Category.MetricCategoryMapping
  alias Sanbase.Repo

  @moduletag capture_log: true

  # One real metric per package. Real, because the resolver refuses metrics that
  # do not exist and this test would then pass for the wrong reason.
  @packaged_metrics %{
    "market" => "price_usd",
    "development" => "dev_activity",
    "social" => "social_volume_total",
    "onchain_core" => "mvrv_usd",
    "onchain_labels" => "nvt"
  }

  setup do
    Sanbase.MimicHelpers.stub_mocks([
      {Sanbase.SocialData.TrendingWords, [:passthrough],
       [get_trending_words: fn _, _, _, _, _, _ -> trending_words_resp() end]}
    ])

    []
  end

  setup context do
    Mimic.stub(Sanbase.Metric, :timeseries_data, fn _, _, _, _, _, _ -> metric_resp() end)

    Repo.query!("ALTER SEQUENCE plans_id_seq RESTART WITH 9001")

    bundle_plan =
      insert(:plan_pro,
        id: 9500,
        name: "BUNDLE",
        product_id: context.product_api.id,
        amount: 0,
        stripe_id: "stripe_plan_" <> Ecto.UUID.generate()
      )

    project = insert(:random_erc20_project)

    publish_snapshot()

    %{bundle_plan: bundle_plan, project: project}
  end

  describe "a bundle subscriber over the API" do
    setup context do
      subscribe(context.bundle_plan, ["social", "development"])
    end

    test "reaches a metric from a package it bought", context do
      %{conn: conn, project: project} = context

      result = get_metric(conn, @packaged_metrics["social"], project.slug)

      assert result["data"]["getMetric"]["timeseriesData"] != nil
      refute Map.has_key?(result, "errors")
    end

    test "reaches every metric from every package it bought", context do
      %{conn: conn, project: project, packages: packages} = context

      for slug <- packages do
        metric = @packaged_metrics[slug]
        result = get_metric(conn, metric, project.slug)

        refute Map.has_key?(result, "errors"),
               "#{metric} (#{slug}) was refused but #{slug} was bought: #{inspect(result["errors"])}"
      end
    end

    test "is refused every metric from every package it did not buy", context do
      %{conn: conn, project: project, packages: packages} = context

      not_bought = Map.keys(@packaged_metrics) -- packages
      assert not_bought != [], "the scenario is pointless if everything was bought"

      for slug <- not_bought do
        metric = @packaged_metrics[slug]
        result = get_metric(conn, metric, project.slug)

        assert Map.has_key?(result, "errors"),
               "#{metric} (#{slug}) was allowed but #{slug} was not bought"
      end
    end

    test "the refusal explains itself rather than surfacing an internal error", context do
      %{conn: conn, project: project} = context

      result = get_metric(conn, @packaged_metrics["market"], project.slug)

      message = result["errors"] |> hd() |> Map.get("message")

      # A MissingEntitlementError or CaseClauseError leaking to the customer would
      # show up here as a generic 500-ish message instead.
      assert message =~ "price_usd"
      refute message =~ "MissingEntitlement"
      refute message =~ "NotImplemented"
    end

    test "queries stay reachable, as they are for everyone today", context do
      %{conn: conn} = context

      result =
        execute(conn, """
        {
          getTrendingWords(size: 1, from: "utc_now-7d", to: "utc_now", interval: "1d") {
            datetime
          }
        }
        """)

      refute Map.has_key?(result, "errors")
    end
  end

  describe "what the refusal message tells a bundle customer to do" do
    setup context do
      subscribe(context.bundle_plan, ["social", "development"])
    end

    test "names the package the metric is sold in, never the plan ladder", context do
      %{conn: conn, project: project} = context

      # The bug this replaces: `min_plan` answered from the ordinal plan ladder,
      # which a bundle is not on, so a customer paying $1050/month was told to
      # "upgrade to SANAPI FREE subscription".
      assert refusal(conn, "price_usd", project.slug) ==
               """
               The metric price_usd is not included in your SANAPI bundle. \
               It is part of the Market Data package - add it with the addBundleItem \
               mutation, or contact Santiment.
               """
    end

    test "never suggests an upgrade or a lower tier", context do
      %{conn: conn, project: project} = context

      message = refusal(conn, "price_usd", project.slug)

      refute message =~ "upgrade"
      refute message =~ "FREE"
      refute message =~ "min_plan"
    end

    test "lists every package when the metric is sold in more than one", context do
      %{conn: conn, project: project} = context

      # Published after the subscription was resolved, so the entitlement still
      # denies price_usd while the message reads the newer snapshot.
      also_categorize("price_usd", "On-chain Labels")
      {:ok, _} = PackageSnapshot.publish(notes: "price_usd in two categories")

      assert refusal(conn, "price_usd", project.slug) ==
               """
               The metric price_usd is not included in your SANAPI bundle. \
               It is part of the Market Data and On-chain Labels packages - add it \
               with the addBundleItem mutation, or contact Santiment.
               """
    end

    test "says so plainly when the metric is in no package at all", context do
      %{conn: conn, project: project} = context

      # Naming a package here would send the customer to buy something that would
      # not give them the metric either.
      assert refusal(conn, "withdrawal_balance", project.slug) ==
               """
               The metric withdrawal_balance is not included in your SANAPI bundle. \
               It is not part of any package that is currently sold - please contact Santiment.
               """
    end

    test "falls back to the same sentence when no snapshot is published", context do
      %{conn: conn, project: project} = context

      Repo.delete_all(PackageSnapshot)

      assert refusal(conn, "price_usd", project.slug) ==
               """
               The metric price_usd is not included in your SANAPI bundle. \
               It is not part of any package that is currently sold - please contact Santiment.
               """
    end

    test "does not raise for a refused query, which has no package", context do
      # Queries are granted to every bundle today, so reaching this needs an
      # entitlement that denies one. It is here because the message builder runs
      # for queries and signals too, and a crash on the error path would replace
      # the refusal with a 500.
      %{conn: conn, subscription: subscription} = context

      deny_queries(subscription)

      assert history_price_refusal(conn) ==
               """
               The query history_price is not included in your SANAPI bundle. \
               It is not part of any package that is currently sold - please contact Santiment.
               """
    end
  end

  describe "the same plan name, two different customers" do
    test "get different answers on a real request", context do
      %{bundle_plan: plan, project: project} = context

      social = subscribe(plan, ["social"])
      market = subscribe(plan, ["market"])

      social_metric = @packaged_metrics["social"]
      market_metric = @packaged_metrics["market"]

      refute Map.has_key?(get_metric(social.conn, social_metric, project.slug), "errors")
      assert Map.has_key?(get_metric(social.conn, market_metric, project.slug), "errors")

      assert Map.has_key?(get_metric(market.conn, social_metric, project.slug), "errors")
      refute Map.has_key?(get_metric(market.conn, market_metric, project.slug), "errors")
    end

    test "do not share a cached metric metadata", context do
      %{bundle_plan: plan} = context

      social = subscribe(plan, ["social"])
      market = subscribe(plan, ["market"])

      social_metric = @packaged_metrics["social"]

      # Both customers have the plan name BUNDLE and the same product. The first answer
      # must not be served from the cache to the second.
      assert metric_is_accessible?(social.conn, social_metric) == true
      assert metric_is_accessible?(market.conn, social_metric) == false
    end
  end

  describe "a bundle subscriber without a Sanbase subscription" do
    setup context do
      subscribe(context.bundle_plan, ["social"])
    end

    test "sees what a free Sanbase user sees, not what a PRO one does", context do
      # The constants are pinned elsewhere; this is the customer-visible half of that
      # decision, written out so changing it is a deliberate act rather than a diff in a
      # module attribute nobody reads.
      %{user: user} = context

      subscription = Subscription.current_subscription(user.id, context.product_api.id)
      assert Sanbase.Billing.Plan.plan_name(subscription.plan) == "BUNDLE"

      checker = Sanbase.Billing.Plan.SanbaseAccessChecker

      assert checker.alerts_limit("BUNDLE") == checker.alerts_limit("FREE")
      refute checker.can_access_paywalled_insights?(subscription)

      # Two years of history and a 30-day realtime lag, where a Sanbase PRO user has no
      # limit and sees live data.
      assert checker.historical_data_in_days("SANBASE", "BUNDLE") ==
               checker.historical_data_in_days("SANBASE", "FREE")

      assert checker.realtime_data_cut_off_in_days("SANBASE", "BUNDLE") ==
               checker.realtime_data_cut_off_in_days("SANBASE", "FREE")
    end

    test "gets FREE on Sanbase and the equivalent standard plan on SanAPI", context do
      # A bundle is a SanAPI product; Sanbase is not part of what was sold, so the
      # Sanbase experience is FREE's. The bundle name must still never reach a Sanbase
      # access check - if it did, the package metric list would decide Sanbase access,
      # and the Sanbase-specific limits have no per-package answer.
      %{user: user} = context

      subscription = Subscription.current_subscription(user.id, context.product_api.id)

      assert Sanbase.Billing.Plan.plan_name(subscription.plan) == "BUNDLE"

      # Before §15 Q5 was answered every one of these raised for a bundle, so a bundle
      # customer opening Sanbase got a 500.
      assert Sanbase.Billing.Plan.SanbaseAccessChecker.alerts_limit("BUNDLE") ==
               Sanbase.Billing.Plan.SanbaseAccessChecker.alerts_limit(
                 Bundle.sanbase_equivalent_plan()
               )

      # The SanAPI side is unchanged and still PRO's - the whole point of keeping the
      # two answers apart.
      equivalent = Bundle.equivalent_standard_plan()

      for product <- ["SANAPI", "SANBASE"] do
        assert Sanbase.Queries.Authorization.credits_limit(product, "BUNDLE") ==
                 Sanbase.Queries.Authorization.credits_limit(product, equivalent)

        assert Sanbase.Queries.Authorization.query_executions_limit(product, "BUNDLE") ==
                 Sanbase.Queries.Authorization.query_executions_limit(product, equivalent)

        assert Sanbase.Queries.Authorization.user_plan_to_dynamic_repo(product, "BUNDLE") ==
                 Sanbase.Queries.Authorization.user_plan_to_dynamic_repo(product, equivalent)
      end
    end
  end

  describe "a bundle subscription whose entitlement was never resolved" do
    test "raises rather than quietly granting free-tier access", context do
      %{bundle_plan: plan, project: project} = context

      user = insert(:user)

      insert(:subscription_pro,
        user_id: user.id,
        plan_id: plan.id,
        status: :active,
        stripe_id: "sub_" <> Ecto.UUID.generate()
      )

      {:ok, apikey} = Apikey.generate_apikey(user)
      conn = setup_apikey_auth(build_conn(), apikey)

      # This is the documented behavior, and the alternative is worse: answering
      # from the standard ladder would give a paying customer roughly free-tier
      # access with no error anywhere (§7.5 B1). The cost is that the customer sees
      # a 500 rather than an explanation - see the note in §5.8 about whether this
      # should become a friendly GraphQL error instead.
      assert_raise Bundle.MissingEntitlementError, fn ->
        get_metric(conn, @packaged_metrics["social"], project.slug)
      end
    end
  end

  describe "asking for a bundle's restrictions by name" do
    test "is refused rather than raising", context do
      # getAccessRestrictions takes `plan` as a free-form string on a query marked
      # access: :free, and "BUNDLE" became an existing plan name the moment the
      # marker rows were added. Without the guard, any unauthenticated caller could
      # reach the bundle access path with no entitlement and turn a deliberate
      # MissingEntitlementError into a 500.
      %{conn: conn} = context

      result =
        execute(conn, """
        {
          getAccessRestrictions(planName: "BUNDLE", product: SANAPI) { name }
        }
        """)

      assert Map.has_key?(result, "errors")
      assert result["errors"] |> hd() |> Map.get("message") =~ "BUNDLE"
    end

    test "still works for a standard plan", context do
      %{conn: conn} = context

      result =
        execute(conn, """
        {
          getAccessRestrictions(planName: "PRO", product: SANAPI) { name }
        }
        """)

      refute Map.has_key?(result, "errors")
    end
  end

  describe "the API call quota" do
    test "is not reached by a santiment.net user, which is why the tests above pass", context do
      # Worth stating outright: the factory's default email is @santiment.net, and
      # those users are exempt from quota (`user_has_limits?/1`). Every test above
      # therefore proves access without touching the quota path. Without this note
      # the suite would look like it covered both.
      %{bundle_plan: plan, project: project} = context

      %{conn: conn} = subscribe(plan, ["social"])

      refute Map.has_key?(get_metric(conn, @packaged_metrics["social"], project.slug), "errors")
    end

    test "serves a customer who is subject to it", context do
      # The one test that proves a real paying bundle customer can be served. The
      # quota check runs on every API request and cannot derive a bundle's numbers
      # from its plan name, so this passes only because the resolved numbers are on
      # the api_call_limits row.
      %{bundle_plan: plan, project: project} = context

      %{conn: conn} =
        subscribe(plan, ["social"], email: unique_str("bundle-customer") <> "@example.com")

      result = get_metric(conn, @packaged_metrics["social"], project.slug)

      assert result["data"]["getMetric"]["timeseriesData"] != nil
      refute Map.has_key?(result, "errors")
    end

    test "reports the resolved monthly allowance, not a standard tier's", context do
      %{bundle_plan: plan} = context

      %{user: user} =
        subscribe(plan, ["social"], email: unique_str("bundle-quota") <> "@example.com")

      {:ok, %{api_calls_limits: limits}} = Sanbase.ApiCallLimit.usage_and_limits(:user, user)

      # The flat base of §6.3, not sanapi_pro's 600_000.
      assert limits.month == Sanbase.Billing.Plan.Bundle.Resolver.base_calls_per_month()
    end

    test "grows the allowance by the add-on a customer bought", context do
      %{bundle_plan: plan} = context

      %{subscription: subscription, user: user} =
        subscribe(plan, ["social"], email: unique_str("bundle-addon") <> "@example.com")

      {:ok, _} =
        Item.create(%{
          subscription_id: subscription.id,
          sku: hd(Bundle.ApiCallAddon.skus()),
          type: :api_calls,
          quantity: 2
        })

      {:ok, _} = Resolver.sync(subscription.id)

      {:ok, %{api_calls_limits: limits}} = Sanbase.ApiCallLimit.usage_and_limits(:user, user)

      {:ok, per_addon} = Bundle.ApiCallAddon.calls_per_month(hd(Bundle.ApiCallAddon.skus()))

      assert limits.month ==
               Sanbase.Billing.Plan.Bundle.Resolver.base_calls_per_month() + 2 * per_addon
    end
  end

  # ── Helpers ─────────────────────────────────────────────────────────────

  defp subscribe(plan, packages, opts \\ []) do
    user =
      case Keyword.get(opts, :email) do
        nil -> insert(:user)
        email -> insert(:user, email: email)
      end

    subscription =
      insert(:subscription_pro,
        user_id: user.id,
        plan_id: plan.id,
        status: :active,
        stripe_id: "sub_" <> Ecto.UUID.generate()
      )

    for slug <- packages do
      {:ok, _} = Item.create(%{subscription_id: subscription.id, sku: slug, type: :package})
    end

    {:ok, _} = Resolver.sync(subscription.id)

    {:ok, apikey} = Apikey.generate_apikey(user)

    %{
      user: user,
      subscription: subscription,
      packages: packages,
      apikey: apikey,
      conn: setup_apikey_auth(build_conn(), apikey)
    }
  end

  defp publish_snapshot do
    for {package, index} <- Enum.with_index(Bundle.Package.all()) do
      {:ok, category} =
        MetricCategory.create(%{name: package.category, display_order: index})

      {:ok, _} =
        MetricCategoryMapping.create(%{
          module: "Sanbase.Metric.BundleTestAdapter",
          metric: Map.fetch!(@packaged_metrics, package.slug),
          category_id: category.id
        })
    end

    {:ok, snapshot} = PackageSnapshot.publish(notes: "test")
    snapshot
  end

  defp also_categorize(metric, category_name) do
    category = Repo.get_by!(MetricCategory, name: category_name)

    {:ok, _} =
      MetricCategoryMapping.create(%{
        module: "Sanbase.Metric.BundleTestAdapter",
        metric: metric,
        category_id: category.id
      })
  end

  defp deny_queries(subscription) do
    {:ok, _} =
      subscription
      |> Subscription.bundle_entitlement_changeset(%{
        packages: ["social"],
        metric_access: %{"accessible" => []},
        query_access: %{"accessible" => []},
        signal_access: %{"accessible" => "all"},
        api_call_limits: %{"month" => 100_000, "hour" => 30_000, "minute" => 600},
        package_snapshot_version: PackageSnapshot.latest().version
      })
      |> Repo.update()
  end

  defp refusal(conn, metric, slug) do
    get_metric(conn, metric, slug)["errors"] |> hd() |> Map.get("message")
  end

  defp history_price_refusal(conn) do
    result =
      execute(conn, """
      {
        historyPrice(slug: "bitcoin", from: "utc_now-7d", to: "utc_now", interval: "1d") {
          priceUsd
        }
      }
      """)

    result["errors"] |> hd() |> Map.get("message")
  end

  defp get_metric(conn, metric, slug) do
    execute(conn, """
    {
      getMetric(metric: "#{metric}") {
        timeseriesData(slug: "#{slug}", from: "utc_now-7d", to: "utc_now", interval: "1d") {
          datetime
          value
        }
      }
    }
    """)
  end

  defp metric_is_accessible?(conn, metric) do
    execute(conn, """
    {
      getMetric(metric: "#{metric}") {
        metadata { isAccessible }
      }
    }
    """)
    |> get_in(["data", "getMetric", "metadata", "isAccessible"])
  end

  defp execute(conn, query) do
    conn
    |> post("/graphql", query_skeleton(query))
    |> json_response(200)
  end

  defp trending_words_resp do
    {:ok, %{~U[2026-08-01 00:00:00Z] => [%{word: "btc", score: 1.0}]}}
  end

  defp metric_resp do
    {:ok,
     [
       %{datetime: ~U[2026-08-01 00:00:00Z], value: 10.0},
       %{datetime: ~U[2026-08-02 00:00:00Z], value: 20.0}
     ]}
  end
end

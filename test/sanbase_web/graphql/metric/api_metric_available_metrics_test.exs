defmodule SanbaseWeb.Graphql.AvailableMetricsApiTest do
  use SanbaseWeb.ConnCase, async: false

  import Sanbase.Factory
  import SanbaseWeb.Graphql.TestHelpers

  @moduletag capture_log: true

  setup do
    %{user: user} = insert(:subscription_pro_sanbase, user: insert(:user))
    conn = setup_jwt_auth(build_conn(), user)

    [conn: conn]
  end

  test "get available metrics with regex filter", context do
    metrics = get_available_metrics(context.conn, %{name_regex_filter: "^mean_age_[\\d]+"})
    metrics = Enum.sort(metrics)

    expected =
      Enum.sort([
        "mean_age_180d",
        "mean_age_2y",
        "mean_age_5y",
        "mean_age_365d",
        "mean_age_3y",
        "mean_age_90d"
      ])

    assert metrics == expected
  end

  test "get available metrics with an invalid regex filter returns an error", context do
    query = """
    {
      getAvailableMetrics(nameRegexFilter: "(")
    }
    """

    error_msg = execute_query_with_error(context.conn, query, "getAvailableMetrics")
    assert error_msg =~ "Invalid nameRegexFilter"
  end

  test "get available metrics for selector with an invalid regex filter returns an error",
       context do
    query = """
    {
      getAvailableMetricsForSelector(selector: {slug: "bitcoin"}, nameRegexFilter: "(")
    }
    """

    error_msg = execute_query_with_error(context.conn, query, "getAvailableMetricsForSelector")
    assert error_msg =~ "Invalid nameRegexFilter"
  end

  test "get available metrics for selector without a selector returns an error", context do
    query = """
    {
      getAvailableMetricsForSelector
    }
    """

    error_msg = execute_query_with_error(context.conn, query, "getAvailableMetricsForSelector")
    assert error_msg == "Missing required `selector` argument"

    query = """
    {
      getAvailableMetricsForSelector(selector: null)
    }
    """

    error_msg = execute_query_with_error(context.conn, query, "getAvailableMetricsForSelector")
    assert error_msg == "Missing required `selector` argument"
  end

  test "get available metrics for selector without slug, contract or address returns an error",
       context do
    query = """
    {
      getAvailableMetricsForSelector(selector: {text: "lido"})
    }
    """

    error_msg = execute_query_with_error(context.conn, query, "getAvailableMetricsForSelector")
    assert error_msg =~ "The provided selector %{text: \"lido\"} is not supported"
    assert error_msg =~ "slug, contractAddress, address"
  end

  test "get available metrics for selector with a null slug or contract returns an error",
       context do
    for selector <- ["{slug: null}", "{contractAddress: null}"] do
      query = """
      {
        getAvailableMetricsForSelector(selector: #{selector})
      }
      """

      error_msg = execute_query_with_error(context.conn, query, "getAvailableMetricsForSelector")
      assert error_msg =~ "is not supported"
      assert error_msg =~ "slug, contractAddress, address"
    end
  end

  test "available metrics for selector with a slug and a null contract returns the metrics",
       context do
    project = insert(:random_project, twitter_link: "https://twitter.com/example")

    # Only the Twitter adapter runs for real; it matches a contract address before a slug
    Sanbase.Metric.Helper.metric_modules()
    |> List.delete(Sanbase.Twitter.MetricAdapter)
    |> Enum.each(&Mimic.stub(&1, :available_metrics, fn _selector, _opts -> {:ok, []} end))

    slug_only = get_available_metrics_for_selector(context.conn, %{slug: project.slug})

    query = """
    {
      getAvailableMetricsForSelector(selector: {slug: "#{project.slug}", contractAddress: null})
    }
    """

    result = execute_query(context.conn, query, "getAvailableMetricsForSelector")

    assert "twitter_followers" in slug_only
    assert Enum.sort(result) == Enum.sort(slug_only)
  end

  test "available metrics with selector slug", context do
    available_metrics = Sanbase.Metric.available_metrics()

    metrics =
      available_metrics |> Enum.shuffle() |> Enum.take(Enum.random(1..length(available_metrics)))

    Mimic.stub(Sanbase.Metric, :available_metrics_for_selector, fn _, _ -> {:ok, metrics} end)

    result = get_available_metrics_for_selector(context.conn, %{slug: "santiment"})

    assert Enum.sort(result) == Enum.sort(metrics)
  end

  test "available metrics with selector contract address", context do
    available_metrics = Sanbase.Metric.available_metrics()

    metrics =
      available_metrics |> Enum.shuffle() |> Enum.take(Enum.random(1..length(available_metrics)))

    Mimic.stub(Sanbase.Metric, :available_metrics_for_selector, fn _, _ -> {:ok, metrics} end)

    result = get_available_metrics_for_selector(context.conn, %{contract_address: "0x1"})

    assert Enum.sort(result) == Enum.sort(metrics)
  end

  test "available metrics with selector address", context do
    result = get_available_metrics_for_selector(context.conn, %{address: "0x1"})
    assert "nft_collection_max_price_usd" in result
  end

  describe "metrics visibility based on user access level" do
    setup do
      # Set up test metrics with different status levels
      {:ok, alpha_metric} = Sanbase.Metric.Registry.by_name("price_usd_5m", "timeseries")
      {:ok, beta_metric} = Sanbase.Metric.Registry.by_name("gini_index", "timeseries")

      # Update metrics status
      {:ok, _} = Sanbase.Metric.Registry.update(alpha_metric, %{status: "alpha"})
      {:ok, _} = Sanbase.Metric.Registry.update(beta_metric, %{status: "beta"})

      # Refresh registry to ensure changes are visible
      Sanbase.Metric.Registry.refresh_stored_terms()

      # Clear the Sanbase.Cache entries that cache metric status
      # These caches are used by get_metrics_by_status which is called by alpha_metrics(), beta_metrics(), etc.
      Sanbase.Cache.clear(
        {Sanbase.Metric, :get_metrics_by_status, ["alpha"]}
        |> Sanbase.Cache.hash()
      )

      Sanbase.Cache.clear(
        {Sanbase.Metric, :get_metrics_by_status, ["beta"]}
        |> Sanbase.Cache.hash()
      )

      Sanbase.Cache.clear(
        {Sanbase.Metric, :get_metrics_by_status, ["alpha", "beta"]}
        |> Sanbase.Cache.hash()
      )

      on_exit(fn ->
        # Clear the Sanbase.Cache entries to prevent leaking to other tests
        # We don't need to revert database changes as Ecto.SQL.Sandbox handles that automatically
        Sanbase.Cache.clear(
          {Sanbase.Metric, :get_metrics_by_status, ["alpha"]}
          |> Sanbase.Cache.hash()
        )

        Sanbase.Cache.clear(
          {Sanbase.Metric, :get_metrics_by_status, ["beta"]}
          |> Sanbase.Cache.hash()
        )

        Sanbase.Cache.clear(
          {Sanbase.Metric, :get_metrics_by_status, ["alpha", "beta"]}
          |> Sanbase.Cache.hash()
        )
      end)

      :ok
    end

    test "alpha users can see all available metrics" do
      user = insert(:user, metric_access_level: "alpha")
      insert(:subscription_pro_sanbase, user: user)
      conn = setup_jwt_auth(build_conn(), user)

      metrics = get_available_metrics2(conn)

      # Alpha users should see all metrics including alpha and beta ones
      assert "price_usd_5m" in metrics
      assert "gini_index" in metrics
    end

    test "beta users can see released and beta metrics" do
      user = insert(:user, metric_access_level: "beta")
      insert(:subscription_pro_sanbase, user: user)
      conn = setup_jwt_auth(build_conn(), user)

      metrics = get_available_metrics2(conn)

      # Beta users should not see alpha metrics
      refute "price_usd_5m" in metrics
      # But should see beta and released metrics
      assert "gini_index" in metrics
      assert "price_usd" in metrics
    end

    test "regular users can see only released metrics" do
      user = insert(:user, metric_access_level: "released")
      insert(:subscription_pro_sanbase, user: user)
      conn = setup_jwt_auth(build_conn(), user)

      metrics = get_available_metrics2(conn)

      # Regular users should only see released metrics
      refute "price_usd_5m" in metrics
      refute "gini_index" in metrics
      assert "price_usd" in metrics
    end

    test "an alpha user's cached result does not leak to a regular user" do
      alpha_user = insert(:user, metric_access_level: "alpha")
      insert(:subscription_pro_sanbase, user: alpha_user)
      alpha_conn = setup_jwt_auth(build_conn(), alpha_user)

      released_user = insert(:user, metric_access_level: "released")
      insert(:subscription_pro_sanbase, user: released_user)
      released_conn = setup_jwt_auth(build_conn(), released_user)

      # The alpha user populates the cache first
      assert "price_usd_5m" in get_available_metrics2(alpha_conn)

      metrics = get_available_metrics2(released_conn)
      refute "price_usd_5m" in metrics
      refute "gini_index" in metrics
      assert "price_usd" in metrics

      # And the other way around: the alpha user still sees the experimental metrics
      assert "price_usd_5m" in get_available_metrics2(alpha_conn)
    end

    test "unauthenticated users can see only released metrics" do
      conn = build_conn()

      metrics = get_available_metrics2(conn)

      # Unauthenticated users should only see released metrics
      refute "price_usd_5m" in metrics
      refute "gini_index" in metrics
      assert "price_usd" in metrics
    end
  end

  def get_available_metrics(conn, args) do
    query = """
    {
      getAvailableMetrics(#{map_to_args(args)})
    }
    """

    execute_query(conn, query, "getAvailableMetrics")
  end

  def get_available_metrics2(conn) do
    query = """
    {
      getAvailableMetrics
    }
    """

    execute_query(conn, query, "getAvailableMetrics")
  end

  def get_available_metrics_for_selector(conn, selector) do
    query = """
    {
      getAvailableMetricsForSelector(selector:#{map_to_input_object_str(selector)})
    }
    """

    execute_query(conn, query, "getAvailableMetricsForSelector")
  end
end

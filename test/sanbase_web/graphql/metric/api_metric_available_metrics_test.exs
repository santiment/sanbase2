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

      # Refresh the registry so the changes are visible
      :ok = Sanbase.Metric.Registry.refresh_stored_terms()

      on_exit(fn ->
        # :persistent_term outlives the sandbox rollback. A connection of its own does
        # not see the uncommitted status updates, so this restores the original data.
        :ok = Ecto.Adapters.SQL.Sandbox.checkout(Sanbase.Repo)
        :ok = Sanbase.Metric.Registry.refresh_stored_terms()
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

    test "an alpha user's cached result does not leak to beta, regular or anonymous users" do
      alpha_conn = conn_with_access_level("alpha")

      # The alpha user populates the cache first
      metrics = get_available_metrics2(alpha_conn)
      assert "price_usd_5m" in metrics
      assert "gini_index" in metrics

      metrics = get_available_metrics2(conn_with_access_level("beta"))
      refute "price_usd_5m" in metrics
      assert "gini_index" in metrics

      for conn <- [conn_with_access_level("released"), build_conn()] do
        metrics = get_available_metrics2(conn)
        refute "price_usd_5m" in metrics
        refute "gini_index" in metrics
        assert "price_usd" in metrics
      end
    end

    test "a regular user's cached result does not hide metrics from alpha and beta users" do
      # The regular user populates the cache first
      metrics = get_available_metrics2(conn_with_access_level("released"))
      refute "price_usd_5m" in metrics
      refute "gini_index" in metrics

      metrics = get_available_metrics2(conn_with_access_level("beta"))
      refute "price_usd_5m" in metrics
      assert "gini_index" in metrics

      metrics = get_available_metrics2(conn_with_access_level("alpha"))
      assert "price_usd_5m" in metrics
      assert "gini_index" in metrics
    end

    test "unauthenticated users' cached result does not hide metrics from alpha users" do
      refute "price_usd_5m" in get_available_metrics2(build_conn())
      assert "price_usd_5m" in get_available_metrics2(conn_with_access_level("alpha"))
    end

    test "metrics for an address selector are filtered by access level" do
      address_metric = "nft_collection_max_price_usd"
      {:ok, metric} = Sanbase.Metric.Registry.by_name(address_metric, "timeseries")
      {:ok, _} = Sanbase.Metric.Registry.update(metric, %{status: "alpha"})
      :ok = Sanbase.Metric.Registry.refresh_stored_terms()

      selector = %{address: "0x1"}

      assert address_metric in get_available_metrics_for_selector(
               conn_with_access_level("alpha"),
               selector
             )

      refute address_metric in get_available_metrics_for_selector(
               conn_with_access_level("released"),
               selector
             )

      refute address_metric in get_available_metrics_for_selector(build_conn(), selector)
    end

    test "an unknown or missing access level sees only released metrics" do
      metric = "nft_collection_max_price_usd"
      {:ok, registry_metric} = Sanbase.Metric.Registry.by_name(metric, "timeseries")
      {:ok, _} = Sanbase.Metric.Registry.update(registry_metric, %{status: "alpha"})
      :ok = Sanbase.Metric.Registry.refresh_stored_terms()

      available? = fn level ->
        {:ok, metrics} =
          Sanbase.Metric.available_metrics_for_selector(%{address: "0x1"},
            user_metric_access_level: level
          )

        metric in metrics
      end

      assert available?.("alpha")
      refute available?.("released")
      refute available?.(nil)
      refute available?.("unknown")
    end

    test "address: nil is rejected and address: nil alongside slug resolves slug metrics" do
      assert {:error, _} = Sanbase.Metric.available_metrics_for_selector(%{address: nil})

      parent = self()

      Mimic.stub(Sanbase.Price.MetricAdapter, :available_metrics, fn selector, _opts ->
        send(parent, {:price_adapter_selector, selector})
        {:ok, ["price_usd"]}
      end)

      metrics =
        case Sanbase.Metric.available_metrics_for_selector(%{address: nil, slug: "santiment"}) do
          {:ok, metrics} -> metrics
          {:nocache, {:ok, metrics}} -> metrics
        end

      assert_received {:price_adapter_selector, %{slug: "santiment"}}
      assert "price_usd" in metrics
      refute "nft_collection_max_price_usd" in metrics
    end

    test "the alpha/beta metric sets reflect a registry status change right after the refresh" do
      # Warm the cached alpha metrics set
      refute "nvt" in Sanbase.Metric.alpha_metrics()

      {:ok, metric} = Sanbase.Metric.Registry.by_name("nvt", "timeseries")
      {:ok, _} = Sanbase.Metric.Registry.update(metric, %{status: "alpha"})
      :ok = Sanbase.Metric.Registry.refresh_stored_terms()

      assert "nvt" in Sanbase.Metric.alpha_metrics()
      assert "nvt" in Sanbase.Metric.experimental_metrics()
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

  describe "allProjects availableMetricsExtended (whole-query cache)" do
    # allProjects responses are cached whole
    test "an alpha user's cached response does not leak to a regular user" do
      # The document cache stores results only when API call exporting is enabled
      before_send = SanbaseWeb.Graphql.AbsintheBeforeSend
      Application.put_env(before_send, :api_call_exporting_enabled, true)
      on_exit(fn -> Application.delete_env(before_send, :api_call_exporting_enabled) end)

      project = insert(:random_erc20_project)

      # "nvt" stands in for an alpha metric
      Mimic.stub(Sanbase.Metric, :available_metrics_for_selector, fn _selector, opts ->
        case Keyword.get(opts, :user_metric_access_level) do
          "alpha" -> {:ok, ["nvt", "price_usd"]}
          _ -> {:ok, ["price_usd"]}
        end
      end)

      query = "{ allProjects { slug availableMetricsExtended { metric } } }"

      project_metrics = fn conn ->
        execute_query(conn, query, "allProjects")
        |> Enum.find(&(&1["slug"] == project.slug))
        |> Map.fetch!("availableMetricsExtended")
        |> Enum.map(& &1["metric"])
      end

      alpha_user = insert(:user, metric_access_level: "alpha")
      released_user = insert(:user, metric_access_level: "released")

      assert "nvt" in project_metrics.(setup_jwt_auth(build_conn(), alpha_user))
      refute "nvt" in project_metrics.(setup_jwt_auth(build_conn(), released_user))
    end
  end

  describe "availableProjects for users with different lookback days" do
    test "are not served from each other's cache" do
      [p1, p2] = [insert(:random_erc20_project), insert(:random_erc20_project)]

      default_user = insert(:user)
      lookback_user = insert(:user, available_metrics_lookback_days: 7)

      # Only p1 has data within the last 7 days
      available_slugs = fn _metric, opts ->
        case Keyword.get(opts, :lookback_days) do
          7 -> {:ok, [p1.slug]}
          nil -> {:ok, [p1.slug, p2.slug]}
        end
      end

      Mimic.stub(Sanbase.Metric, :available_slugs, available_slugs)

      assert available_projects(setup_jwt_auth(build_conn(), default_user)) ==
               Enum.sort([p1.slug, p2.slug])

      assert available_projects(setup_jwt_auth(build_conn(), lookback_user)) == [p1.slug]
      assert available_projects(build_conn()) == Enum.sort([p1.slug, p2.slug])
    end
  end

  defp available_projects(conn) do
    query = """
    {
      getMetric(metric: "price_usd") {
        metadata { availableProjects { slug } }
      }
    }
    """

    execute_query(conn, query, "getMetric")
    |> get_in(["metadata", "availableProjects"])
    |> Enum.map(& &1["slug"])
    |> Enum.sort()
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

  defp conn_with_access_level(level) do
    user = insert(:user, metric_access_level: level)
    insert(:subscription_pro_sanbase, user: user)
    setup_jwt_auth(build_conn(), user)
  end
end

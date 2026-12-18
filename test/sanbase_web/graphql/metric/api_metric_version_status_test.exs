defmodule SanbaseWeb.Graphql.ApiMetricVersionStatusTest do
  @moduledoc "A version's alpha/beta status, on top of the metric's own status."
  use SanbaseWeb.ConnCase, async: false

  import Sanbase.Factory
  import SanbaseWeb.Graphql.TestHelpers
  import Sanbase.MetricVersionAliasHelpers

  alias Sanbase.Accounts.Apikey
  alias Sanbase.Billing.Plan.MetricVersionAccess
  alias Sanbase.Metric.VersionAlias

  @metric "daily_active_addresses"

  setup do
    VersionAlias.clear_cache()
    ensure_seeded_versions!()

    for {num, name, status} <- [
          {"7.0", "seven_beta:v1", "beta"},
          {"7.1", "seven_alpha:v1", "alpha"},
          {"7.2", "seven_released:v1", "released"}
        ] do
      create_alias!(%{
        version_num: num,
        version_name: name,
        status: status,
        plan_access: everyone()
      })
    end

    Sanbase.Cache.clear_all()
    :ok
  end

  test "status_accessible?/2" do
    assert Sanbase.Metric.status_accessible?("released", "released")
    assert Sanbase.Metric.status_accessible?("released", nil)
    assert Sanbase.Metric.status_accessible?("beta", "beta")
    assert Sanbase.Metric.status_accessible?("beta", "alpha")
    refute Sanbase.Metric.status_accessible?("beta", "released")
    refute Sanbase.Metric.status_accessible?("beta", nil)
    assert Sanbase.Metric.status_accessible?("alpha", "alpha")
    refute Sanbase.Metric.status_accessible?("alpha", "beta")

    # Deny by default on nil or typos/unknown statuses
    refute Sanbase.Metric.status_accessible?(nil, "alpha")
    refute Sanbase.Metric.status_accessible?("alpa", "alpha")
    refute Sanbase.Metric.status_accessible?("releasd", "released")
  end

  describe "getMetric" do
    test "a beta version is for beta and alpha users" do
      assert error(user("beta"), "seven_beta:v1") == nil
      assert error(user("alpha"), "7.0") == nil
      assert error(user("released"), "7.0") == "Metric version seven_beta:v1 is in beta phase."
    end

    test "an alpha version is for alpha users" do
      assert error(user("alpha"), "7.1") == nil
      assert error(user("beta"), "7.1") == "Metric version seven_alpha:v1 is in alpha phase."
    end

    test "a released version is for everyone" do
      assert error(user("released"), "7.2") == nil
    end

    test "anonymous callers are denied alpha and beta versions, basic auth gets them" do
      assert error_for_conn(build_conn(), "7.0") ==
               "Metric version seven_beta:v1 is in beta phase."

      assert error_for_conn(build_conn(), "7.1") ==
               "Metric version seven_alpha:v1 is in alpha phase."

      assert error_for_conn(build_conn(), "7.2") == nil

      basic = setup_basic_auth(build_conn(), "user", "pass")
      assert error_for_conn(basic, "7.0") == nil
      assert error_for_conn(basic, "7.1") == nil
    end

    test "is enforced also while plan access enforcement is off" do
      config = Application.get_env(:sanbase, MetricVersionAccess)

      try do
        Application.put_env(:sanbase, MetricVersionAccess, enforce: false)

        assert error(user("released"), "7.0") == "Metric version seven_beta:v1 is in beta phase."
        assert error(user("beta"), "7.1") == "Metric version seven_alpha:v1 is in alpha phase."
        assert error(user("alpha"), "7.1") == nil
      after
        Application.put_env(:sanbase, MetricVersionAccess, config)
      end
    end

    test "a failed read of the version rows denies, also while enforcement is off" do
      config = Application.get_env(:sanbase, MetricVersionAccess)
      fail = fn _query -> raise DBConnection.ConnectionError, message: "db down" end
      alpha_user = user("alpha")
      VersionAlias.clear_cache()

      try do
        Application.put_env(:sanbase, MetricVersionAccess, enforce: false)

        ExUnit.CaptureLog.capture_log(fn ->
          Sanbase.MimicHelpers.with_stubs([{Sanbase.Repo, [], [all: fail]}], fn ->
            context = %{auth: %{auth_method: :apikey, current_user: alpha_user}}

            assert MetricVersionAccess.check(@metric, "7.1", context) ==
                     {:error, "Metric version 7.1 cannot be checked right now. Try again later."}

            assert MetricVersionAccess.check(@metric, "1.0", context) == :ok

            assert MetricVersionAccess.usable_versions(@metric, ["1.0", "7.1"], context) == [
                     "1.0"
                   ]
          end)
        end)
      after
        Application.put_env(:sanbase, MetricVersionAccess, config)
      end
    end

    test "team-only hides the version name and phase from outsiders" do
      create_alias!(%{
        version_num: "7.3",
        version_name: "seven_team_alpha:v1",
        status: "alpha",
        team_only: true,
        plan_access: everyone()
      })

      outsider =
        insert(:user,
          email: "user#{System.unique_integer([:positive])}@example.com",
          metric_access_level: "released"
        )

      team_beta =
        insert(:user,
          email: "dev#{System.unique_integer([:positive])}@santiment.net",
          metric_access_level: "beta"
        )

      team_alpha =
        insert(:user,
          email: "dev#{System.unique_integer([:positive])}@santiment.net",
          metric_access_level: "alpha"
        )

      outsider_error = error(outsider, "7.3")
      assert outsider_error =~ "Metric version 7.3 is not available to any SanAPI plan."
      refute outsider_error =~ "seven_team_alpha"
      refute outsider_error =~ "alpha phase"

      assert error(team_beta, "7.3") == "Metric version seven_team_alpha:v1 is in alpha phase."
      assert error(team_alpha, "7.3") == nil
    end

    test "plan denial lists only versions the user's status level reaches" do
      # 2.1 requires yearly Business Max; 7.0 (beta), 7.1 (alpha), 7.2 (released) match FREE.
      released_error = error(user("released"), "2.1")
      beta_error = error(user("beta"), "2.1")
      alpha_error = error(user("alpha"), "2.1")

      assert released_error =~ "seven_released:v1"
      refute released_error =~ "seven_beta:v1"
      refute released_error =~ "seven_alpha:v1"

      assert beta_error =~ "seven_beta:v1"
      refute beta_error =~ "seven_alpha:v1"

      assert alpha_error =~ "seven_beta:v1"
      assert alpha_error =~ "seven_alpha:v1"
    end
  end

  test "availableVersions lists only the versions the user's level reaches" do
    versions = ["1.0", "7.0", "7.1", "7.2"]
    Mimic.stub(Sanbase.Metric, :available_versions, fn _ -> {:ok, versions} end)
    Mimic.stub(Sanbase.Metric, :available_versions, fn -> {:ok, %{@metric => versions}} end)

    assert available_versions(user("released")) == ["1.0", "7.2"]
    assert available_versions(user("beta")) == ["1.0", "7.0", "7.2"]
    assert available_versions(user("alpha")) == versions

    # getAccessRestrictions for the caller's own plan follows their access level
    assert restriction_version_nums(conn(user("released")), "SANAPI") == ["1.0", "7.2"]
    assert restriction_version_nums(conn(user("beta")), "SANAPI") == ["1.0", "7.0", "7.2"]
    assert restriction_version_nums(conn(user("alpha")), "SANAPI") == versions

    # A named plan omits alpha and beta versions even when asked by an alpha user
    assert restriction_version_nums(conn(user("alpha")), "SANAPI", "BUSINESS_MAX") == [
             "1.0",
             "7.2"
           ]
  end

  describe "with the metric's own status, the stricter one applies" do
    setup do
      project = insert(:random_erc20_project)
      from = Timex.shift(Timex.now(), days: -10)
      to = Timex.now()

      rows = [[DateTime.to_unix(from), 100], [DateTime.to_unix(to), 150]]
      mock = Sanbase.Mock.prepare_mock2(&Sanbase.ClickhouseRepo.query/3, {:ok, %{rows: rows}})

      query = fn version ->
        """
        {
          getMetric(metric: "#{@metric}", version: "#{version}") {
            timeseriesData(slug: "#{project.slug}", from: "#{from}", to: "#{to}", interval: "1d") {
              value
            }
          }
        }
        """
      end

      [query: query, mock: mock]
    end

    test "beta metric, alpha version", %{query: query, mock: mock} do
      with_metric_status(mock, "beta", fn ->
        assert data_error(query, user("beta"), "7.1") =~ "seven_alpha:v1 is in alpha phase"
        assert data_error(query, user("alpha"), "7.1") == nil
      end)
    end

    test "alpha metric, beta version", %{query: query, mock: mock} do
      with_metric_status(mock, "alpha", fn ->
        assert data_error(query, user("beta"), "7.0") =~ "is currently in alpha phase"
        assert data_error(query, user("alpha"), "7.0") == nil
      end)
    end

    test "beta metric, released version", %{query: query, mock: mock} do
      with_metric_status(mock, "beta", fn ->
        assert data_error(query, user("released"), "7.2") =~ "is currently in beta phase"
        assert data_error(query, user("beta"), "7.2") == nil
      end)
    end
  end

  # The stored terms are global, so the status is put back before the test ends.
  defp with_metric_status(mock, status, fun) do
    set_metric_status(status)

    try do
      Sanbase.Mock.run_with_mocks(mock, fun)
    after
      set_metric_status("released")
    end
  end

  defp set_metric_status(status) do
    {:ok, metric} = Sanbase.Metric.Registry.by_name(@metric, "timeseries")
    {:ok, _} = Sanbase.Metric.Registry.update(metric, %{status: status})
    :ok = Sanbase.Metric.Registry.refresh_stored_terms()
  end

  defp user(level), do: insert(:user, metric_access_level: level)

  defp conn(user) do
    {:ok, apikey} = Apikey.generate_apikey(user)
    setup_apikey_auth(build_conn(), apikey)
  end

  defp error(user, version), do: error_for_conn(conn(user), version)

  defp error_for_conn(conn, version) do
    query = ~s|{ getMetric(metric: "#{@metric}", version: "#{version}") { metadata { metric } } }|
    first_error(execute_query(conn, query))
  end

  defp data_error(query, user, version) do
    first_error(execute_query(conn(user), query.(version)))
  end

  defp first_error(%{"errors" => [%{"message" => message} | _]}), do: message
  defp first_error(%{"data" => _}), do: nil

  defp available_versions(user) do
    query =
      ~s|{ getMetric(metric: "#{@metric}") { metadata { availableVersions { versionNum } } } }|

    conn(user)
    |> execute_query(query, "getMetric")
    |> get_in(["metadata", "availableVersions"])
    |> Enum.map(& &1["versionNum"])
  end

  defp restriction_version_nums(conn, product, plan \\ nil) do
    plan_arg = if plan, do: ", plan: #{plan}", else: ""

    query = """
    {
      getAccessRestrictions(product: #{product}#{plan_arg}, filter: METRIC) {
        name
        availableVersions { versionNum }
      }
    }
    """

    conn
    |> execute_query(query, "getAccessRestrictions")
    |> Enum.find(&(&1["name"] == @metric))
    |> Map.fetch!("availableVersions")
    |> Enum.map(& &1["versionNum"])
  end
end

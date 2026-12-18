defmodule SanbaseWeb.Graphql.ApiMetricVersionStatusTest do
  @moduledoc "A version's alpha/beta status, on top of the metric's own status."
  use SanbaseWeb.ConnCase, async: false

  import Sanbase.Factory
  import SanbaseWeb.Graphql.TestHelpers
  import Sanbase.MetricVersionAliasHelpers

  alias Sanbase.Accounts.Apikey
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
    assert Sanbase.Metric.status_accessible?("beta", "beta")
    assert Sanbase.Metric.status_accessible?("beta", "alpha")
    refute Sanbase.Metric.status_accessible?("beta", "released")
    refute Sanbase.Metric.status_accessible?("beta", nil)
    assert Sanbase.Metric.status_accessible?("alpha", "alpha")
    refute Sanbase.Metric.status_accessible?("alpha", "beta")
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
  end

  test "availableVersions lists only the versions the user's level reaches" do
    versions = ["1.0", "7.0", "7.1", "7.2"]
    Mimic.stub(Sanbase.Metric, :available_versions, fn _ -> {:ok, versions} end)

    assert available_versions(user("released")) == ["1.0", "7.2"]
    assert available_versions(user("beta")) == ["1.0", "7.0", "7.2"]
    assert available_versions(user("alpha")) == versions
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

  defp error(user, version) do
    query = ~s|{ getMetric(metric: "#{@metric}", version: "#{version}") { metadata { metric } } }|
    first_error(execute_query(conn(user), query))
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
end

defmodule SanbaseWeb.Graphql.ApiMetricVersionTeamOnlyTest do
  @moduledoc ~s"""
  Team-only metric versions: only users with an @santiment.net email see and use
  them, and they still need the plan access. Everyone else is answered as for a
  version that does not exist.
  """
  use SanbaseWeb.ConnCase, async: false

  import ExUnit.CaptureLog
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

    # Every plan on both products has it - only the team gate is left.
    create_alias!(%{
      version_num: "7.0",
      version_name: "seven:v1",
      team_only: true,
      plan_access: everyone()
    })

    # Only Business Max on SanAPI.
    create_alias!(%{
      version_num: "8.0",
      version_name: "eight:v1",
      team_only: true,
      plan_access: [%{product: "SANAPI", plan: "BUSINESS_MAX"}]
    })

    Sanbase.Cache.clear_all()
    :ok
  end

  describe "team_member?/1" do
    test "is an @santiment.net email, in any case" do
      assert MetricVersionAccess.team_member?(%{email: "dev@santiment.net"})
      assert MetricVersionAccess.team_member?(%{email: "Dev@SANTIMENT.NET"})

      refute MetricVersionAccess.team_member?(%{email: "dev@evilsantiment.net"})
      refute MetricVersionAccess.team_member?(%{email: "dev@santiment.net.evil.com"})
      refute MetricVersionAccess.team_member?(%{email: "dev@santiment.network"})
      refute MetricVersionAccess.team_member?(%{email: nil})
      refute MetricVersionAccess.team_member?(nil)
    end
  end

  describe "getMetric" do
    test "a team member with the plan access can use it, by number and by name" do
      conn = apikey_conn(team_user(), nil)

      assert allowed?(conn, "7.0")
      assert allowed?(conn, "seven:v1")
      assert allowed?(jwt_conn(team_user()), "seven:v1")
    end

    test "a team member still needs the plan access" do
      assert denied?(apikey_conn(team_user(), nil), "8.0")
      assert allowed?(apikey_conn(team_user(), :subscription_business_max_monthly), "eight:v1")
    end

    test "anyone else is denied, whatever their plan, as for a version without a row" do
      conn = apikey_conn(outsider(), :subscription_business_max_yearly)

      error = execute_query_with_error(conn, query("7.0"), "getMetric")

      assert error ==
               execute_query_with_error(conn, query("9.0"), "getMetric")
               |> String.replace("9.0", "7.0")

      assert error =~ "Metric version 7.0 is not available to any SanAPI plan."
      refute error =~ "seven"
      refute error =~ "eight"

      assert denied?(jwt_conn(outsider()), "7.0")
      assert denied?(build_conn(), "7.0")
    end

    test "a team-only api_only version does not reveal its name or exposure on Sanbase" do
      create_alias!(%{
        version_num: "7.1",
        version_name: "seven_api:v1",
        exposed_in: "api_only",
        team_only: true,
        plan_access: [%{product: "SANAPI", plan: "ANY"}]
      })

      error = execute_query_with_error(jwt_conn(outsider()), query("7.1"), "getMetric")

      assert error =~ "Metric version 7.1 is not available to any Sanbase plan."
      refute error =~ "seven_api"
      refute error =~ "available only in SanAPI"

      team_error = execute_query_with_error(jwt_conn(team_user()), query("7.1"), "getMetric")
      assert team_error == "Metric version seven_api:v1 is available only in SanAPI."
    end

    test "its name is unknown to anyone else, and not among the known names" do
      conn = apikey_conn(outsider(), :subscription_business_max_yearly)

      error = execute_query_with_error(conn, query("seven:v1"), "getMetric")

      assert error =~ ~s("seven:v1" is not a known version name)
      [_, known] = Regex.run(~r/Known names: (.*)\. Numeric/, error)
      refute known =~ "seven"
      refute known =~ "eight"
      assert known =~ "modern:v1"
    end

    test "the versions listed in a denial leave team-only versions out for others" do
      # 2.1 needs a yearly Business Max; 7.0 and 8.0 would match this caller's plan.
      error = fn user ->
        user
        |> apikey_conn(:subscription_business_max_monthly)
        |> execute_query_with_error(query("2.1"), "getMetric")
      end

      refute error.(outsider()) =~ "seven:v1"
      refute error.(outsider()) =~ "eight:v1"
      assert error.(team_user()) =~ "seven:v1"
      assert error.(team_user()) =~ "eight:v1"
    end

    test "is enforced also while plan access enforcement is off" do
      config = Application.get_env(:sanbase, MetricVersionAccess)

      try do
        Application.put_env(:sanbase, MetricVersionAccess, enforce: false)

        log =
          capture_log(fn ->
            assert denied?(apikey_conn(outsider(), :subscription_business_max_yearly), "7.0")
          end)

        assert log =~ "[MetricVersionAccess] Denied"
        assert log =~ "reason=team_only"

        # The team member's plan access is not enforced, as for everyone else
        assert allowed?(apikey_conn(team_user(), nil), "8.0")
      after
        Application.put_env(:sanbase, MetricVersionAccess, config)
      end
    end

    test "basic auth gets it" do
      conn = setup_basic_auth(build_conn(), "user", "pass")

      assert allowed?(conn, "7.0")
      assert allowed?(conn, "seven:v1")
    end
  end

  describe "an Experimental version" do
    @experimental "Experimental (Weighted Age)"

    setup do
      # A migrated test database already has this row; one loaded from structure.sql
      # does not.
      row =
        Sanbase.Repo.get_by(VersionAlias, scope: "global", version_num: @experimental) ||
          create_alias!(%{
            version_num: @experimental,
            version_name: "experimental_weighted_age:v1"
          })

      {:ok, _} = VersionAlias.update(row, %{team_only: true})

      Mimic.stub(Sanbase.Metric, :available_versions, fn _ -> {:ok, ["1.0", @experimental]} end)
      Sanbase.Cache.clear_all()
      :ok
    end

    test "needs both alpha access and the team" do
      alpha_team = alpha(team_user())
      alpha_outsider = alpha(outsider())

      assert allowed?(apikey_conn(alpha_team, nil), @experimental)
      assert allowed?(apikey_conn(alpha_team, nil), "experimental_weighted_age:v1")

      assert execute_query_with_error(
               apikey_conn(alpha_outsider, nil),
               query(@experimental),
               "getMetric"
             ) =~
               "Metric version #{@experimental} is not available to any SanAPI plan."

      # The alpha rule still comes first
      assert execute_query_with_error(
               apikey_conn(team_user(), nil),
               query(@experimental),
               "getMetric"
             ) =~
               "only users with alpha access"
    end

    test "is listed only for alpha team members" do
      assert metadata_version_nums(apikey_conn(alpha(team_user()), nil)) == ["1.0", @experimental]
      assert metadata_version_nums(apikey_conn(alpha(outsider()), nil)) == ["1.0"]
      assert metadata_version_nums(apikey_conn(team_user(), nil)) == ["1.0"]
    end
  end

  describe "availableVersions" do
    setup do
      Mimic.stub(Sanbase.Metric, :available_versions, fn _ -> {:ok, ["1.0", "7.0", "8.0"]} end)

      Mimic.stub(Sanbase.Metric, :available_versions, fn ->
        {:ok, %{@metric => ["1.0", "7.0", "8.0"]}}
      end)

      :ok
    end

    test "a team member gets its name" do
      query = """
      { getMetric(metric: "#{@metric}") { metadata { availableVersions { versionNum versionName } } } }
      """

      versions =
        apikey_conn(team_user(), nil)
        |> execute_query(query, "getMetric")
        |> get_in(["metadata", "availableVersions"])

      assert %{"versionNum" => "7.0", "versionName" => "seven:v1"} in versions
    end

    test "in the metric metadata, only a team member sees it, with its plan access" do
      assert metadata_version_nums(apikey_conn(team_user(), nil)) == ["1.0", "7.0"]

      assert metadata_version_nums(apikey_conn(team_user(), :subscription_business_max_yearly)) ==
               ["1.0", "7.0", "8.0"]

      assert metadata_version_nums(apikey_conn(outsider(), :subscription_business_max_yearly)) ==
               ["1.0"]

      assert metadata_version_nums(build_conn()) == ["1.0"]
    end

    test "in getAccessRestrictions, for the caller's own plan" do
      assert restriction_version_nums(apikey_conn(team_user(), nil), "SANAPI") == ["1.0", "7.0"]
      assert restriction_version_nums(jwt_conn(team_user()), "SANBASE") == ["1.0", "7.0"]

      assert restriction_version_nums(apikey_conn(outsider(), nil), "SANAPI") == ["1.0"]
      assert restriction_version_nums(jwt_conn(outsider()), "SANBASE") == ["1.0"]
    end

    test "in getAccessRestrictions, a named plan does not have it - it is not the caller's" do
      assert restriction_version_nums(jwt_conn(team_user()), "SANAPI", "BUSINESS_MAX") == ["1.0"]
    end

    test "leaves team-only versions out for outsiders also while plan access enforcement is off" do
      config = Application.get_env(:sanbase, MetricVersionAccess)

      try do
        Application.put_env(:sanbase, MetricVersionAccess, enforce: false)

        assert metadata_version_nums(apikey_conn(outsider(), :subscription_business_max_yearly)) ==
                 ["1.0"]

        assert restriction_version_nums(apikey_conn(outsider(), nil), "SANAPI") == ["1.0"]
        assert metadata_version_nums(apikey_conn(team_user(), nil)) == ["1.0", "7.0", "8.0"]
      after
        Application.put_env(:sanbase, MetricVersionAccess, config)
      end
    end
  end

  defp team_user(),
    do: insert(:user, email: "dev#{System.unique_integer([:positive])}@santiment.net")

  defp alpha(user) do
    user |> Ecto.Changeset.change(metric_access_level: "alpha") |> Sanbase.Repo.update!()
  end

  # The user factory gives every user an @santiment.net email.
  defp outsider(),
    do: insert(:user, email: "user#{System.unique_integer([:positive])}@example.com")

  defp apikey_conn(user, subscription_factory) do
    if subscription_factory, do: insert(subscription_factory, user: user)
    {:ok, apikey} = Apikey.generate_apikey(user)
    setup_apikey_auth(build_conn(), apikey)
  end

  defp jwt_conn(user), do: setup_jwt_auth(build_conn(), user)

  defp allowed?(conn, version) do
    match?(
      %{"data" => %{"getMetric" => %{"metadata" => %{"metric" => @metric}}}},
      execute_query(conn, query(version))
    )
  end

  defp denied?(conn, version) do
    case execute_query(conn, query(version)) do
      %{"errors" => [%{"message" => "Metric version " <> _}]} -> true
      _ -> false
    end
  end

  defp query(version) do
    """
    {
      getMetric(metric: "#{@metric}", version: "#{version}") {
        metadata { metric }
      }
    }
    """
  end

  defp metadata_version_nums(conn) do
    query = """
    { getMetric(metric: "#{@metric}") { metadata { availableVersions { versionNum } } } }
    """

    conn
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

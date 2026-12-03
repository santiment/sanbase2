defmodule Sanbase.Metric.Registry.Dump.LocalGuardTest do
  use ExUnit.Case, async: true

  alias Sanbase.Metric.Registry.Dump.LocalGuard

  @local [
    env: :dev,
    deployment_env: "dev",
    database_url: nil,
    repo_url: nil,
    hostname: "localhost",
    database: "sanbase_dev"
  ]

  describe "check_config!/1" do
    test "accepts a local dev or test database" do
      assert :ok = LocalGuard.check_config!(@local)

      assert :ok =
               LocalGuard.check_config!(
                 Keyword.merge(@local, env: :test, database: "sanbase_test")
               )

      assert :ok = LocalGuard.check_config!(Keyword.merge(@local, database: "sanbase_test3"))
      assert :ok = LocalGuard.check_config!(Keyword.merge(@local, hostname: nil))
      assert :ok = LocalGuard.check_config!(Keyword.merge(@local, hostname: "127.0.0.1"))
      assert :ok = LocalGuard.check_config!(Keyword.merge(@local, database_url: ""))
    end

    test "refuses the prod app env" do
      assert_raise RuntimeError, ~r/app env is :prod/, fn ->
        LocalGuard.check_config!(Keyword.put(@local, :env, :prod))
      end
    end

    test "refuses stage and prod deployments" do
      for deployment_env <- ["stage", "prod"] do
        assert_raise RuntimeError, ~r/DEPLOYMENT_ENVIRONMENT/, fn ->
          LocalGuard.check_config!(Keyword.put(@local, :deployment_env, deployment_env))
        end
      end
    end

    test "refuses when DATABASE_URL is set, even to localhost" do
      assert_raise RuntimeError, ~r/DATABASE_URL/, fn ->
        LocalGuard.check_config!(
          Keyword.put(@local, :database_url, "ecto://u:p@localhost/sanbase_dev")
        )
      end
    end

    test "refuses a repo configured with a url" do
      assert_raise RuntimeError, ~r/:url/, fn ->
        LocalGuard.check_config!(Keyword.put(@local, :repo_url, "ecto://u:p@localhost/x"))
      end
    end

    test "refuses a remote hostname" do
      assert_raise RuntimeError, ~r/hostname .* is not local/, fn ->
        LocalGuard.check_config!(
          Keyword.put(@local, :hostname, "postgres-rds-stage.example.amazonaws.com")
        )
      end
    end

    test "refuses a database that is not a local dev/test one" do
      for database <- ["santiment", "sanbase", "sanbase_dev_copy", nil] do
        assert_raise RuntimeError, ~r/database name/, fn ->
          LocalGuard.check_config!(Keyword.put(@local, :database, database))
        end
      end
    end
  end

  describe "check_connection!/1" do
    test "accepts a unix socket or loopback connection to a local database" do
      for address <- [nil, "127.0.0.1", "::1"] do
        assert :ok =
                 LocalGuard.check_connection!(database: "sanbase_dev", server_address: address)
      end
    end

    test "refuses a remote server" do
      assert_raise RuntimeError, ~r/server address/, fn ->
        LocalGuard.check_connection!(database: "sanbase_dev", server_address: "10.0.3.17")
      end
    end

    test "refuses a database that is not a local dev/test one" do
      assert_raise RuntimeError, ~r/connected database/, fn ->
        LocalGuard.check_connection!(database: "santiment", server_address: nil)
      end
    end
  end

  test "the test database is disposable, the dev database is not" do
    assert LocalGuard.disposable_test_database?("sanbase_test")
    assert LocalGuard.disposable_test_database?("sanbase_test2")
    refute LocalGuard.disposable_test_database?("sanbase_dev")
  end
end

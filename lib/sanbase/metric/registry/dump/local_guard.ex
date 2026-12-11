defmodule Sanbase.Metric.Registry.Dump.LocalGuard do
  @moduledoc """
  Allow-list guard for the metric registry dump tasks.

  Loading the dump wipes tables, so it must only ever run against a local dev or
  test database. Unlike `Sanbase.Utils.prod_db?/0`, which only recognizes prod
  hostnames, this guard is an allow-list: everything must positively look local,
  otherwise it raises. Stage is refused too.

  There are two layers:

    * `ensure_local_config!/0` - checks the configuration before connecting:
      app env, deployment env, `DATABASE_URL`, the `Sanbase.Repo` url, hostname
      and database name.
    * `ensure_local_connection!/1` - checks the live connection, so a config
      overridden at runtime is still caught: the server address must be a unix
      socket or loopback, and the connected database name must be a local one.

  The one exception is the CI test database, see `ci_test_database?/0`.

  Both are called by `Sanbase.Metric.Registry.Dump`, not only by the mix tasks, so
  calling the functions from a remote console on a release is refused as well.
  """

  @local_hosts ["localhost", "127.0.0.1", "::1"]
  @local_database_regex ~r/^sanbase_(dev|test\d*)$/

  @doc """
  Raise unless the configuration points at a local dev/test database.
  """
  @spec ensure_local_config!() :: :ok
  def ensure_local_config!() do
    repo_config = Application.get_env(:sanbase, Sanbase.Repo, [])

    check_config!(
      env: Sanbase.Utils.Config.module_get(Sanbase, :env),
      deployment_env: Sanbase.Utils.Config.module_get(Sanbase, :deployment_env),
      database_url: System.get_env("DATABASE_URL"),
      pool: repo_config[:pool],
      repo_url: resolve(repo_config[:url]),
      hostname: resolve(repo_config[:hostname]),
      database: resolve(repo_config[:database])
    )
  end

  @doc false
  @spec check_config!(Keyword.t()) :: :ok
  def check_config!(opts) do
    env = Keyword.fetch!(opts, :env)
    deployment_env = Keyword.fetch!(opts, :deployment_env)
    database_url = Keyword.fetch!(opts, :database_url)
    repo_url = Keyword.fetch!(opts, :repo_url)
    hostname = Keyword.fetch!(opts, :hostname)
    database = Keyword.fetch!(opts, :database)
    pool = Keyword.get(opts, :pool)

    cond do
      env not in [:dev, :test] ->
        refuse!("the app env is #{inspect(env)}, only :dev and :test are allowed")

      deployment_env not in ["dev", "test"] ->
        refuse!("DEPLOYMENT_ENVIRONMENT is #{inspect(deployment_env)}")

      database_url not in [nil, ""] and
          not ci_test_database?(env: env, pool: pool, database_url: database_url) ->
        refuse!("the DATABASE_URL env var is set, which indicates a deployed environment")

      repo_url not in [nil, ""] ->
        refuse!("Sanbase.Repo is configured with a :url")

      hostname not in [nil | @local_hosts] ->
        refuse!("the Sanbase.Repo hostname #{inspect(hostname)} is not local")

      not local_database_name?(database) ->
        refuse!("the database name #{inspect(database)} is not a local dev/test database")

      true ->
        :ok
    end
  end

  @doc """
  Raise unless the live connection of `repo` is to a local dev/test database.
  Run it inside the transaction that does the work, so it checks that connection.
  """
  @spec ensure_local_connection!(module()) :: :ok
  def ensure_local_connection!(repo) do
    if ci_test_database?() do
      :ok
    else
      %{rows: [[database, server_address]]} =
        repo.query!("SELECT current_database(), host(inet_server_addr())")

      check_connection!(database: database, server_address: server_address)
    end
  end

  @doc false
  @spec check_connection!(Keyword.t()) :: :ok
  def check_connection!(opts) do
    database = Keyword.fetch!(opts, :database)
    # nil over a unix socket
    server_address = Keyword.fetch!(opts, :server_address)

    cond do
      server_address not in [nil, "127.0.0.1", "::1"] ->
        refuse!("the database server address #{inspect(server_address)} is not local")

      not local_database_name?(database) ->
        refuse!("the connected database #{inspect(database)} is not a local dev/test database")

      true ->
        :ok
    end
  end

  @doc """
  A disposable test database: the app env is :test and the name is sanbase_test*,
  or the CI test database. Loading into it does not need a confirmation.
  """
  @spec disposable_test_database?(String.t()) :: boolean()
  def disposable_test_database?(database) do
    disposable_test_database?(database,
      env: Sanbase.Utils.Config.module_get(Sanbase, :env),
      ci_test_database?: ci_test_database?()
    )
  end

  @doc false
  @spec disposable_test_database?(String.t(), Keyword.t()) :: boolean()
  def disposable_test_database?(database, opts) do
    Keyword.fetch!(opts, :ci_test_database?) or
      (Keyword.fetch!(opts, :env) == :test and is_binary(database) and
         database =~ ~r/^sanbase_test\d*$/)
  end

  @doc """
  The CI test database: a throwaway Postgres container that the test run reaches
  by its docker network alias, e.g. `postgres://postgres:password@test-db-p1/postgres`.

  Requires the :test app env and the SQL sandbox pool, which no deployment uses, and
  a `DATABASE_URL` host with a single label and no "aws" or "amazon" in it. Stage and
  prod hosts are domain names and IP addresses have dots, so neither matches.
  """
  @spec ci_test_database?() :: boolean()
  def ci_test_database?() do
    ci_test_database?(
      env: Sanbase.Utils.Config.module_get(Sanbase, :env),
      pool: Application.get_env(:sanbase, Sanbase.Repo, [])[:pool],
      database_url: System.get_env("DATABASE_URL")
    )
  end

  @doc false
  @spec ci_test_database?(Keyword.t()) :: boolean()
  def ci_test_database?(opts) do
    Keyword.fetch!(opts, :env) == :test and
      Keyword.fetch!(opts, :pool) == Ecto.Adapters.SQL.Sandbox and
      container_host?(Keyword.fetch!(opts, :database_url))
  end

  defp container_host?(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) ->
        host =~ ~r/^[a-z][a-z0-9-]*$/i and not (host =~ ~r/aws|amazon/i)

      _ ->
        false
    end
  end

  defp container_host?(_url), do: false

  defp local_database_name?(database),
    do: is_binary(database) and database =~ @local_database_regex

  defp resolve({:system, env_var, default}), do: System.get_env(env_var) || default
  defp resolve({:system, env_var}), do: System.get_env(env_var)
  defp resolve(other), do: other

  defp refuse!(reason) do
    raise """
    Refusing to touch the metric registry tables: #{reason}.

    The metric registry dump is loaded only into a local dev or test database
    (sanbase_dev / sanbase_test on localhost). It never runs against stage or prod.
    """
  end
end

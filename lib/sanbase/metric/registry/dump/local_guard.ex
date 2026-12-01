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
      repo_url: resolve(repo_config[:url]),
      hostname: resolve(repo_config[:hostname]),
      database: resolve(repo_config[:database])
    )
  end

  @doc false
  # Pure version of ensure_local_config!/0, so it can be unit tested.
  @spec check_config!(Keyword.t()) :: :ok
  def check_config!(opts) do
    env = Keyword.fetch!(opts, :env)
    deployment_env = Keyword.fetch!(opts, :deployment_env)
    database_url = Keyword.fetch!(opts, :database_url)
    repo_url = Keyword.fetch!(opts, :repo_url)
    hostname = Keyword.fetch!(opts, :hostname)
    database = Keyword.fetch!(opts, :database)

    cond do
      env not in [:dev, :test] ->
        refuse!("the app env is #{inspect(env)}, only :dev and :test are allowed")

      deployment_env not in ["dev", "test"] ->
        refuse!("DEPLOYMENT_ENVIRONMENT is #{inspect(deployment_env)}")

      database_url not in [nil, ""] ->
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
    %{rows: [[database, server_address]]} =
      repo.query!("SELECT current_database(), host(inet_server_addr())")

    check_connection!(database: database, server_address: server_address)
  end

  @doc false
  @spec check_connection!(Keyword.t()) :: :ok
  def check_connection!(opts) do
    database = Keyword.fetch!(opts, :database)
    # nil when connected over a unix socket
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
  A disposable test database: the app env is :test and the name is sanbase_test*.
  Loading into it does not need a confirmation.
  """
  @spec disposable_test_database?(String.t()) :: boolean()
  def disposable_test_database?(database) do
    Sanbase.Utils.Config.module_get(Sanbase, :env) == :test and
      is_binary(database) and database =~ ~r/^sanbase_test\d*$/
  end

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

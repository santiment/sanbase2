defmodule Sanbase.LoadTest.DbGuard do
  @moduledoc """
  Safety guard for the `load_test.*` mix tasks, which insert/delete data.

  They must only ever run against a local database. There are two layers:

    * `ensure_local_database!/0` - checks the configuration before the app starts.
      It raises when the environment points at a deployed database: `DATABASE_URL`
      or `Sanbase.Repo` `:url` set to a non-local host (e.g. an AWS RDS instance),
      a non-local `Sanbase.Repo` hostname, or `MIX_ENV=prod`.
    * `ensure_local_connection!/0` - checks the live connection after the app
      starts, so a tunnel or port-forward that makes a deployed database reachable
      on `localhost` is refused too: the server address must be a unix socket or
      loopback, and the connected database must be `sanbase_dev`, or `sanbase_test`
      with an optional number after it.

  The tasks call `start_app_on_local_database!/0`, which runs both around the app start.
  """

  @local_hosts ["localhost", "127.0.0.1", "::1", nil]
  @local_server_addresses [nil, "127.0.0.1", "::1"]
  @local_database_regex ~r/^sanbase_(dev|test\d*)$/

  @spec start_app_on_local_database!() :: :ok
  def start_app_on_local_database!() do
    Mix.Task.run("app.config")
    ensure_local_database!()
    Mix.Task.run("app.start")
    ensure_local_connection!()
  end

  @spec ensure_local_database!() :: :ok
  def ensure_local_database!() do
    database_url = System.get_env("DATABASE_URL")
    repo_config = Application.get_env(:sanbase, Sanbase.Repo, [])
    repo_url = resolve(repo_config[:url])
    repo_hostname = resolve(repo_config[:hostname])

    check_local!(
      env: Sanbase.Utils.Config.module_get(Sanbase, :env),
      database_url: database_url,
      repo_url: repo_url,
      hosts: [url_host(database_url), url_host(repo_url), repo_hostname]
    )
  end

  @doc false
  def check_local!(opts) do
    env = Keyword.fetch!(opts, :env)
    database_url = Keyword.fetch!(opts, :database_url)
    repo_url = Keyword.get(opts, :repo_url)
    hosts = Keyword.fetch!(opts, :hosts)
    aws_url = Enum.find([database_url, repo_url], &aws_url?/1)

    cond do
      env == :prod ->
        refuse!("MIX_ENV is :prod")

      aws_url ->
        refuse!("database URL points to AWS: #{scrub(aws_url)}")

      Enum.any?(hosts, &(&1 not in @local_hosts)) ->
        refuse!("database host is not local: #{inspect(Enum.reject(hosts, &is_nil/1))}")

      true ->
        :ok
    end
  end

  @spec ensure_local_connection!() :: :ok
  def ensure_local_connection!() do
    %{rows: [[database, server_address]]} =
      Sanbase.Repo.query!("SELECT current_database(), host(inet_server_addr())")

    check_connection!(database: database, server_address: server_address)
  end

  @doc false
  def check_connection!(opts) do
    database = Keyword.fetch!(opts, :database)
    # nil over a unix socket
    server_address = Keyword.fetch!(opts, :server_address)

    cond do
      server_address not in @local_server_addresses ->
        refuse!("the database server address #{inspect(server_address)} is not local")

      not (is_binary(database) and database =~ @local_database_regex) ->
        refuse!("the connected database #{inspect(database)} is not a local dev/test database")

      true ->
        :ok
    end
  end

  defp aws_url?(url) when is_binary(url), do: url =~ ~r/amazonaws|rds\.|\.aws\./i
  defp aws_url?(_), do: false

  defp url_host(nil), do: nil
  defp url_host(url), do: URI.parse(url).host

  defp resolve({:system, env_var, default}), do: System.get_env(env_var) || default
  defp resolve({:system, env_var}), do: System.get_env(env_var)
  defp resolve(other), do: other

  defp refuse!(reason) do
    raise """
    Refusing to run a load-test task against a non-local database: #{reason}.

    These tasks insert and delete data and must only run against localhost.
    """
  end

  defp scrub(url) do
    uri = URI.parse(url)
    "#{uri.scheme}://#{uri.host}:#{uri.port}/#{uri.path}"
  end
end

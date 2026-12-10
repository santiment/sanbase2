defmodule SanbaseWeb.Graphql.Middlewares.NormalizeMetricVersion do
  @moduledoc """
  Rewrite the `version` argument of `getMetric` from a name ("modern_pit:v1") to
  the canonical version ("2.1"). Runs first, so logging, access checks, cache
  keys and SQL all see the canonical version. The names are looked up in the
  metric's version scope. The names of team-only versions are known only to callers
  who may see them (`Sanbase.Billing.Plan.MetricVersionAccess.sees_team_only?/1`).
  """

  @behaviour Absinthe.Middleware

  alias Absinthe.Resolution
  alias Sanbase.Billing.Plan.MetricVersionAccess

  @impl Absinthe.Middleware
  def call(%Resolution{arguments: %{metric: metric, version: version}} = resolution, _opts)
      when is_binary(version) do
    scope = Sanbase.Metric.version_scope(metric)

    opts = [include_team_only?: MetricVersionAccess.sees_team_only?(resolution.context)]

    case Sanbase.Metric.VersionAlias.to_version_num(version, scope, opts) do
      {:ok, version_num} -> put_in(resolution.arguments.version, version_num)
      {:error, error} -> Resolution.put_result(resolution, {:error, error})
    end
  end

  def call(%Resolution{} = resolution, _opts), do: resolution
end

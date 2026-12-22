defmodule Sanbase.MCP2.Catalog.SelectorValues do
  @moduledoc """
  The values a selector of a labelled metric can take. There are two label systems:
  metrics selected by `owner` and `label`, and metrics selected by one `label_fqn`.
  """

  alias Sanbase.Clickhouse.Exchanges
  alias Sanbase.Metric

  @cache_ttl_seconds 3600
  @fields [{"owner", :owner}, {"label", :label}, {"label_fqn", :label_fqn}]

  @doc "The fields of the metric whose values can be listed."
  @spec completable_fields([atom()], [[atom()]]) :: [String.t()]
  def completable_fields(selectors, required_selectors) do
    accepted = List.flatten([selectors, required_selectors])
    for {name, field} <- @fields, field in accepted, do: name
  end

  @doc """
  All values of `field`, sorted. `owner` narrows the values of `label`, the backends
  cannot narrow anything else.
  """
  @spec list(String.t(), String.t(), String.t() | nil, String.t() | nil) ::
          {:ok, [String.t()]} | {:error, term()}
  def list(metric, field, slug, owner) do
    Sanbase.Cache.get_or_store(
      {{__MODULE__, metric, field, slug, owner}, @cache_ttl_seconds},
      fn ->
        with {:ok, values} <- fetch(metric, field, slug, owner),
             do: {:ok, values |> Enum.reject(&(&1 in [nil, ""])) |> Enum.uniq() |> Enum.sort()}
      end
    )
  end

  defp fetch(metric, "owner", slug, _owner),
    do: Exchanges.owners_by_slug_and_metric(metric, slug)

  defp fetch(metric, "label", slug, owner),
    do: Exchanges.labels_by_slug_metric_and_owner(metric, slug, owner)

  # Depending on the metric, the values come as strings or as rows with one string
  defp fetch(metric, "label_fqn", slug, _owner) do
    result =
      if slug,
        do: Metric.available_label_fqns(metric, %{slug: slug}),
        else: Metric.available_label_fqns(metric)

    with {:ok, values} <- result, do: {:ok, List.flatten(values)}
  end
end

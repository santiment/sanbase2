defmodule Sanbase.MCP2.Query.Names do
  @moduledoc """
  Looks up the names in the arguments of the data tools: metrics, aggregations, watchlists,
  market segments and ecosystems. An unknown one is an error with the closest known names.
  """

  alias Sanbase.MCP2.Catalog.EntityLists
  alias Sanbase.MCP2.Catalog.MetricIndex
  alias Sanbase.MCP2.Error
  alias Sanbase.Metric
  alias Sanbase.UserList

  @aggregations ~w(sum avg last first min max count median)a

  def aggregations(), do: @aggregations

  @doc "The entry of a metric, from the visible entries by name."
  @spec find_metric(String.t() | nil, %{String.t() => MetricIndex.entry()}) ::
          {:ok, MetricIndex.entry()} | {:error, Error.t()}
  def find_metric(nil, _by_name), do: invalid("metric is required.")

  def find_metric(metric, by_name) do
    name = canonical_metric(metric, Map.keys(by_name))

    with :error <- Map.fetch(by_name, name) do
      hint =
        case Error.closest(name, Map.keys(by_name)) do
          [] -> "Find the name with search_metrics."
          closest -> "Did you mean: #{Enum.join(closest, ", ")}?"
        end

      {:error, Error.permanent(:unknown_metric, "#{inspect(metric)} is not a metric.", [hint])}
    end
  end

  @doc """
  The name as the catalog spells it, the given one when it is not known. Case is ignored, but
  some names have capital letters: `holders_distribution_100k_to_1M`.
  """
  @spec canonical_metric(String.t(), [String.t()]) :: String.t()
  def canonical_metric(metric, known) do
    name = String.trim(metric)
    downcased = String.downcase(name)

    if name in known,
      do: name,
      else: Enum.find(known, name, &(String.downcase(&1) == downcased))
  end

  @doc "The aggregation with this name, the default one of the metric for nil."
  @spec aggregation(MetricIndex.entry(), String.t() | nil) :: {:ok, atom()} | {:error, Error.t()}
  def aggregation(entry, nil), do: {:ok, default_aggregation(entry.metric)}

  def aggregation(entry, aggregation) do
    valid = valid_aggregations(entry.metric)

    case Enum.find(valid, &(to_string(&1) == aggregation)) do
      nil ->
        invalid("#{entry.metric} has no aggregation #{inspect(aggregation)}.", [
          "Valid: #{Enum.join(valid, ", ")}"
        ])

      aggregation ->
        {:ok, aggregation}
    end
  end

  @doc "How the values in a bucket are combined when the caller does not choose."
  @spec default_aggregation(String.t()) :: atom()
  # The metadata says sum, the query returns the balance at the end of the bucket
  def default_aggregation("historical_balance"), do: :last

  def default_aggregation(metric) do
    {:ok, metadata} = Metric.metadata(metric)
    metadata.default_aggregation
  end

  @doc "The aggregations a caller can choose from."
  @spec valid_aggregations(String.t()) :: [atom()]
  def valid_aggregations("historical_balance" = metric), do: [default_aggregation(metric)]

  def valid_aggregations(metric) do
    Metric.Helper.aggregations_per_metric()
    |> Map.get(metric, [])
    |> Enum.filter(&(&1 in @aggregations))
  end

  @spec watchlist_slugs(String.t(), pos_integer()) :: {:ok, [String.t()]} | {:error, Error.t()}
  def watchlist_slugs(watchlist, user_id) do
    # An id too big for the database would be an exception
    reference =
      if String.match?(watchlist, ~r/^\d{1,9}$/),
        do: {:watchlist_id, String.to_integer(watchlist)},
        else: {:watchlist_slug, watchlist}

    with {:ok, watchlist} <- UserList.fetch_accessible(reference, user_id),
         {:ok, slugs} <- UserList.get_slugs(watchlist) do
      {:ok, slugs}
    else
      _ ->
        {:error,
         Error.permanent(
           :unknown_selector_value,
           "the watchlist #{inspect(watchlist)} does not exist or is private.",
           ["List the watchlists with search_assets."]
         )}
    end
  end

  @doc "The names as the catalog spells them, case is ignored."
  @spec known_names([String.t()], :segments | :ecosystems, String.t()) ::
          {:ok, [String.t()]} | {:error, Error.t()}
  def known_names(names, field, title) do
    known = for {name, _count} <- EntityLists.counts(field), do: name
    by_downcase = Map.new(known, &{String.downcase(&1), &1})

    Enum.reduce_while(names, {:ok, []}, fn name, {:ok, acc} ->
      case Map.fetch(by_downcase, name |> String.trim() |> String.downcase()) do
        {:ok, known_name} ->
          {:cont, {:ok, acc ++ [known_name]}}

        :error ->
          hint =
            case Error.closest(name, known) do
              [] -> "List them with search_assets."
              closest -> "Did you mean: #{Enum.join(closest, ", ")}?"
            end

          message = "#{inspect(name)} is not a known #{title}."
          {:halt, {:error, Error.permanent(:unknown_selector_value, message, [hint])}}
      end
    end)
  end

  defp invalid(message, hints \\ []),
    do: {:error, Error.permanent(:invalid_argument, message, hints)}
end

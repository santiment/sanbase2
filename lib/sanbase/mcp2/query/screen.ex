defmodule Sanbase.MCP2.Query.Screen do
  @moduledoc """
  Filters assets by measures and ranks those that match.

  The filters see the whole universe and only their survivors are ranked. Ranking first and
  filtering the top would lose the assets that match further down. An asset without a value
  does not pass a filter and is not ranked.
  """

  alias Sanbase.MCP2.Error
  alias Sanbase.MCP2.Query.Measure

  # Measures fetched asset by asset are slow
  @max_per_asset 50

  @type condition :: %{
          measure: Measure.t(),
          operator: String.t(),
          threshold: number(),
          threshold_max: number() | nil
        }

  @type column :: %{
          values: %{String.t() => number() | nil},
          eligible: non_neg_integer(),
          failed: non_neg_integer(),
          error?: boolean()
        }

  @type result :: %{
          matched: non_neg_integer(),
          # The slugs that have a value of the sort measure, in order
          ranked: [String.t()],
          columns: %{Measure.t() => column()}
        }

  @spec run([String.t()], %{Measure.t() => Measure.windows()}, map()) ::
          {:ok, result()} | {:error, Error.t()}
  def run(slugs, windows, %{filters: filters, combinator: combinator} = spec) do
    with {:ok, matched, columns} <- filter(slugs, filters, combinator, windows),
         {:ok, columns} <- load([spec.sort], matched, windows, columns) do
      ranked = rank(matched, columns[spec.sort].values, spec.direction)
      page = Enum.slice(ranked, spec.offset, spec.limit)

      {:ok,
       %{
         matched: length(matched),
         ranked: ranked,
         columns: load_extra(spec.columns, page, windows, columns)
       }}
    end
  end

  # With "and" the slow measures are fetched only for what the fast ones leave
  defp filter(slugs, filters, "and", windows) do
    {slow, fast} = Enum.split_with(filters, &(&1.measure.route == :per_asset))

    with {:ok, slugs, columns} <- filter_all(slugs, fast, windows, %{}),
         do: filter_all(slugs, slow, windows, columns)
  end

  defp filter(slugs, filters, "or", windows) do
    with {:ok, columns} <- load(Enum.map(filters, & &1.measure), slugs, windows, %{}) do
      matched =
        if filters == [],
          do: slugs,
          else: Enum.filter(slugs, fn slug -> Enum.any?(filters, &passes?(&1, slug, columns)) end)

      {:ok, matched, columns}
    end
  end

  defp filter_all(slugs, filters, windows, columns) do
    with {:ok, columns} <- load(Enum.map(filters, & &1.measure), slugs, windows, columns) do
      matched =
        Enum.filter(slugs, fn slug -> Enum.all?(filters, &passes?(&1, slug, columns)) end)

      {:ok, matched, columns}
    end
  end

  defp passes?(%{threshold: threshold, threshold_max: max} = filter, slug, columns) do
    value = columns[filter.measure].values[slug]

    is_number(value) and
      case filter.operator do
        "greater_than" -> value > threshold
        "less_than" -> value < threshold
        "between" -> value >= threshold and value <= max
        "outside" -> value < threshold or value > max
      end
  end

  defp rank(slugs, values, direction) do
    # Equal values are ordered by slug, so that the pages do not overlap
    slugs
    |> Enum.filter(&is_number(values[&1]))
    |> Enum.sort()
    |> Enum.sort_by(&values[&1], direction)
  end

  # A measure is loaded once. The survivors of a filter already have its values.
  defp load(measures, slugs, windows, columns) do
    measures = Enum.uniq(measures) -- Map.keys(columns)
    slow = Enum.find(measures, &(&1.route == :per_asset))

    if slow && length(slugs) > @max_per_asset do
      {:error,
       Error.permanent(
         :over_budget,
         "#{slow.entry.metric} can be compared for at most #{@max_per_asset} assets, " <>
           "#{length(slugs)} are left.",
         [
           "Narrow the universe, or add a filter on another metric with filters_combinator \"and\"."
         ]
       )}
    else
      results = values(measures, slugs, windows)

      case Enum.find(results, &match?({_, {:error, _}}, &1)) do
        nil ->
          {:ok, results |> Map.new(&column(&1, slugs)) |> Map.merge(columns)}

        {measure, _} ->
          {:error,
           Error.transient(
             :upstream_error,
             "could not load #{measure.entry.metric} for #{length(slugs)} assets.",
             ["Retry, or use a shorter window or a narrower universe."]
           )}
      end
    end
  end

  # The assets are already ranked, so a missing column does not change the answer
  defp load_extra(measures, page, windows, columns) do
    (Enum.uniq(measures) -- Map.keys(columns))
    |> values(page, windows)
    |> Map.new(&column(&1, page))
    |> Map.merge(columns)
  end

  defp values(measures, slugs, windows) do
    results =
      Sanbase.Parallel.map(measures, &Measure.values(&1, windows[&1], slugs),
        ordered: true,
        max_concurrency: 4,
        timeout: 90_000,
        on_timeout: :kill_task,
        request_context: Sanbase.RequestContext.current()
      )

    Enum.zip_with(measures, results, fn
      measure, {:ok, _, _} = result -> {measure, result}
      measure, error -> {measure, {:error, error}}
    end)
  end

  defp column({measure, {:ok, values, failed}}, slugs),
    do: {measure, %{values: values, eligible: length(slugs), failed: failed, error?: false}}

  defp column({measure, {:error, _}}, slugs),
    do: {measure, %{values: %{}, eligible: length(slugs), failed: 0, error?: true}}
end

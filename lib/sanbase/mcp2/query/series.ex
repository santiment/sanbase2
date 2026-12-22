defmodule Sanbase.MCP2.Query.Series do
  @moduledoc """
  Turns the `series` argument of the data tools into the series to fetch.

  An entry is `%{metric, selector, aggregation, id}`. Its selector uses the public names
  (`asset`, `watchlist`), `query` is what `Sanbase.Metric` takes. A selector with several
  assets becomes one series per asset.

  Everything that is wrong with the arguments is an error of the whole call: the caller has
  to fix it, and an answer without the wrong series would look complete.
  """

  alias Sanbase.MCP2.AssetResolver
  alias Sanbase.MCP2.Catalog.AssetIndex
  alias Sanbase.MCP2.Catalog.EntityLists
  alias Sanbase.MCP2.Catalog.MetricIndex
  alias Sanbase.MCP2.Error
  alias Sanbase.Metric
  alias Sanbase.UserList

  @max_series 50
  # The order in which a selector is printed
  @fields ~w(asset text source address contract_address ecosystem owner label label_fqn holders_count blockchain)a
  # Fields that say on which assets the series is. Only one of them can be used.
  @asset_fields ~w(asset assets watchlist market_segments)a
  @aggregations ~w(sum avg last first min max count median)a

  @enforce_keys [:id, :metric, :entry, :selector, :query, :aggregation]
  defstruct [:id, :metric, :entry, :selector, :query, :aggregation, :intraday, filters: []]

  @type t :: %__MODULE__{
          id: String.t(),
          metric: String.t(),
          entry: MetricIndex.entry(),
          selector: map(),
          query: map(),
          aggregation: atom(),
          filters: Keyword.t(),
          # The entry of the same metric with smaller intervals
          intraday: MetricIndex.entry() | nil
        }

  def max_series(), do: @max_series
  def aggregations(), do: @aggregations

  @doc "The series in the order they were given, and the notes about resolved names."
  @spec expand([map()], [MetricIndex.entry()], pos_integer()) ::
          {:ok, [t()], [String.t()]} | {:error, Error.t()}
  def expand([], _entries, _user_id), do: invalid("series must have at least one entry.")

  def expand(specs, entries, user_id) do
    by_name = Map.new(entries, &{&1.metric, &1})

    with {:ok, expanded, notes} <- expand_all(specs, by_name, user_id),
         :ok <- validate_count(expanded),
         {:ok, series} <- put_ids(expanded) do
      {:ok, series, Enum.uniq(notes)}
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

  @doc """
  The selector as it is printed.

  ## Examples

      iex> Sanbase.MCP2.Query.Series.format_selector(%{owner: "binance", asset: "ethereum"})
      "asset=ethereum;owner=binance"
  """
  @spec format_selector(map()) :: String.t()
  def format_selector(selector) do
    for field <- @fields, Map.has_key?(selector, field) do
      "#{field}=#{selector[field]}"
    end
    |> Enum.join(";")
  end

  defp expand_all(specs, by_name, user_id) do
    specs
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, [], []}, fn {spec, position}, {:ok, expanded, notes} ->
      case expand_spec(clean(spec), by_name, user_id) do
        {:ok, new, new_notes} ->
          {:cont, {:ok, expanded ++ new, notes ++ new_notes}}

        {:error, error} ->
          {:halt, {:error, %{error | message: "series[#{position}]: #{error.message}"}}}
      end
    end)
  end

  # A client can send every field of the schema, the unused ones as null or empty
  defp clean(spec) do
    spec = reject_empty(spec)
    Map.put(spec, :selector, reject_empty(spec[:selector] || %{}))
  end

  defp reject_empty(map), do: Map.reject(map, fn {_key, value} -> value in [nil, "", []] end)

  defp expand_spec(spec, by_name, user_id) do
    with {:ok, entry} <- find_metric(spec[:metric], by_name),
         {:ok, aggregation} <- aggregation(entry, spec[:aggregation]),
         selector = contract_to_asset(spec.selector, entry),
         :ok <- validate_fields(selector, entry),
         :ok <- validate_required(selector, entry),
         {:ok, selectors, notes} <- expand_selector(selector, entry, user_id) do
      series =
        for selector <- selectors do
          %__MODULE__{
            id: nil,
            metric: entry.metric,
            entry: entry,
            selector: selector,
            query: query(selector, entry),
            filters:
              selector |> Map.take([:owner, :label, :label_fqn, :blockchain]) |> Keyword.new(),
            aggregation: aggregation,
            intraday: intraday(entry, by_name)
          }
        end

      {:ok, Enum.map(series, &{spec[:id], length(series), &1}), notes}
    end
  end

  # Metrics

  defp find_metric(nil, _by_name), do: invalid("metric is required.")

  defp find_metric(metric, by_name) do
    name = metric |> String.trim() |> String.downcase()

    with :error <- Map.fetch(by_name, name) do
      hint =
        case Error.closest(name, Map.keys(by_name)) do
          [] -> "Find the name with search_metrics."
          closest -> "Did you mean: #{Enum.join(closest, ", ")}?"
        end

      {:error, Error.permanent(:unknown_metric, "#{inspect(metric)} is not a metric.", [hint])}
    end
  end

  # mvrv_usd_30d -> mvrv_usd_intraday_30d, active_deposits -> active_deposits_5m
  defp intraday(%{intraday?: true}, _by_name), do: nil

  defp intraday(%{metric: metric}, by_name) do
    [
      metric <> "_intraday",
      String.replace(metric, ~r/_(\d+[dy])$/, "_intraday_\\1"),
      metric <> "_5m"
    ]
    |> Enum.find_value(fn name ->
      with %{intraday?: true} = entry <- by_name[name], do: entry, else: (_ -> nil)
    end)
  end

  defp aggregation(entry, nil), do: {:ok, default_aggregation(entry.metric)}

  defp aggregation(entry, aggregation) do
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

  # Selectors

  # Metrics selected by a contract take it as it is. For all others it names the asset.
  defp contract_to_asset(%{contract_address: contract} = selector, entry)
       when not is_map_key(selector, :asset) do
    if :contract_address in entry.selectors,
      do: selector,
      else: selector |> Map.delete(:contract_address) |> Map.put(:asset, contract)
  end

  defp contract_to_asset(selector, _entry), do: selector

  defp validate_fields(selector, entry) do
    given = Map.keys(selector)
    accepted = accepted_fields(entry)

    cond do
      given == [] ->
        invalid("selector is empty.", [accepts(entry, accepted)])

      (unknown = given -- accepted) != [] ->
        invalid("#{entry.metric} does not accept #{Enum.join(unknown, ", ")}.", [
          accepts(entry, accepted)
        ])

      match?([_, _ | _], exclusive(given, entry)) ->
        invalid("use only one of #{Enum.join(exclusive(given, entry), ", ")} in a selector.")

      true ->
        :ok
    end
  end

  defp exclusive(given, entry) do
    # Metrics computed per ecosystem have no asset, for others it is a list of assets
    fields = @asset_fields ++ [:text] ++ if(native_ecosystem?(entry), do: [], else: [:ecosystem])
    Enum.filter(fields, &(&1 in given))
  end

  defp accepted_fields(entry) do
    Enum.flat_map(selectors(entry), fn
      :slug -> [:ecosystem | @asset_fields]
      :text -> if text_metric?(entry.metric), do: [:text], else: []
      :blockchain_address -> [:address]
      :label_fqns -> [:label_fqn]
      field when field in @fields and field != :address -> [field]
      _ -> []
    end)
    |> Enum.uniq()
  end

  # A few metrics have no selectors in the registry, they are all about assets
  defp selectors(%{selectors: []}), do: [:slug]
  defp selectors(entry), do: Enum.uniq(entry.selectors ++ List.flatten(entry.required_selectors))

  # The registry lists text also for metrics that only have the values of assets
  defp text_metric?(metric), do: metric in Sanbase.SocialData.MetricAdapter.available_metrics()

  defp native_ecosystem?(entry), do: :ecosystem in entry.selectors

  defp accepts(entry, accepted),
    do: "#{entry.metric} accepts: #{Enum.join(accepted, ", ")}"

  defp validate_required(selector, entry) do
    missing =
      Enum.reject(entry.required_selectors, fn alternatives ->
        Enum.any?(alternatives, &given?(&1, selector))
      end)

    # Without the asset the backends mix the values of all assets
    needs_asset? =
      missing == [] and :slug in selectors(entry) and not given?(:slug, selector) and
        not Map.has_key?(selector, :text)

    cond do
      needs_asset? -> required(entry, "asset")
      missing == [] -> :ok
      true -> required(entry, Enum.map_join(missing, " and ", &alternatives/1))
    end
  end

  defp given?(:slug, selector),
    do: Enum.any?([:ecosystem | @asset_fields], &is_map_key(selector, &1))

  defp given?(:blockchain_address, selector), do: is_map_key(selector, :address)
  defp given?(:label_fqns, selector), do: is_map_key(selector, :label_fqn)
  defp given?(field, selector), do: is_map_key(selector, field)

  defp alternatives(fields) do
    fields
    |> Enum.map(fn
      :slug -> "asset"
      :blockchain_address -> "address"
      :label_fqns -> "label_fqn"
      field -> to_string(field)
    end)
    |> Enum.uniq()
    |> Enum.join("|")
  end

  defp required(entry, fields) do
    {:error,
     Error.permanent(:selector_required, "#{entry.metric} needs #{fields} in the selector.", [
       if(fields =~ ~r/owner|label/,
         do: "List the valid values with describe_metrics and complete_selector.",
         else: "Example: {\"asset\": \"bitcoin\"}"
       )
     ])}
  end

  # One selector per asset

  defp expand_selector(%{asset: asset} = selector, _entry, _user_id) do
    with {:ok, slug, note} <- AssetResolver.resolve(asset),
         do: {:ok, [%{selector | asset: slug}], List.wrap(note)}
  end

  defp expand_selector(%{assets: assets} = selector, _entry, _user_id) do
    with {:ok, slugs, notes} <- AssetResolver.resolve_all(assets),
         do: per_asset(selector, :assets, slugs, notes)
  end

  defp expand_selector(%{watchlist: watchlist} = selector, _entry, user_id) do
    with {:ok, slugs} <- watchlist_slugs(watchlist, user_id),
         do: per_asset(selector, :watchlist, slugs, [])
  end

  defp expand_selector(%{market_segments: segments} = selector, _entry, _user_id) do
    with {:ok, segments} <- known_names(segments, :segments, "market segment") do
      slugs = for asset <- AssetIndex.assets(), segments -- asset.segments == [], do: asset.slug
      per_asset(selector, :market_segments, slugs, [])
    end
  end

  defp expand_selector(%{ecosystem: ecosystem} = selector, entry, _user_id) do
    with {:ok, [ecosystem]} <- known_names([ecosystem], :ecosystems, "ecosystem") do
      if native_ecosystem?(entry) do
        {:ok, [%{selector | ecosystem: ecosystem}], []}
      else
        slugs = for asset <- AssetIndex.assets(), ecosystem in asset.ecosystems, do: asset.slug
        per_asset(selector, :ecosystem, slugs, [])
      end
    end
  end

  defp expand_selector(selector, _entry, _user_id), do: {:ok, [selector], []}

  defp per_asset(selector, field, [], _notes),
    do: invalid("#{field} #{inspect(selector[field])} has no assets.")

  defp per_asset(selector, field, slugs, notes) do
    selector = Map.delete(selector, field)
    {:ok, Enum.map(slugs, &Map.put(selector, :asset, &1)), notes}
  end

  defp watchlist_slugs(watchlist, user_id) do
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

  defp known_names(names, field, title) do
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

  # What Sanbase.Metric takes

  defp query(selector, entry) do
    selector
    |> Map.take([:text, :source, :contract_address, :holders_count])
    |> put_if(:slug, selector[:asset])
    |> put_if(:ecosystem, if(native_ecosystem?(entry), do: selector[:ecosystem]))
    |> put_if(:blockchain_address, selector[:address] && %{address: selector.address})
  end

  defp put_if(map, _key, nil), do: map
  defp put_if(map, key, value), do: Map.put(map, key, value)

  # Count and ids

  defp validate_count(expanded) when length(expanded) <= @max_series, do: :ok

  defp validate_count(expanded) do
    {:error,
     Error.permanent(
       :over_budget,
       "the selectors expand to #{length(expanded)} series, the maximum is #{@max_series}.",
       ["Use assets with the ones you need, or split the call."]
     )}
  end

  defp put_ids(expanded) do
    {with_ids, _} =
      Enum.map_reduce(Enum.with_index(expanded, 1), %{}, fn {{id, size, series}, position},
                                                            seen ->
        nth = Map.get(seen, id, 0) + 1

        full_id =
          cond do
            is_nil(id) -> "s#{position}"
            size == 1 -> id
            true -> "#{id}_#{nth}"
          end

        {%{series | id: full_id}, Map.put(seen, id, nth)}
      end)

    ids = Enum.map(with_ids, & &1.id)

    cond do
      bad = Enum.find(ids, &(&1 == "time" or not String.match?(&1, ~r/^[A-Za-z0-9_.-]{1,64}$/))) ->
        invalid("the series id #{inspect(bad)} is not valid.", [
          "Use letters, digits, _, - and . but not \"time\"."
        ])

      ids != Enum.uniq(ids) ->
        invalid("the series ids must be unique, repeated: #{hd(ids -- Enum.uniq(ids))}.")

      true ->
        {:ok, with_ids}
    end
  end

  defp invalid(message, hints \\ []),
    do: {:error, Error.permanent(:invalid_argument, message, hints)}
end

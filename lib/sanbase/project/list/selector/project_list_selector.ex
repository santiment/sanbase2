defmodule Sanbase.Project.ListSelector do
  @moduledoc ~s"""
  Module that resolved a selector object to a list of projects.


  """
  alias Sanbase.Project
  alias Sanbase.Utils.ListSelector.Transform

  # TODO: Rework. Cycle detection stores state in the process dictionary, so the caller
  # must resolve each watchlist in its own process or call clear_detect_cycles/0 between.
  @cycle_detection_key :__get_base_projects__
  def clear_detect_cycles(), do: Process.delete(@cycle_detection_key)

  defdelegate valid_selector?(args), to: __MODULE__.Validator

  @doc ~s"""
  The watchlists in the base projects of the selector, as `{:watchlist_id, id}` or
  `{:watchlist_slug, slug}`. If any of them is private, the result depends on the
  user it is resolved for, as private watchlists are accessible only by their owner.
  """
  @spec watchlist_base_projects(map()) :: [Sanbase.UserList.watchlist_reference()]
  def watchlist_base_projects(args) do
    args
    |> get_in([:selector, :base_projects])
    |> Sanbase.WatchlistFunction.base_projects_references()
  end

  @doc ~s"""
  Return a list of projects described by the selector object.

  See `args_to_opts/2` for description of the argument format.
  """
  def projects(args, opts \\ []) do
    with {:ok, opts} <- args_to_opts(args, opts) do
      projects = Project.List.projects(opts)

      {:ok,
       %{
         projects: projects,
         total_projects_count: total_projects_count(projects, opts),
         has_pagination?: Keyword.get(opts, :has_pagination?),
         all_included_slugs: Keyword.get(opts, :included_slugs)
       }}
    end
  end

  @doc ~s"""
  Return a list of slugs described by the selector object.

  See `args_to_opts/2` for description of the argument format.
  """
  def slugs(args, opts \\ []) do
    with {:ok, opts} <- args_to_opts(args, opts) do
      slugs = Project.List.projects_slugs(opts)

      {:ok,
       %{
         slugs: slugs,
         total_projects_count: total_projects_count(slugs, opts)
       }}
    end
  end

  @doc ~s"""
  Transform a selector to a keyword list that can be passed to the functions
  in the `Project.List` module to apply filtering/ordering/pagination.

  The argument is a map in the following format:
  %{
    selector: %{
      filters: [
        %{
          metric: "daily_active_addresses",
          from: ~U[2020-04-22 00:00:00Z],
          to: ~U[2020-04-29 00:00:00Z],
          aggregation: :avg,
          operator: :greater_than,
          threshold: 10
        }
      ],
      order_by: %{
        metric: "circulation",
        from: ~U[2020-04-25 00:00:00Z],
        to: ~U[2020-04-29 00:00:00Z],
        aggregation: :last
        direction: :desc
      },
      pagination: %{page: 1, page_size: 10}
    }
  }

  ## Options
    - user_id: the id of the user the selector is resolved for. A watchlist in the
      base_projects is resolved only if it is public or owned by this user. When not
      provided, only public watchlists are resolved.
  """
  def args_to_opts(args, opts \\ []) do
    user_id = Keyword.get(opts, :user_id)

    with {:ok, args} <- atomize_args(args),
         {:ok, transformed} <- transform_args(args) do
      build_opts(args, transformed, user_id)
    end
  end

  # Only keys that exist as atoms are accepted, so an unknown key is a user error
  defp atomize_args(args) do
    {:ok, Sanbase.Utils.Map.atomize_keys(args)}
  rescue
    ArgumentError -> {:error, "Invalid selector: it contains an unsupported key"}
  end

  # The transform functions raise `ArgumentError` on malformed input (an interval
  # like `1d'`, a `direction` that is not a known atom), which is a user error.
  defp transform_args(args) do
    {:ok,
     %{
       filters: Transform.args_to_filters(args),
       base_projects_selector: Transform.args_to_base_projects(args),
       order_by: Transform.args_to_order_by(args),
       pagination: Transform.args_to_pagination(args),
       filters_combinator: Transform.args_to_filters_combinator(args)
     }}
  rescue
    e in ArgumentError -> {:error, "Invalid selector: #{Exception.message(e)}"}
  end

  defp build_opts(args, transformed, user_id) do
    %{
      filters: filters,
      base_projects_selector: base_projects_selector,
      order_by: order_by,
      pagination: pagination,
      filters_combinator: filters_combinator
    } = transformed

    include_hidden = Map.get(args, :include_hidden, false)

    with {:ok, base_slugs} <- base_slugs(base_projects_selector, user_id),
         {:ok, included_slugs} <- included_slugs_by_filters(filters, filters_combinator),
         included_slugs = intersect_with_base_slugs(included_slugs, base_slugs),
         included_slugs = remove_hidden_slugs(included_slugs),
         {:ok, ordered_slugs} <- ordered_slugs_by_order_by(order_by, included_slugs) do
      opts = [
        has_selector?: not is_nil(args[:selector]),
        has_order?: not is_nil(order_by),
        has_pagination?: not is_nil(pagination),
        pagination: pagination,
        min_volume: Map.get(args, :min_volume),
        included_slugs: included_slugs,
        ordered_slugs: ordered_slugs,
        include_hidden: include_hidden
      ]

      {:ok, opts}
    end
  end

  # Private functions

  defp intersect_with_base_slugs(slugs, :all), do: slugs
  defp intersect_with_base_slugs(:all, base_slugs), do: base_slugs

  defp intersect_with_base_slugs(slugs, base_slugs) do
    MapSet.intersection(MapSet.new(slugs), MapSet.new(base_slugs))
    |> Enum.to_list()
  end

  defp remove_hidden_slugs(slugs) when is_list(slugs) do
    {:ok, hidden_slugs} =
      Sanbase.Cache.get_or_store(:hidden_projects_slugs_list, fn ->
        {:ok, Project.List.hidden_projects_slugs()}
      end)

    # &Kernel.--/2 removes the first occurrence only, so uniq first or duplicates remain.
    Enum.uniq(slugs) -- hidden_slugs
  end

  defp remove_hidden_slugs(slugs), do: slugs

  defp total_projects_count(list, opts) do
    with true <- Keyword.get(opts, :has_pagination?),
         slugs when is_list(slugs) <- Keyword.get(opts, :included_slugs) do
      length(slugs)
    else
      :all -> Project.List.projects_count()
      :erc20 -> Project.List.erc20_projects_count()
      _ -> length(list)
    end
  end

  defp watchlist_args_to_str(%{watchlist_id: id}), do: "watchlist with id #{id}"
  defp watchlist_args_to_str(%{watchlist_slug: slug}), do: "watchlist with slug #{slug}"

  # TODO: use an ETS table instead of the process dictionary and check whether a seen
  # watchlist has been resolved - that would fix one process resolving many watchlists.
  #
  # The process dictionary gives false positives when several watchlists are resolved in one
  # process, so `args_seen_so_far` is a list rather than a set and tolerates some
  # repetitions. A real cycle is still detected whatever the threshold is.
  defp detect_cycles!(args) do
    case Process.get(@cycle_detection_key) do
      nil ->
        Process.put(@cycle_detection_key, %{
          iterations_left: 20,
          args_seen_so_far: [args],
          original_args: args
        })

      %{iterations_left: 0, original_args: original_args} ->
        raise(
          "The base projects nesting of a #{watchlist_args_to_str(original_args)} is too deep."
        )

      %{
        iterations_left: iterations_left,
        args_seen_so_far: args_seen_so_far,
        original_args: original_args
      } ->
        if Enum.count(args_seen_so_far, fn x -> x == args end) > 5 do
          watchlists_seen =
            Enum.map([args | args_seen_so_far], &Map.take(&1, [:watchlist_id, :watchlist_slug]))

          raise("""
          There is probably a cycle in the base_projects of #{watchlist_args_to_str(original_args)}."
          The watchlists seen so far: #{inspect(watchlists_seen)}
          """)
        else
          Process.put(@cycle_detection_key, %{
            iterations_left: iterations_left - 1,
            args_seen_so_far: [args | args_seen_so_far],
            original_args: original_args
          })
        end
    end
  end

  defp base_slugs(:all, _user_id), do: {:ok, :all}

  defp base_slugs(args_list, user_id) when is_list(args_list) do
    Enum.reduce_while(args_list, {:ok, []}, fn args, {:ok, acc} ->
      case get_base_slugs(args, user_id) do
        {:ok, slugs} -> {:cont, {:ok, slugs ++ acc}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp get_base_slugs(%{watchlist_id: id} = map, user_id),
    do: watchlist_base_slugs(map, {:watchlist_id, id}, user_id)

  defp get_base_slugs(%{watchlist_slug: slug} = map, user_id),
    do: watchlist_base_slugs(map, {:watchlist_slug, slug}, user_id)

  defp get_base_slugs(%{slugs: slugs}, _user_id) when is_list(slugs) do
    {:ok, slugs}
  end

  defp get_base_slugs(data, _user_id) do
    {:error, "The base slugs argument is invalid: #{inspect(data)}."}
  end

  defp watchlist_base_slugs(map, reference, user_id) do
    detect_cycles!(map)

    with {:ok, watchlist} <- Sanbase.UserList.fetch_accessible(reference, user_id),
         do: Sanbase.UserList.get_slugs(watchlist)
  end

  defp included_slugs_by_filters([], _filters_combinator), do: {:ok, :all}
  defp included_slugs_by_filters([%{name: "erc20"}], _filters_combinator), do: {:ok, :erc20}

  defp included_slugs_by_filters(filters, filters_combinator) when is_list(filters) do
    # `on_timeout: :kill_task` turns a slow filter into an `{:exit, :timeout}` element
    # instead of exiting the caller, which the default was doing to the alerts evaluator.
    result =
      filters
      |> Sanbase.Parallel.map(
        fn filter ->
          cache_key = {__MODULE__, :included_slugs_by_filter, filter} |> Sanbase.Cache.hash()
          fun = fn -> slugs_by_filter(filter) end

          case Sanbase.Cache.get_or_store(cache_key, fun) do
            {:ok, slugs} -> MapSet.new(slugs)
            {:error, error} -> {:error, error}
          end
        end,
        timeout: 60_000,
        ordered: false,
        max_concurrency: 3,
        on_timeout: :kill_task
      )

    error =
      Enum.find(result, fn
        {:error, _} -> true
        {:exit, _} -> true
        _ -> false
      end)

    case error do
      nil ->
        slugs =
          result
          |> Sanbase.Utils.Transform.combine_mapsets(combinator: filters_combinator)
          |> Enum.to_list()

        {:ok, slugs}

      {:error, error} ->
        {:error, error}

      {:exit, reason} ->
        {:error,
         "One of the filters timed out or exited while being evaluated: #{inspect(reason)}"}
    end
  end

  defp slugs_by_filter(%{name: "market_segments", args: %{market_segments: _} = args}) do
    combinator = Map.get(args, :market_segments_combinator, "and")

    projects =
      case combinator do
        "and" -> Project.List.by_market_segment_all_of(args.market_segments)
        "or" -> Project.List.by_market_segment_any_of(args.market_segments)
      end

    slugs = Enum.map(projects, & &1.slug)
    {:ok, slugs}
  end

  defp slugs_by_filter(%{name: "metric", args: %{} = args} = filter),
    do: metric_slugs_by_filter(args, filter)

  defp slugs_by_filter(%{metric: _} = filter), do: metric_slugs_by_filter(filter, filter)

  defp slugs_by_filter(%{name: "traded_on_exchanges", args: args}) do
    combinator = Map.get(args, :exchanges_combinator, "and")

    case combinator do
      "and" ->
        Sanbase.Market.slugs_by_exchange_all_of(args[:exchanges])

      "or" ->
        Sanbase.Market.slugs_by_exchange_any_of(args[:exchanges])
    end
  end

  # A filter whose dynamic datetimes could not be resolved
  defp slugs_by_filter({:error, error}), do: {:error, error}

  defp slugs_by_filter(filter), do: unsupported_filter_error(filter)

  @metric_filter_fields [:metric, :from, :to, :operator, :threshold, :aggregation]
  defp metric_slugs_by_filter(args, filter) do
    args = Sanbase.Utils.ListSelector.Transform.maybe_shift_to_datetime(args)

    if Enum.all?(@metric_filter_fields, &Map.has_key?(args, &1)) do
      Sanbase.Metric.slugs_by_filter(
        args.metric,
        args.from,
        args.to,
        args.operator,
        args.threshold,
        aggregation: args.aggregation
      )
    else
      unsupported_filter_error(filter)
    end
  end

  defp unsupported_filter_error(filter) do
    {:error, "The :project filter #{inspect(filter)} is not supported or has mistyped fields."}
  end

  defp ordered_slugs_by_order_by(nil, slugs), do: {:ok, slugs}

  defp ordered_slugs_by_order_by(
         %{metric: metric, from: from, to: to, direction: direction} = order_by,
         slugs
       )
       when is_binary(metric) do
    opts = [aggregation: Map.get(order_by, :aggregation)]

    with {:ok, ordered_slugs} <- Sanbase.Metric.slugs_order(metric, from, to, direction, opts) do
      case slugs do
        :all ->
          {:ok, ordered_slugs}

        :erc20 ->
          slugs_mapset = Project.List.erc20_projects_slugs() |> MapSet.new()
          slugs = Enum.filter(ordered_slugs, &(&1 in slugs_mapset))
          {:ok, slugs}

        ^slugs when is_list(slugs) ->
          slugs_mapset = slugs |> MapSet.new()
          slugs = Enum.filter(ordered_slugs, &(&1 in slugs_mapset))
          {:ok, slugs}
      end
    end
  end

  defp ordered_slugs_by_order_by(order_by, _slugs) do
    {:error,
     "The orderBy #{inspect(order_by)} is not valid. It needs metric, from, to and direction."}
  end
end

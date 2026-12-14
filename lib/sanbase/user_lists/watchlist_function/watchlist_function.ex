defmodule Sanbase.WatchlistFunction do
  use Ecto.Type
  @derive Jason.Encoder
  defstruct name: "empty", args: []

  @type result :: %{
          optional(:projects) => list(),
          optional(:blockchain_addresses) => list(),
          optional(:total_projects_count) => non_neg_integer(),
          optional(:total_blockchain_addresses_count) => non_neg_integer(),
          optional(:has_pagination?) => boolean(),
          optional(:all_included_slugs) => list(String.t()),
          optional(:all_included_blockchain_addresses) => list(String.t())
        }

  alias Sanbase.Project
  alias Sanbase.BlockchainAddress

  @impl Ecto.Type
  def type, do: :map

  @doc ~s"""
  Get a function defined as a map (either with atom or string keys) and returns
  the WatchlistFunction struct. The validation can be done either by trying to
  evaluate the function or not. In order to not evaluate the
  `check_function_evaluates: false` option must be provided in opts. This is
  only desirable if we are not storing the watchlist
  """
  def new(%{} = function, opts \\ []) do
    with {:ok, %__MODULE__{} = fun} <- cast(function),
         true <- valid_function?(fun, opts) do
      fun
    end
  end

  @address_selector_fields ["filters", "filters_combinator"]
  def valid_function?(fun, opts \\ [])

  def valid_function?(%__MODULE__{name: "address_selector", args: args} = fun, opts) do
    args = Map.new(args, fn {k, v} -> {Sanbase.Utils.Inflect.underscore(k), v} end)

    with {selector, unsupported_keys} when map_size(unsupported_keys) == 0 <-
           Map.split(args, @address_selector_fields),
         true <- BlockchainAddress.ListSelector.valid_selector?(%{selector: selector}) do
      maybe_check_evaluates(fun, opts)
    else
      {_, %{} = unsupported_keys} when map_size(unsupported_keys) > 0 ->
        {:error,
         "Dynamic watchlist 'address_selector' has unsupported fields: #{inspect(Map.keys(unsupported_keys))}"}

      {:error, error} ->
        {:error, error}
    end
  end

  @project_selector_fields [
    "filters",
    "order_by",
    "pagination",
    "filters_combinator",
    "base_projects"
  ]
  def valid_function?(%__MODULE__{name: "selector", args: args} = fun, opts) do
    args = Enum.into(args, %{}, fn {k, v} -> {Sanbase.Utils.Inflect.underscore(k), v} end)

    with {selector, empty_map} when map_size(empty_map) == 0 <-
           Map.split(args, @project_selector_fields),
         true <- Project.ListSelector.valid_selector?(%{selector: selector}) do
      # returns `true` or `false` whether the function can be evaluated. This catches all
      # errors that can lead to the function being invalid.
      maybe_check_evaluates(fun, opts)
    else
      {%{}, %{} = unsupported_keys_map} when map_size(unsupported_keys_map) > 0 ->
        {:error,
         "Dynamic watchlist 'selector' has unsupported fields: #{inspect(Map.keys(unsupported_keys_map))}"}

      {:error, error} ->
        {:error, error}
    end
  end

  def valid_function?(%__MODULE__{name: "market_segment", args: args} = fun, opts) do
    market_segment = Map.get(args, "market_segment") || Map.fetch!(args, :market_segment)

    case is_binary(market_segment) do
      true -> maybe_check_evaluates(fun, opts)
      false -> {:error, "The market_segment argument must be a string."}
    end
  end

  def valid_function?(%__MODULE__{name: "market_segments", args: args} = fun, opts) do
    market_segment = Map.get(args, "market_segments") || Map.fetch!(args, :market_segments)

    case is_list(market_segment) and market_segment != [] do
      true -> maybe_check_evaluates(fun, opts)
      false -> {:error, "The market_segments argument must be a non-empty list."}
    end
  end

  def valid_function?(%__MODULE__{name: "ecosystems", args: args} = fun, opts) do
    ecosystems = Map.get(args, "ecosystems") || Map.fetch!(args, :ecosystems)

    case is_list(ecosystems) and ecosystems != [] do
      true -> maybe_check_evaluates(fun, opts)
      false -> {:error, "The ecosystems argument must be a non-empty list."}
    end
  end

  def valid_function?(%__MODULE__{name: name, args: args} = fun, opts)
      when name in ["top_all_projects", "top_erc20_projects"] do
    size = Map.get(args, "size") || Map.get(args, :size)
    rank_up_to = Map.get(args, "rank_up_to") || Map.get(args, :rank_up_to)

    ignored_projects = Map.get(args, "ignored_projects") || Map.get(args, :ignored_projects) || []

    cond do
      is_nil(size) and is_nil(rank_up_to) ->
        {:error, "Provide either the size or rank_up_to argument."}

      not is_nil(size) and not is_nil(rank_up_to) ->
        {:error, "Provide only size or rank_up_to argument"}

      is_integer(size) and size <= 0 ->
        {:error, "The size argument must be a positive integer."}

      is_integer(rank_up_to) and rank_up_to <= 0 ->
        {:error, "The rank up to argument must be a positive integer."}

      true ->
        case is_list(ignored_projects) do
          true -> maybe_check_evaluates(fun, opts)
          false -> {:error, "The ignored projects argument must be a list."}
        end
    end
  end

  def valid_function?(%__MODULE__{name: "min_volume", args: args} = fun, opts) do
    min_volume = Map.get(args, "min_volume") || Map.fetch!(args, :min_volume)

    case is_number(min_volume) and min_volume >= 0 do
      true -> maybe_check_evaluates(fun, opts)
      false -> {:error, "The min volume argument must be a non-negative number."}
    end
  end

  def valid_function?(%__MODULE__{name: "slugs", args: args} = fun, opts) do
    slugs = Map.get(args, "slugs") || Map.fetch!(args, :slugs)

    case is_list(slugs) and slugs != [] do
      true -> maybe_check_evaluates(fun, opts)
      false -> {:error, "The slugs argument must be a non-empty list."}
    end
  end

  def valid_function?(%__MODULE__{name: "trending_projects"}, _opts), do: true

  def valid_function?(%__MODULE__{name: "empty"}, _opts), do: true

  @doc ~s"""
  The watchlists the function uses as base projects, as `{:watchlist_id, id}` or
  `{:watchlist_slug, slug}`. Keys are matched in any case style, the same way
  the function is evaluated, so both `baseProjects` and `base_projects` work.
  """
  @spec watchlist_references(term()) :: [Sanbase.UserList.watchlist_reference()]
  def watchlist_references(%{} = function) do
    case get_by_underscored_key(function, "args") do
      %{} = args -> args |> get_by_underscored_key("base_projects") |> base_projects_references()
      _ -> []
    end
  end

  def watchlist_references(_function), do: []

  @doc ~s"""
  The watchlists in a list of base projects, as `{:watchlist_id, id}` or
  `{:watchlist_slug, slug}`. Keys are matched in any case style, so both
  `watchlistId` and `watchlist_id` work, as strings or atoms.
  """
  @spec base_projects_references(term()) :: [Sanbase.UserList.watchlist_reference()]
  def base_projects_references(base_projects) when is_list(base_projects),
    do: Enum.flat_map(base_projects, &base_project_watchlist_reference/1)

  def base_projects_references(_base_projects), do: []

  defp base_project_watchlist_reference(%{} = base_project) do
    case {get_by_underscored_key(base_project, "watchlist_id"),
          get_by_underscored_key(base_project, "watchlist_slug")} do
      {id, _} when not is_nil(id) -> [{:watchlist_id, id}]
      {_, slug} when not is_nil(slug) -> [{:watchlist_slug, slug}]
      _ -> []
    end
  end

  defp base_project_watchlist_reference(_base_project), do: []

  defp get_by_underscored_key(map, key) do
    Enum.find_value(map, fn {k, v} -> if Sanbase.Utils.Inflect.underscore(k) == key, do: v end)
  end

  @doc ~s"""
  Checks if function evaluates. This is used as a last resort to checking if a
  function is valid as some edge cases can be missed. Creating a watchlist
  with a function that cannot be evaluated will cause constant errors on runtime.
  """
  @spec evaluates?(%__MODULE__{}, Keyword.t()) :: boolean()
  def evaluates?(%__MODULE__{} = fun, opts \\ []) do
    try do
      case evaluate(fun, Keyword.take(opts, [:user_id])) do
        {:ok, _} ->
          true

        {:error, error} ->
          {:error,
           "Watchlist function is not valid because it returns error when evaluating. Reason: #{inspect(error)}"}
      end
    rescue
      e ->
        {:error,
         "Watchlist function is not valid because it raises when evaluating. Reason: #{Exception.message(e)}"}
    end
  end

  @doc ~s"""
  Evaluate the watchlist function.

  ## Options
    - user_id: the id of the user the function is evaluated for. Watchlists used in a
      selector's base_projects are resolved only if they are public or owned by this
      user. For a watchlist's own function this is the owner of the watchlist.
  """
  @spec evaluate(%__MODULE__{}, Keyword.t()) ::
          {:ok, result} | {:error, String.t()}
  def evaluate(watchlist_function, opts \\ [])

  def evaluate(%__MODULE__{name: "address_selector", args: args}, _opts) do
    args = Enum.into(args, %{}, fn {k, v} -> {Sanbase.Utils.Inflect.underscore(k), v} end)

    case Map.split(args, @address_selector_fields) do
      {selector, empty_map} when map_size(empty_map) == 0 ->
        BlockchainAddress.ListSelector.addresses(%{selector: selector})

      {_selector, unsupported_keys_map} ->
        {:error,
         "Dynamic watchlist 'address_selector' has unsupported fields: #{inspect(Map.keys(unsupported_keys_map))}"}
    end
  end

  def evaluate(%__MODULE__{name: "selector", args: args}, opts) do
    args = Enum.into(args, %{}, fn {k, v} -> {Sanbase.Utils.Inflect.underscore(k), v} end)

    case Map.split(args, @project_selector_fields) do
      {selector, empty_map} when map_size(empty_map) == 0 ->
        Project.ListSelector.projects(%{selector: selector}, user_id: Keyword.get(opts, :user_id))

      {_selector, unsupported_keys_map} ->
        {:error,
         "Dynamic watchlist 'selector' has unsupported fields: #{inspect(Map.keys(unsupported_keys_map))}"}
    end
  end

  def evaluate(%__MODULE__{name: "market_segment", args: args}, _opts) do
    market_segment = Map.get(args, "market_segment") || Map.fetch!(args, :market_segment)
    projects = Project.List.by_market_segment_any_of(market_segment)

    {:ok,
     %{
       projects: projects,
       total_projects_count: length(projects)
     }}
  end

  def evaluate(%__MODULE__{name: "market_segments", args: args}, _opts) do
    market_segments = Map.get(args, "market_segments") || Map.fetch!(args, :market_segments)
    projects = Project.List.by_market_segment_all_of(market_segments)

    {:ok,
     %{
       projects: projects,
       total_projects_count: length(projects)
     }}
  end

  def evaluate(%__MODULE__{name: "ecosystems", args: args}, _opts) do
    ecosystems = Map.get(args, "ecosystems") || Map.fetch!(args, :ecosystems)

    with {:ok, projects} <-
           Sanbase.Ecosystem.get_projects_by_ecosystem_names(ecosystems, combinator: :all_of) do
      {:ok,
       %{
         projects: projects,
         total_projects_count: length(projects)
       }}
    end
  end

  def evaluate(%__MODULE__{name: "top_erc20_projects", args: args}, _opts) do
    size = Map.get(args, "size") || Map.fetch!(args, :size)
    ignored_projects = Map.get(args, "ignored_projects") || Map.get(args, :ignored_projects) || []
    ignored_projects_mapset = MapSet.new(ignored_projects)

    projects =
      Project.List.erc20_projects_page(1, size + length(ignored_projects))
      |> Enum.reject(fn %Project{slug: slug} -> slug in ignored_projects_mapset end)
      |> Enum.take(size)

    {:ok,
     %{
       projects: projects,
       total_projects_count: length(projects)
     }}
  end

  def evaluate(%__MODULE__{name: "top_all_projects", args: args}, _opts) do
    size = Map.get(args, "size") || Map.get(args, :size)
    rank_up_to = Map.get(args, "rank_up_to") || Map.get(args, :rank_up_to)

    ignored_projects = Map.get(args, "ignored_projects") || Map.get(args, :ignored_projects) || []
    ignored_projects_mapset = MapSet.new(ignored_projects)

    projects =
      cond do
        not is_nil(size) ->
          Project.List.projects_page(1, size + length(ignored_projects))
          |> Enum.reject(fn %Project{slug: slug} -> slug in ignored_projects_mapset end)
          |> Enum.take(size)

        not is_nil(rank_up_to) ->
          Project.List.projects()
          |> Enum.reject(fn %Project{slug: slug} -> slug in ignored_projects_mapset end)
          |> Enum.filter(fn
            %{latest_coinmarketcap_data: %{rank: rank}} when is_integer(rank) ->
              rank <= rank_up_to

            _ ->
              false
          end)
          # Tuples are sorted first by arity, then element by element
          # Sorting both by rank and slug we have a determinisitc sort, i.e.
          # all multichain assets like a-tether, arb-tether, o-tether, etc. will
          # always be returned in the same order
          |> Enum.sort_by(&{&1.latest_coinmarketcap_data.rank, &1.slug}, :asc)
      end

    {:ok,
     %{
       projects: projects,
       total_projects_count: length(projects)
     }}
  end

  def evaluate(%__MODULE__{name: "min_volume", args: args}, _opts) do
    min_volume = Map.get(args, "min_volume") || Map.fetch!(args, :min_volume)
    projects = Project.List.projects(min_volume: min_volume)

    {:ok,
     %{
       projects: projects,
       total_projects_count: length(projects)
     }}
  end

  def evaluate(%__MODULE__{name: "slugs", args: args}, _opts) do
    slugs = Map.get(args, "slugs") || Map.fetch!(args, :slugs)
    projects = Project.List.by_slugs(slugs)

    {:ok,
     %{
       projects: projects,
       total_projects_count: length(projects)
     }}
  end

  def evaluate(%__MODULE__{name: "trending_projects"}, _opts) do
    with {:ok, projects} <- Project.List.currently_trending_projects() do
      {:ok,
       %{
         projects: projects,
         total_projects_count: length(projects)
       }}
    end
  end

  def evaluate(%__MODULE__{name: "empty"}, _opts) do
    {:ok,
     %{
       blockchain_addresses: [],
       total_blockchain_addresses_count: 0,
       projects: [],
       total_projects_count: 0
     }}
  end

  def evaluate(%__MODULE__{name: name}, _opts),
    do: {:error, "Unsupported watchlist function: #{inspect(name)}"}

  def empty(), do: %__MODULE__{name: "empty", args: []}

  @impl Ecto.Type
  def cast(function) when is_binary(function), do: parse(function)

  @impl Ecto.Type
  def cast(%__MODULE__{} = function), do: {:ok, function}

  def cast(%{} = function) do
    {known, unknown} =
      Enum.split_with(function, fn {key, _val} -> field_name(key) != nil end)

    case unknown do
      [] ->
        fields = Map.new(known, fn {key, val} -> {field_name(key), val} end)
        {:ok, struct(__MODULE__, fields)}

      _ ->
        keys = Enum.map(unknown, fn {key, _} -> to_string(key) end)
        # A keyword list is what both Ecto and Absinthe accept as an error
        {:error, message: "Unsupported watchlist function fields: #{Enum.join(keys, ", ")}"}
    end
  end

  def cast(_), do: :error

  @impl Ecto.Type
  def load(function) when is_map(function) do
    function =
      for {key, val} <- function do
        {String.to_existing_atom(key), val}
      end

    {:ok, struct!(__MODULE__, function)}
  end

  @impl Ecto.Type
  def dump(%__MODULE__{} = function), do: {:ok, Map.from_struct(function)}
  def dump(_), do: :error

  # Private functions

  defp field_name(key) when key in [:name, :args], do: key
  defp field_name(key) when key in ["name", "Name"], do: :name
  defp field_name(key) when key in ["args", "Args"], do: :args
  defp field_name(_key), do: nil

  defp parse(str) when is_binary(str) do
    case Jason.decode(str) do
      {:ok, %{} = function} -> cast(function)
      _ -> {:error, message: "The watchlist function is not a valid JSON object"}
    end
  end

  defp maybe_check_evaluates(fun, opts) do
    case Keyword.get(opts, :check_function_evaluates, true) do
      true -> evaluates?(fun, opts)
      false -> true
    end
  end
end

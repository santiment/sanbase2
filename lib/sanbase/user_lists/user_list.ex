defmodule Sanbase.UserList do
  @moduledoc ~s"""
  Module for working with lists of projects.

  A watchlist (or user list) is a user created list of projects. The projects
  in the list can be some concrete projects, they can be dynamically determined
  by a function or the combination of both.

  The list of some concrete slugs is used when a user wants to create a list of
  projects they are interested in. It can contain any project.

  The watchlist defined by a function is being used when a watchlist can change
  frequently according to some rules. Examples for such lists are having a watchlist
  of the top 50 ERC20 projects or all projects with a market segment "stablecoin"
  """

  @behaviour Sanbase.Entity.Behaviour

  use Ecto.Schema

  import Ecto.Changeset
  import Ecto.Query
  import Sanbase.UserList.EventEmitter, only: [emit_event: 3]
  import Sanbase.Utils.Transform, only: [to_bang: 1]

  alias Sanbase.Accounts.User
  alias Sanbase.UserList.ListItem
  alias Sanbase.WatchlistFunction
  alias Sanbase.Repo
  alias Sanbase.BlockchainAddress.BlockchainAddressUserPair

  @preloads [:featured_item, :list_items, :user]
  @public_check_cache_ttl 10

  schema "user_lists" do
    field(:type, Ecto.Enum, values: [:project, :blockchain_address], default: :project)
    field(:name, :string)
    field(:slug, :string)

    field(:color, Ecto.Enum,
      values: [:none, :blue, :red, :green, :yellow, :grey, :black],
      default: :none
    )

    field(:description, :string)
    field(:ai_description, :string)
    field(:function, WatchlistFunction, default: %WatchlistFunction{})
    field(:is_monitored, :boolean, default: false)
    field(:is_screener, :boolean, default: false)
    field(:is_deleted, :boolean, default: false)
    field(:is_hidden, :boolean, default: false)
    field(:is_public, :boolean, default: false)
    field(:is_public_updated_at, :utc_datetime)

    belongs_to(:user, User)
    belongs_to(:table_configuration, Sanbase.TableConfiguration)

    has_one(:featured_item, Sanbase.FeaturedItem, on_delete: :delete_all)

    has_many(:projects, ListItem, on_delete: :delete_all)
    has_many(:blockchain_addresses, ListItem, on_delete: :delete_all)

    has_many(:list_items, ListItem, on_delete: :delete_all, on_replace: :delete)

    # Virtual fields
    field(:views, :integer, virtual: true, default: 0)
    field(:is_featured, :boolean, virtual: true)

    timestamps()
  end

  @create_fields [
                   :color,
                   :description,
                   :function,
                   :is_monitored,
                   :is_public,
                   :is_screener
                 ] ++
                   [:name, :slug, :table_configuration_id, :type, :user_id]
  def create_changeset(%__MODULE__{} = user_list, attrs \\ %{}) do
    user_list
    |> cast(attrs, @create_fields)
    |> validate_required([:name, :user_id])
    |> validate_function()
    |> unique_constraint(:slug)
  end

  @update_fields @create_fields ++ [:is_deleted, :is_hidden]
  def update_changeset(%__MODULE__{id: _id} = user_list, attrs \\ %{}) do
    user_list
    |> cast(attrs, @update_fields)
    |> cast_assoc(:list_items)
    |> validate_function()
    |> unique_constraint(:slug)
  end

  # The function is evaluated as the watchlist owner, so it can use the owner's
  # private watchlists.
  defp validate_function(changeset) do
    user_id = get_field(changeset, :user_id)
    validate_change(changeset, :function, &validate_function(&1, &2, user_id))
  end

  defp validate_function(:function, nil, _user_id), do: []

  defp validate_function(:function, function, user_id) do
    {:ok, function} = function |> WatchlistFunction.cast()

    case WatchlistFunction.valid_function?(function, user_id: user_id) do
      true ->
        []

      {:error, error} ->
        [function: "Provided watchlist function is not valid. Reason: #{error}"]
    end
  end

  @impl Sanbase.Entity.Behaviour
  def get_visibility_data(id) do
    Sanbase.Entity.Query.default_get_visibility_data(__MODULE__, :user_list, id)
  end

  @impl Sanbase.Entity.Behaviour
  def by_id!(id, opts), do: by_id(id, opts) |> to_bang()

  @impl Sanbase.Entity.Behaviour
  def by_id(id, opts) when is_integer(id) or is_binary(id) do
    result =
      case Sanbase.Utils.EctoCommon.cast_id(id) do
        {:ok, id} ->
          from(ul in base_query(), where: ul.id == ^id)
          |> maybe_preload(opts)
          |> Repo.one()

        :error ->
          nil
      end

    case result do
      nil -> {:error, "Watchlist with id #{id} does not exist"}
      watchlist -> {:ok, watchlist}
    end
  end

  @impl Sanbase.Entity.Behaviour
  def by_ids!(ids, opts) when is_list(ids), do: by_ids(ids, opts) |> to_bang()

  @impl Sanbase.Entity.Behaviour
  def by_ids(ids, opts) when is_list(ids) do
    opts = Keyword.put_new(opts, :preload, [:featured_item])
    Sanbase.Entity.Query.by_ids_with_order(base_query(), ids, opts)
  end

  def entity_ids_by_opts(opts) do
    base_entity_ids_query(opts)
  end

  # The base of all the entity queries
  defp base_entity_ids_query(opts) do
    base_query()
    |> distinct(true)
    |> maybe_filter_is_screener_query(opts)
    |> maybe_apply_metrics_filter_query(opts)
    |> maybe_filter_by_type_query(opts)
    |> maybe_apply_projects_filter_query(opts)
    |> Sanbase.Entity.Query.maybe_filter_is_hidden(opts)
    |> Sanbase.Entity.Query.maybe_filter_is_featured_query(opts, :user_list_id)
    |> Sanbase.Entity.Query.maybe_filter_by_users(opts)
    |> Sanbase.Entity.Query.maybe_filter_by_cursor(:inserted_at, opts)
    |> Sanbase.Entity.Query.maybe_filter_min_title_length(opts, :name)
    |> Sanbase.Entity.Query.maybe_filter_min_description_length(opts, :description)
    |> Sanbase.Entity.Query.maybe_apply_public_status_and_private_access(opts)
    |> select([ul], ul.id)
  end

  @impl Sanbase.Entity.Behaviour
  def public_and_user_entity_ids_query(user_id, opts) do
    base_entity_ids_query(opts)
    |> where([ul], ul.is_public == true or ul.user_id == ^user_id)
  end

  @impl Sanbase.Entity.Behaviour
  def public_entity_ids_query(opts) do
    base_entity_ids_query(opts)
    |> where([ul], ul.is_public == true)
  end

  @impl Sanbase.Entity.Behaviour
  def user_entity_ids_query(user_id, opts) do
    # Disable the filter by users
    opts = Keyword.put(opts, :user_ids, nil)

    base_entity_ids_query(opts)
    |> where([ul], ul.user_id == ^user_id)
  end

  def by_slug(slug) when is_binary(slug) do
    from(ul in base_query(), where: ul.slug == ^slug)
    |> Repo.one()
  end

  def public?(%__MODULE__{is_public: is_public}), do: is_public

  @type watchlist_reference ::
          {:watchlist_id, integer() | String.t()} | {:watchlist_slug, String.t()}

  @doc ~s"""
  Fetch a watchlist by id or slug if it is public or owned by the user. Private
  watchlists are accessible only by their owner, so with a nil user_id only
  public watchlists are returned.
  """
  @spec fetch_accessible(watchlist_reference(), non_neg_integer() | nil) ::
          {:ok, %__MODULE__{}} | {:error, String.t()}
  def fetch_accessible(reference, user_id) do
    user = %User{id: user_id}

    result =
      case reference do
        {:watchlist_id, id} -> user_list(id, user)
        {:watchlist_slug, slug} -> user_list_by_slug(slug, user)
      end

    case result do
      {:ok, %__MODULE__{} = watchlist} ->
        {:ok, watchlist}

      _ ->
        {:error,
         "#{reference_to_str(reference)} does not exist or it is a private watchlist owned by another user."}
    end
  end

  @doc ~s"""
  Whether all the referenced watchlists exist and are public.

  It is checked several times per GraphQL request to build cache keys, so the
  result for each watchlist is cached for #{@public_check_cache_ttl} seconds.
  """
  @spec all_public?([watchlist_reference()]) :: boolean()
  def all_public?(references) do
    Enum.all?(references, &reference_public?/1)
  end

  defp reference_public?(reference) do
    Sanbase.Cache.get_or_store({{__MODULE__, :public?, reference}, @public_check_cache_ttl}, fn ->
      match?({:ok, _}, fetch_accessible(reference, nil))
    end)
  end

  defp reference_to_str({:watchlist_id, id}), do: "Watchlist with id #{id}"
  defp reference_to_str({:watchlist_slug, slug}), do: "Watchlist with slug #{slug}"

  def screener?(%__MODULE__{is_screener: is_screener}), do: is_screener
  def type(%__MODULE__{type: type}), do: type

  @doc ~s"""
  Return a list of all blockchain addresses in a watchlist.
  """
  def get_blockchain_addresses(%__MODULE__{function: function} = watchlist) do
    case WatchlistFunction.evaluate(function, user_id: watchlist.user_id) do
      {:error, error} ->
        {:error, error}

      {:ok, %{blockchain_addresses: blockchain_addresses}} ->
        list_item_blockchain_addresses = ListItem.get_blockchain_addresses(watchlist)

        blockchain_addresses =
          blockchain_addresses
          |> Enum.map(fn %{address: address, infrastructure: infrastructure} ->
            %{
              id: nil,
              labels: [],
              notes: "",
              blockchain_address: %{
                address: address,
                infrastructure: %{code: infrastructure}
              }
            }
          end)

        # keep the list items in the first places so they will be taken with
        # higher priority in order to keep the notes and labels
        unique_blockchain_addresses =
          (list_item_blockchain_addresses ++ blockchain_addresses)
          |> Enum.uniq_by(&{&1.blockchain_address.address, &1.blockchain_address.infrastructure})

        {:ok,
         %{
           blockchain_addresses: unique_blockchain_addresses,
           total_blockchain_addresses_count: length(unique_blockchain_addresses)
         }}
    end
  end

  @doc ~s"""
  Return a list of all projects in a watchlist.
  """
  def get_projects(%__MODULE__{function: function} = watchlist) do
    case WatchlistFunction.evaluate(function, user_id: watchlist.user_id) do
      {:error, error} ->
        {:error, error}

      # If there is pagination, the total number of projects cannot be properly
      # defined without having all the slugs, including the ones from the other pages
      {:ok,
       %{
         projects: projects,
         has_pagination?: true,
         all_included_slugs: all_included_slugs
       }} ->
        list_item_projects = ListItem.get_projects(watchlist)

        unique_projects =
          (projects ++ list_item_projects)
          |> Enum.reject(&is_nil(&1.slug))
          |> Enum.uniq_by(& &1.id)

        total_projects_count =
          (Enum.map(list_item_projects, & &1.slug) ++ all_included_slugs)
          |> Enum.reject(&is_nil(&1.slug))
          |> Enum.uniq_by(& &1.id)
          |> length()

        {:ok,
         %{
           projects: unique_projects,
           total_projects_count: total_projects_count
         }}

      {:ok, %{projects: projects}} ->
        list_item_projects = ListItem.get_projects(watchlist)

        unique_projects =
          (projects ++ list_item_projects)
          |> Enum.reject(&is_nil(&1.slug))
          |> Enum.uniq_by(& &1.id)

        {:ok,
         %{
           projects: unique_projects,
           total_projects_count: length(unique_projects)
         }}
    end
  end

  def get_slugs(%__MODULE__{function: _} = watchlist) do
    case get_projects(watchlist) do
      {:ok, %{projects: projects}} ->
        {:ok, Enum.map(projects, & &1.slug)}

      {:error, error} ->
        {:error, error}
    end
  end

  def create_user_list(%User{id: user_id} = user, params \\ %{}) do
    params = params |> Map.put(:user_id, user_id)

    %__MODULE__{}
    |> create_changeset(params)
    |> Repo.insert()
    |> emit_event(:create_watchlist, %{})
    |> case do
      {:ok, user_list} ->
        case list_items = Map.get(params, :list_items) do
          nil ->
            {:ok, user_list}

          _ ->
            update_user_list(user, %{id: user_list.id, list_items: list_items})
        end

      {:error, error} ->
        {:error, error}
    end
  end

  def update_user_list(user, %{id: user_list_id} = params) do
    user_list = by_id!(user_list_id, preload?: true, preload: [:list_items])
    params = update_list_items_params(params, user)
    changeset = update_changeset(user_list, params)

    # If is_public is being changed, update the is_public_updated_at timestamp as well
    changeset =
      if changeset.changes[:is_public],
        do: changeset |> Ecto.Changeset.change(is_public_updated_at: DateTime.utc_now(:second)),
        else: changeset

    event_data =
      changeset.changes
      |> Map.put(:old_is_public_updated_at, user_list.is_public_updated_at)

    Repo.update(changeset)
    |> maybe_emit_event(:update_watchlist, event_data)
  end

  def add_user_list_items(user, %{id: id, list_items: _} = params) do
    %{list_items: list_items} = update_list_items_params(params, user)

    with {:ok, pre_update_watchlist} <- by_id(id, preload?: true, preload: [:list_items]),
         {:ok, _} <- ListItem.create(list_items),
         {:ok, watchlist} <- by_id(id, preload?: true, preload: [:list_items]) do
      added_items_count = length(watchlist.list_items) - length(pre_update_watchlist.list_items)

      if added_items_count == 0 do
        {:ok, watchlist}
      else
        {:ok, watchlist}
        |> maybe_emit_event(:update_watchlist, %{
          list_items: "added",
          affected_list_items_count: added_items_count
        })
      end
    end
  end

  def remove_user_list_items(user, %{id: id, list_items: _} = params) do
    %{list_items: list_items} = update_list_items_params(params, user)

    case ListItem.delete(list_items) do
      {nil, _} ->
        by_id(id, [])

      # Do not emit an event if no items were removed
      {0, _} ->
        by_id(id, [])

      {num, _} when is_integer(num) ->
        by_id(id, [])
        |> maybe_emit_event(:update_watchlist, %{
          list_items: "removed",
          affected_list_items_count: num
        })

      {:error, error} ->
        {:error, error}
    end
  end

  def remove_user_list(_user, %{id: id}) do
    by_id!(id, [])
    |> Repo.delete()
    |> emit_event(:delete_watchlist, %{})
  end

  def fetch_user_lists(%User{id: user_id}, type) do
    result =
      base_query()
      |> filter_by_user_id_query(user_id)
      |> filter_by_type_query(type)
      |> Repo.all()

    {:ok, result}
  end

  def fetch_public_user_lists(%User{id: user_id}, type) do
    result =
      base_query()
      |> filter_by_user_id_query(user_id)
      |> filter_by_is_public_query(true)
      |> filter_by_type_query(type)
      |> Repo.all()

    {:ok, result}
  end

  def fetch_all_public_lists(type) do
    result =
      base_query()
      |> filter_by_is_public_query(true)
      |> filter_by_type_query(type)
      |> Repo.all()

    {:ok, result}
  end

  def user_list(user_list_id, user) do
    case Sanbase.Utils.EctoCommon.cast_id(user_list_id) do
      {:ok, user_list_id} ->
        query = user_list_query_by_user_id(user)
        {:ok, Repo.get(query, user_list_id)}

      :error ->
        {:ok, nil}
    end
  end

  def user_list_by_slug(slug, user) do
    query = user_list_query_by_user_id(user)
    {:ok, Repo.get_by(query, slug: slug)}
  end

  # Private functions

  defp base_query(_opts \\ []) do
    from(ul in __MODULE__, where: ul.is_deleted != true)
  end

  defp maybe_emit_event({:ok, watchlist}, event_type, data) do
    emit_event({:ok, watchlist}, event_type, data)
  end

  defp maybe_emit_event(error_result, _, _), do: error_result

  defp user_list_query_by_user_id(%User{id: user_id})
       when is_integer(user_id) and user_id > 0 do
    from(ul in base_query(),
      where: ul.is_public == true or ul.user_id == ^user_id
    )
  end

  defp user_list_query_by_user_id(_) do
    from(ul in base_query(), where: ul.is_public == true)
  end

  defp update_list_items_params(
         %{list_items: [%{project_id: _} | _]} = params,
         _user
       ) do
    %{id: user_list_id, list_items: input_objects} = params

    list_items =
      input_objects
      |> Enum.map(fn item ->
        %{project_id: item.project_id, user_list_id: user_list_id}
      end)
      |> Enum.uniq_by(& &1.project_id)

    %{params | list_items: list_items}
  end

  defp update_list_items_params(
         %{list_items: [%{blockchain_address: _} | _]} = params,
         user
       ) do
    %{id: user_list_id, list_items: input_objects} = params

    # A list of list item input objects in the form of maps
    input_blockchain_addresses =
      input_objects
      |> Enum.map(& &1.blockchain_address)
      |> Enum.uniq_by(& &1.address)

    # A list of Sanbase.BlockchainAddress.BlockchainAddressUserPair structs
    {:ok, blockchain_address_user_pairs} =
      get_or_create_blockchain_address_user_pairs(
        input_blockchain_addresses,
        user
      )

    list_items =
      blockchain_address_user_pairs
      |> Enum.map(fn pair ->
        %{
          blockchain_address_user_pair_id: pair.id,
          user_list_id: user_list_id
        }
      end)

    %{params | list_items: list_items}
  end

  defp update_list_items_params(params, _user) when is_map(params), do: params

  defp filter_by_user_id_query(query, user_id) do
    query
    |> where([ul], ul.user_id == ^user_id)
  end

  defp filter_by_is_public_query(query, is_public) do
    query
    |> where([ul], ul.is_public == ^is_public)
  end

  defp maybe_filter_is_screener_query(query, opts) do
    case Keyword.get(opts, :is_screener) do
      nil ->
        query

      is_screener when is_screener in [true, false] ->
        query |> where([ul], ul.is_screener == ^is_screener)
    end
  end

  defp filter_by_type_query(query, type), do: query |> where([ul], ul.type == ^type)

  defp maybe_filter_by_type_query(query, opts) do
    case Keyword.get(opts, :type) do
      nil ->
        query

      type ->
        filter_by_type_query(query, type)
    end
  end

  defp maybe_apply_projects_filter_query(query, opts) do
    case Keyword.get(opts, :filter) do
      %{project_ids: project_ids} ->
        query
        |> join(:inner, [ul], item in assoc(ul, :list_items), as: :item)
        |> where([item: item], item.project_id in ^project_ids)

      _ ->
        query
    end
  end

  defp maybe_apply_metrics_filter_query(query, opts) do
    case Keyword.get(opts, :filter) do
      %{metrics: metrics} ->
        subquery =
          from(
            ul in __MODULE__,
            select: %{
              id: ul.id,
              filter: fragment("jsonb_array_elements(function->'args'->'filters')")
            }
          )

        query_ids =
          from(
            map in subquery(subquery),
            where:
              fragment(
                # The case without args is for backwards compatibility
                "filter->'args'->>'metric' = ANY(?) OR filter->>'metric' = ANY(?)",
                ^metrics,
                ^metrics
              ),
            select: map.id
          )

        query
        |> where([ul], ul.id in subquery(query_ids))

      _ ->
        query
    end
  end

  defp get_or_create_blockchain_address_user_pairs(
         input_blockchain_addresses,
         user
       ) do
    blockchain_address_to_id_map = blockchain_address_to_id_map(input_blockchain_addresses)

    input_blockchain_addresses
    |> Enum.map(fn %{address: address} = addr ->
      %{
        blockchain_address_id: Map.get(blockchain_address_to_id_map, address),
        user_id: user.id,
        labels: Map.get(addr, :labels),
        notes: Map.get(addr, :notes)
      }
    end)
    |> BlockchainAddressUserPair.maybe_create()
  end

  defp blockchain_address_to_id_map(input_blockchain_addresses) do
    # A list map in the format %{"ETH" => 1, "BTC" => 2, "XRP" => 3}
    infr_code_to_id_map =
      input_blockchain_addresses
      |> Enum.reduce(MapSet.new(), &MapSet.put(&2, &1.infrastructure))
      |> Enum.to_list()
      |> Sanbase.Model.Infrastructure.by_codes()
      |> Map.new(fn %{id: id, code: code} -> {code, id} end)

    # A list of Sanbase.BlockchainAddress structs
    {:ok, blockchain_addresses} =
      input_blockchain_addresses
      |> Enum.map(fn addr ->
        %{
          address: addr.address,
          infrastructure_id: Map.get(infr_code_to_id_map, addr.infrastructure)
        }
      end)
      |> Sanbase.BlockchainAddress.maybe_create()

    blockchain_addresses
    |> Map.new(fn %{address: address, id: id} -> {address, id} end)
  end

  defp maybe_preload(query, opts) do
    case Keyword.get(opts, :preload?, true) do
      true ->
        preloads = Keyword.get(opts, :preload, @preloads)
        query |> preload(^preloads)

      false ->
        query
    end
  end
end

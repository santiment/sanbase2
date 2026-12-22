defmodule Sanbase.MCP2.Catalog.EntityLists do
  @moduledoc """
  The names other tools take as arguments: market segments, ecosystems, exchanges and
  watchlists.
  """

  import Ecto.Query

  alias Sanbase.Clickhouse.ExchangeAddress
  alias Sanbase.MCP2.Catalog.AssetIndex
  alias Sanbase.Repo
  alias Sanbase.UserList
  alias Sanbase.UserList.ListItem

  @exchanges_ttl_seconds 3600

  @type watchlist :: %{
          id: pos_integer(),
          name: String.t(),
          slug: String.t() | nil,
          public?: boolean(),
          own?: boolean(),
          size: non_neg_integer() | :dynamic
        }

  @doc "The market segments or ecosystems with their number of visible assets, biggest first."
  @spec counts(:segments | :ecosystems) :: [{String.t(), pos_integer()}]
  def counts(field) do
    AssetIndex.assets()
    |> Enum.flat_map(&Map.fetch!(&1, field))
    |> Enum.frequencies()
    |> Enum.sort_by(fn {name, count} -> {-count, name} end)
  end

  @doc "The chain codes that assets have as infrastructure, biggest first."
  @spec infrastructures() :: [{String.t(), pos_integer()}]
  def infrastructures() do
    AssetIndex.assets()
    |> Enum.frequencies_by(& &1.infrastructure)
    |> Map.delete(nil)
    |> Enum.sort_by(fn {name, count} -> {-count, name} end)
  end

  @doc "The labelled exchanges and the chains they are labelled on, those on most chains first."
  @spec exchanges() :: {:ok, [{String.t(), [String.t()]}]} | {:error, term()}
  def exchanges() do
    Sanbase.Cache.get_or_store({{__MODULE__, :exchanges}, @exchanges_ttl_seconds}, fn ->
      ExchangeAddress.supported_blockchains()
      |> Sanbase.Parallel.map_or_error(
        fn chain ->
          with {:ok, names} <- ExchangeAddress.exchange_names(chain),
               do: {:ok, Enum.map(names, &{&1, chain})}
        end,
        ordered: true,
        request_context: Sanbase.RequestContext.current()
      )
      |> case do
        {:ok, results} -> {:ok, group_exchanges(results)}
        error -> error
      end
    end)
  end

  defp group_exchanges(results) do
    results
    |> List.flatten()
    |> Enum.uniq()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort_by(fn {name, chains} -> {-length(chains), name} end)
  end

  @doc """
  The asset watchlists of the user and the public ones of the others. The own ones come
  first, then the bigger ones. The size of a watchlist defined by a function changes with
  the data and is not computed.
  """
  @spec watchlists(pos_integer()) :: [watchlist()]
  def watchlists(user_id) do
    sizes =
      from(li in ListItem,
        where: not is_nil(li.project_id),
        group_by: li.user_list_id,
        select: %{user_list_id: li.user_list_id, size: count(li.id)}
      )

    from(ul in UserList,
      left_join: s in subquery(sizes),
      on: s.user_list_id == ul.id,
      where: ul.type == :project and ul.is_deleted != true,
      where: ul.user_id == ^user_id or (ul.is_public == true and ul.is_hidden != true),
      select: %{
        id: ul.id,
        name: ul.name,
        slug: ul.slug,
        public?: ul.is_public,
        own?: ul.user_id == ^user_id,
        function: ul.function,
        size: coalesce(s.size, 0)
      }
    )
    |> Repo.all()
    |> Enum.map(fn watchlist ->
      {function, watchlist} = Map.pop!(watchlist, :function)
      if function.name == "empty", do: watchlist, else: %{watchlist | size: :dynamic}
    end)
    |> Enum.sort_by(&{not &1.own?, &1.size == :dynamic, sort_size(&1.size), &1.id})
  end

  defp sort_size(:dynamic), do: 0
  defp sort_size(size), do: -size
end

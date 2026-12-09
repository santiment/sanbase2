defmodule Sanbase.BlockchainAddress do
  use Ecto.Schema

  import Ecto.Query
  import Ecto.Changeset

  alias Sanbase.Model.Infrastructure

  @blockchains [
    "ethereum",
    "bitcoin",
    "bitcoin-cash",
    "litecoin",
    "xrp",
    "binance-coin",
    "dogecoin",
    "matic-network",
    "cardano",
    "avalanche",
    "optimism",
    "arbitrum",
    "bnb-smart-chain",
    "bnb-beacon-chain",
    "polygon"
  ]

  # XRP addresses exclude zero and capital O, as well as capital I and lowercase l
  @xrp_regex ~r/^([r])([1-9A-HJ-NP-Za-km-z]{24,34})$/
  @ethereum_regex ~r/^0x([A-Fa-f0-9]{40})$/
  @bitcoin_regex ~r/^(bc1|[13])[a-zA-HJ-NP-Z0-9]{25,39}$/

  def ethereum_regex(), do: @ethereum_regex
  def bitcoin_regex(), do: @bitcoin_regex
  def xrp_regex(), do: @xrp_regex

  schema "blockchain_addresses" do
    field(:address, :string)
    field(:notes, :string)

    belongs_to(:infrastructure, Infrastructure)
  end

  def available_blockchains(), do: @blockchains

  def changeset(%__MODULE__{} = addr, attrs \\ %{}) do
    addr
    |> cast(attrs, [:address, :infrastructure_id, :notes])
    |> validate_required([:address])
    |> validate_length(:notes, max: 45)
  end

  def by_id(id) do
    query = from(ba in __MODULE__, where: ba.id == ^id, preload: [:infrastructure])

    case Sanbase.Repo.one(query) do
      nil -> {:error, "Blockchain address with #{id} does not exist."}
      %__MODULE__{} = addr -> {:ok, addr}
    end
  end

  @doc ~s"""
  Fetch a blockchain address by `id` or by `address` and `infrastructure`.

  When selected by address and infrastructure, the row is created if it does
  not exist. Pass `create: false` to only look it up: a missing address is then
  returned as an unsaved struct with `id: nil`, and nothing is written.
  """
  def by_selector(selector, opts \\ [])

  def by_selector(%{id: id}, _opts) when not is_nil(id), do: by_id(id)

  def by_selector(%{infrastructure: infrastructure, address: address}, opts)
      when not is_nil(infrastructure) and is_binary(address) and address != "" do
    with {:ok, %{id: infrastructure_id}} <- Sanbase.Model.Infrastructure.by_code(infrastructure) do
      attrs = %{address: address, infrastructure_id: infrastructure_id}

      case Keyword.get(opts, :create, true) do
        true -> maybe_create(attrs)
        false -> lookup(attrs)
      end
    end
  end

  def by_selector(_selector, _opts) do
    {:error, "The selector must provide either an id or both an address and an infrastructure."}
  end

  # Validated like the create path, so an invalid address (e.g. whitespace-only)
  # gets the same error whether or not the row would be created.
  defp lookup(attrs) do
    case changeset(%__MODULE__{}, attrs) do
      %Ecto.Changeset{valid?: true} -> {:ok, get_or_build(attrs)}
      changeset -> {:error, changeset}
    end
  end

  defp get_or_build(%{address: address, infrastructure_id: infrastructure_id} = attrs) do
    case Sanbase.Repo.get_by(__MODULE__, address: address, infrastructure_id: infrastructure_id) do
      nil -> struct(__MODULE__, attrs)
      %__MODULE__{} = addr -> addr
    end
  end

  @doc ~s"""
  Convert an address or addresses to the internal format used in our databases.

  Ethereum addresses are case-insensitive - the upper and lower letters are used
  only for checks. Internally we store the addresses all downcased so they can be
  compared.

  All other chains are sensitive, so they are not changed by this function.
  """
  def to_internal_format(addresses) when is_list(addresses) do
    addresses |> List.flatten() |> Enum.map(&to_internal_format/1)
  end

  def to_internal_format(address) do
    case to_infrastructure(address) do
      "ETH" -> String.downcase(address)
      _ -> address
    end
  end

  def to_infrastructure(address) do
    cond do
      Regex.match?(@ethereum_regex, address) ->
        "ETH"

      Regex.match?(@bitcoin_regex, address) ->
        "BTC"

      Regex.match?(~r/^r[0-9a-zA-Z]{24,34}$/, address) and
          not Regex.match?(~r/[0OlI]/, address) ->
        "XRP"

      true ->
        "other"
    end
  end

  def maybe_create(%{address: _, infrastructure_id: _} = attrs) do
    case maybe_create([attrs]) do
      {:ok, [result]} -> {:ok, result}
      {:error, error} -> {:error, error}
    end
  end

  def maybe_create(list) when is_list(list) do
    changesets = list |> Enum.map(&changeset(%__MODULE__{}, &1)) |> Enum.with_index()

    Enum.reduce(
      changesets,
      Ecto.Multi.new(),
      fn {changeset, offset}, multi ->
        # notes is an optional field. It should be replaced only if it is in the changeset
        notes_change = if Map.has_key?(changeset.changes, :notes), do: [:notes], else: []
        replace = notes_change ++ [:address, :infrastructure_id]

        multi
        |> Ecto.Multi.insert(offset, changeset,
          on_conflict: {:replace, replace},
          conflict_target: [:address, :infrastructure_id],
          returning: true
        )
      end
    )
    |> Sanbase.Repo.transaction()
    |> case do
      {:ok, result} -> {:ok, Map.values(result)}
      {:error, _operation, error, _changes_so_far} -> {:error, error}
      {:error, error} -> {:error, error}
    end
  end

  def blockchain_from_infrastructure("ETH"), do: "ethereum"
  def blockchain_from_infrastructure("BTC"), do: "bitcoin"
  def blockchain_from_infrastructure("BCH"), do: "bitcoin-cash"
  def blockchain_from_infrastructure("LTC"), do: "litecoin"
  def blockchain_from_infrastructure("BNB"), do: "binance"
  def blockchain_from_infrastructure("BEP2"), do: "binance"
  def blockchain_from_infrastructure("XRP"), do: "xrp"
  def blockchain_from_infrastructure(_), do: :unsupported_blockchain

  def infrastructure_from_blockchain("ethereum"), do: "ETH"
  def infrastructure_from_blockchain("bitcoin"), do: "BTC"
  def infrastructure_from_blockchain("bitcoin-cash"), do: "BCH"
  def infrastructure_from_blockchain("litecoin"), do: "LTC"
  def infrastructure_from_blockchain("binance"), do: "BEP2"
  def infrastructure_from_blockchain("xrp"), do: "XRP"
end

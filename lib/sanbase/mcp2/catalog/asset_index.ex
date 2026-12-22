defmodule Sanbase.MCP2.Catalog.AssetIndex do
  @moduledoc """
  Every visible asset with the fields it can be found and filtered by: projects,
  non-crypto assets, and the group slugs such as `total_market`.

  A token that is on several chains has a project per chain, `arb-tether` next to `tether`.
  `copy_of` of such a project is the slug of the main one.

  Ranks come from the latest CoinMarketCap snapshot. The rank of an asset that is no
  longer in it is stale and left out.
  """

  import Ecto.Query

  alias Sanbase.AvailableSlugs
  alias Sanbase.Cache.PersistentTermTtl
  alias Sanbase.Model.LatestCoinmarketcapData
  alias Sanbase.NonCryptoAsset
  alias Sanbase.Project
  alias Sanbase.Repo

  @pt_key {__MODULE__, :index}
  @ttl_ms :timer.minutes(10)
  @snapshot_max_age_days 2

  @type asset :: %{
          slug: String.t(),
          name: String.t(),
          ticker: String.t() | nil,
          type: :crypto | :non_crypto | :group,
          subtype: String.t() | nil,
          rank: pos_integer() | nil,
          infrastructure: String.t() | nil,
          segments: [String.t()],
          ecosystems: [String.t()],
          contracts: [String.t()],
          copy_of: String.t() | nil
        }

  @doc "All assets, by rank and then by slug."
  @spec assets() :: [asset()]
  def assets(), do: index().assets

  @spec get(String.t()) :: asset() | nil
  def get(slug), do: Map.get(index().by_slug, slug)

  @doc "The assets whose ticker, name, slug or contract is `text`, ignoring case."
  @spec exact_matches(String.t()) :: [{asset(), :ticker | :name | :slug | :contract}]
  def exact_matches(text), do: Map.get(index().by_text, String.downcase(text), [])

  @spec expire_cache!() :: :ok
  def expire_cache!(), do: PersistentTermTtl.expire(@pt_key)

  @doc "Whether a snapshot row is recent, compared with the newest row of the table."
  @spec fresh?(NaiveDateTime.t() | DateTime.t() | nil, NaiveDateTime.t() | DateTime.t() | nil) ::
          boolean()
  def fresh?(nil, _latest), do: false
  def fresh?(_update_time, nil), do: false

  def fresh?(update_time, latest),
    do: diff_seconds(latest, update_time) <= @snapshot_max_age_days * 86_400

  @spec latest_snapshot_time() :: DateTime.t() | NaiveDateTime.t() | nil
  def latest_snapshot_time(), do: Repo.aggregate(LatestCoinmarketcapData, :max, :update_time)

  defp diff_seconds(%NaiveDateTime{} = a, b), do: NaiveDateTime.diff(a, b)
  defp diff_seconds(%DateTime{} = a, b), do: DateTime.diff(a, b)

  defp index() do
    PersistentTermTtl.get_or_store(@pt_key, @ttl_ms, fn -> {:store, build()} end)
  end

  defp build() do
    projects = projects()
    non_crypto = non_crypto_assets()

    # A slug can be in several of the lists: a legacy slug that got its own row
    assets =
      (projects ++ non_crypto ++ legacy_assets() ++ groups())
      |> Enum.uniq_by(& &1.slug)
      |> Enum.sort_by(&{is_nil(&1.rank), &1.rank, &1.slug})

    %{
      assets: assets,
      by_slug: Map.new(assets, &{&1.slug, &1}),
      by_text: assets |> Enum.flat_map(&texts/1) |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    }
  end

  # Every asset is listed once per text: "sui" is both the slug and the ticker of sui
  defp texts(asset) do
    [{asset.ticker, :ticker}, {asset.name, :name}, {asset.slug, :slug}]
    |> Enum.concat(Enum.map(asset.contracts, &{&1, :contract}))
    |> Enum.reject(fn {text, _kind} -> text in [nil, ""] end)
    |> Enum.map(fn {text, kind} -> {String.downcase(text), {asset, kind}} end)
    |> Enum.uniq_by(&elem(&1, 0))
  end

  defp projects() do
    latest = latest_snapshot_time()

    segments =
      names_by_project("project_market_segments", "market_segments", :market_segment_id, :name)

    ecosystems =
      names_by_project("project_ecosystem_mappings", "ecosystems", :ecosystem_id, :ecosystem)

    contracts =
      from(c in Project.ContractAddress, select: {c.project_id, c.address})
      |> Repo.all()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    from(p in Project,
      left_join: l in LatestCoinmarketcapData,
      on: l.coinmarketcap_id == p.coinmarketcap_id,
      left_join: i in assoc(p, :infrastructure),
      where: not is_nil(p.slug) and (is_nil(p.is_hidden) or not p.is_hidden),
      select: %{
        id: p.id,
        slug: p.slug,
        name: p.name,
        ticker: p.ticker,
        infrastructure: i.code,
        copy_of: p.multichain_project_group_key,
        rank: l.rank,
        update_time: l.update_time
      }
    )
    |> Repo.all()
    |> Enum.map(fn project ->
      %{
        slug: project.slug,
        name: String.trim(project.name || project.slug),
        ticker: project.ticker,
        type: :crypto,
        subtype: nil,
        rank: if(fresh?(project.update_time, latest), do: project.rank),
        infrastructure: project.infrastructure,
        segments: Map.get(segments, project.id, []),
        ecosystems: Map.get(ecosystems, project.id, []),
        contracts: contracts |> Map.get(project.id, []) |> Enum.uniq(),
        copy_of: project.copy_of
      }
    end)
  end

  defp names_by_project(join_table, table, foreign_key, name_field) do
    from(j in join_table,
      join: t in ^table,
      on: field(j, ^foreign_key) == t.id,
      order_by: field(t, ^name_field),
      select: {j.project_id, field(t, ^name_field)}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp non_crypto_assets() do
    for asset <- NonCryptoAsset.list() do
      other(asset.slug, asset.name, asset.ticker, :non_crypto, to_string(asset.asset_type))
    end
  end

  # The slugs without a row have no name and ticker. The hidden ones do have a row.
  defp legacy_assets() do
    for slug <- AvailableSlugs.non_project_slugs() -- NonCryptoAsset.slugs(include_hidden: true),
        do: other(slug, slug, nil, :non_crypto, nil)
  end

  defp groups(),
    do: Enum.map(AvailableSlugs.group_slugs(), &other(&1, &1, nil, :group, nil))

  defp other(slug, name, ticker, type, subtype) do
    %{
      slug: slug,
      name: name,
      ticker: ticker,
      type: type,
      subtype: subtype,
      rank: nil,
      infrastructure: nil,
      segments: [],
      ecosystems: [],
      contracts: [],
      copy_of: nil
    }
  end
end

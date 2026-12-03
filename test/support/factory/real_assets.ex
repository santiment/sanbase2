defmodule Sanbase.Factory.RealAssets do
  @moduledoc ~s"""
  Real assets (name, slug, ticker) that `Sanbase.Factory` picks from for its
  default project values, so test data looks like real data.

  `random/0` adds a unique suffix to the slug: `project.slug` has a unique index,
  and async tests that insert the same slug wait for each other (or deadlock).

  The list leaves out:

    * bitcoin and ethereum: lib has special cases for them, so tests that need
      them insert them explicitly;
    * chain-prefixed slugs (`arb-`, `bnb-`, `sol-`, ...): `Sanbase.Project.Multichain`
      derives the chain from the prefix;
    * duplicate tickers;
    * slugs that, with the unique suffix, sort in a different order under a
      byte-order collation ("C") than under one that ignores punctuation
      (glibc's en_US.UTF-8, e.g. on CI): "usd-coin-12" < "usd1-34" in "C", but
      "usdcoin12" > "usd134" with the "-" ignored. A test comparing a database
      order with an Elixir sort could pass locally and fail on CI.
  """

  @assets [
    {"Tether", "tether", "USDT"},
    {"BNB", "binance-coin", "BNB"},
    {"USD Coin", "usd-coin", "USDC"},
    {"Chain-key USDT", "chain-key-usdt", "CKUSDT"},
    {"Chain-key USDC", "chain-key-usdc", "CKUSDC"},
    {"XRP Ledger", "xrp", "XRP"},
    {"Solana", "solana", "SOL"},
    {"TRON", "tron", "TRX"},
    {"Hyperliquid", "hyperliquid", "HYPE"},
    {"Zcash", "zcash", "ZEC"},
    {"Dogecoin", "dogecoin", "DOGE"},
    {"UNUS SED LEO", "unus-sed-leo", "LEO"},
    {"Monero", "monero", "XMR"},
    {"ChainLink", "chainlink", "LINK"},
    {"Cardano", "cardano", "ADA"},
    {"Ethena USDe", "ethena-usde", "USDe"},
    {"Stellar", "stellar", "XLM"},
    {"Bitcoin Cash", "bitcoin-cash", "BCH"},
    {"Dai", "multi-collateral-dai", "DAI"},
    {"NEAR Protocol", "near-protocol", "NEAR"},
    {"Litecoin", "litecoin", "LTC"},
    {"Uniswap", "uniswap", "UNI"},
    {"Canton", "canton-network", "CC"},
    {"Avalanche", "avalanche", "AVAX"},
    {"Gram (prev. Toncoin)", "toncoin", "GRAM"},
    {"Ripple USD", "ripple-usd", "RLUSD"},
    {"Sui", "sui", "SUI"},
    {"Tether Gold", "tether-gold", "XAUt"},
    {"Global Dollar", "global-dollar-usdg", "USDG"},
    {"PayPal USD", "paypal-usd", "PYUSD"},
    {"Hedera", "hedera-hashgraph", "HBAR"},
    {"Bittensor", "bittensor", "TAO"},
    {"SHIBA INU", "shiba-inu", "SHIB"},
    {"Cronos", "crypto-com-coin", "CRO"},
    {"OKB", "okb", "OKB"},
    {"Quant", "quant", "QNT"},
    {"PAX Gold", "pax-gold", "PAXG"},
    {"Aave", "aave", "AAVE"},
    {"USDD", "usdd", "USDD"},
    {"Pepe", "pepe", "PEPE"},
    {"Ethena", "ethena", "ENA"},
    {"Staked ENA", "staked-ethena", "sENA"},
    {"Ondo", "ondo-finance", "ONDO"},
    {"Mantle", "mantle", "MNT"},
    {"JUST", "just", "JST"},
    {"Venice Token", "venice-token", "VVV"},
    {"Sky", "sky", "SKY"},
    {"Polkadot", "polkadot-new", "DOT"},
    {"Internet Computer", "internet-computer", "ICP"},
    {"Bitget Token", "bitget-token-new", "BGB"},
    {"Morpho", "morpho", "MORPHO"},
    {"Worldcoin", "worldcoin-org", "WLD"},
    {"Ethereum Classic", "ethereum-classic", "ETC"},
    {"Pieverse", "pieverse", "PIEVERSE"},
    {"LayerZero", "layerzero", "ZRO"},
    {"Midnight", "midnight-network", "NIGHT"},
    {"KuCoin Token", "kucoin-shares", "KCS"},
    {"Jupiter", "jupiter-ag", "JUP"},
    {"Polygon Ecosystem Token", "polygon-ecosystem-token", "POL"},
    {"GateToken", "gatechain-token", "GT"},
    {"Lighter", "lighter", "LIT"},
    {"Kaspa", "kaspa", "KAS"},
    {"Algorand", "algorand", "ALGO"},
    {"Render", "render", "RENDER"},
    {"Cosmos", "cosmos", "ATOM"},
    {"Injective", "injective-protocol", "INJ"},
    {"XDC Network", "xdc-network", "XDC"},
    {"Pi", "pi", "PI"},
    {"Stacks", "blockstack", "STX"},
    {"TrueUSD", "trueusd", "TUSD"},
    {"Dash", "dash", "DASH"},
    {"Filecoin", "file-coin", "FIL"},
    {"Euro Coin", "euro-coin", "EURC"},
    {"Flare", "flare", "FLR"},
    {"VeChain", "vechain", "VET"},
    {"Nexo", "nexo", "NEXO"},
    {"Pyth Network", "pyth-network", "PYTH"},
    {"Raydium", "raydium", "RAY"},
    {"Aptos", "aptos", "APT"},
    {"Falcon Finance", "falcon-finance-ff", "FF"},
    {"Celestia", "celestia", "TIA"},
    {"Kite", "kite", "KITE"},
    {"Aerodrome Finance", "aerodrome-finance", "AERO"},
    {"Artificial Superintelligence Alliance", "artificial-superintelligence-alliance", "FET"},
    {"BitTorrent (new)", "bittorrent-new", "BTT"},
    {"Bitcoin SV", "bitcoin-sv", "BSV"},
    {"Sei", "sei", "SEI"},
    {"Pudgy Penguins", "pudgy-penguins", "PENGU"},
    {"Curve", "curve", "CRV"},
    {"First Digital USD", "first-digital-usd", "FDUSD"},
    {"Sun (New)", "sun-token", "SUN"},
    {"SPX6900", "spx6900", "SPX"},
    {"Terra Classic", "luna", "LUNC"},
    {"Tezos", "tezos", "XTZ"},
    {"OFFICIAL TRUMP", "official-trump", "TRUMP"},
    {"Virtuals Protocol", "virtual-protocol", "VIRTUAL"},
    {"Gnosis", "gnosis-gno", "GNO"},
    {"Starknet", "starknet-token", "STRK"},
    {"Telcoin", "telcoin", "TEL"},
    {"Pendle", "pendle", "PENDLE"},
    {"Lido DAO Token", "lido-dao", "LDO"},
    {"Beam", "onbeam", "BEAM"},
    {"Bonk", "bonk1", "BONK"},
    {"THORChain", "thorchain", "RUNE"},
    {"Immutable X", "immutable-x", "IMX"},
    {"Sentient", "sentient", "SENT"},
    {"Compound", "compound", "COMP"},
    {"Kaia", "kaia", "KAIA"},
    {"The Graph", "the-graph", "GRT"},
    {"Decred", "decred", "DCR"},
    {"Conflux Network", "conflux-network", "CFX"},
    {"APENFT", "apenft", "NFT"},
    {"Floki", "floki-inu-v2", "FLOKI"},
    {"Jasmy", "jasmy", "JASMY"},
    {"Gomining", "gomining-token", "GOMINING"},
    {"Arweave", "arweave", "AR"},
    {"IOTA", "iota", "IOTA"},
    {"Cap", "cap-app", "CAP"},
    {"Ethereum Name Service", "ethereum-name-service", "ENS"},
    {"Akash Network", "akash-network", "AKT"},
    {"Kamino Finance", "kamino-finance", "KMNO"},
    {"Zama", "zama", "ZAMA"},
    {"dogwifhat", "dogwifhat", "WIF"},
    {"Vision", "vision-token", "VSN"},
    {"Theta Network", "theta", "THETA"},
    {"JITO", "jito", "JTO"},
    {"Fluid", "instadapp", "FLUID"},
    {"MX Token", "mx-token", "MX"},
    {"OriginTrail", "origintrail", "TRAC"},
    {"Sonic (prev. FTM)", "sonic", "S"},
    {"Onyxcoin", "chain", "XCN"},
    {"Axie Infinity", "axie-infinity", "AXS"},
    {"EigenLayer", "eigenlayer", "EIGEN"},
    {"Convex Finance", "convex-finance", "CVX"},
    {"Decentraland", "decentraland", "MANA"},
    {"NEO", "neo", "NEO"},
    {"Basic Attention Token", "basic-attention-token", "BAT"},
    {"Vaulta", "vaulta", "A"},
    {"eCash", "ecash", "XEC"},
    {"The Sandbox", "the-sandbox", "SAND"},
    {"DeXe", "dexe", "DEXE"},
    {"AWE Network", "awe-network", "AWE"},
    {"Chiliz", "chiliz", "CHZ"},
    {"Grass", "grass", "GRASS"},
    {"Golem", "golem-network-tokens", "GLM"}
  ]

  # Fail the build if an entry breaks the rules in the moduledoc
  for {_name, slug, ticker} <- @assets do
    if slug in ["bitcoin", "ethereum"] or
         Enum.any?(["arb-", "o-", "a-", "p-", "bnb-", "sol-"], &String.starts_with?(slug, &1)),
       do: raise("#{inspect(__MODULE__)}: #{slug} is not allowed (#{ticker})")
  end

  tickers = Enum.map(@assets, &elem(&1, 2))

  if (dups = tickers -- Enum.uniq(tickers)) != [],
    do: raise("#{inspect(__MODULE__)}: duplicate tickers #{inspect(dups)}")

  # Approximates a collation that ignores punctuation: compare without it
  strip = fn slug -> String.replace(slug, ~r/[^a-z0-9]/, "") end

  for {_, a, _} <- @assets, {_, b, _} <- @assets, a < b, suffix <- ["-0", "-99999"] do
    {a, b} = {a <> suffix, b <> "-1"}

    if a < b != strip.(a) < strip.(b),
      do: raise("#{inspect(__MODULE__)}: #{a} and #{b} sort differently by collation")
  end

  @doc "All assets in the list, as `%{name, slug, ticker}` maps with the original slugs."
  def all() do
    Enum.map(@assets, fn {name, slug, ticker} -> %{name: name, slug: slug, ticker: ticker} end)
  end

  @doc ~s"""
  A random asset from the list. Its slug gets a unique suffix, e.g.
  `%{name: "Solana", slug: "solana-4821", ticker: "SOL"}`.
  """
  def random() do
    {name, slug, ticker} = Enum.random(@assets)
    %{name: name, slug: Sanbase.Factory.unique_str(slug), ticker: ticker}
  end
end

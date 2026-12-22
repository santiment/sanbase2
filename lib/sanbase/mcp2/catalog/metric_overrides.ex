defmodule Sanbase.MCP2.Catalog.MetricOverrides do
  @moduledoc """
  The hand-written part of the metric catalog, `priv/mcp2/metric_overrides.json`: what
  the Academy pages do not say or do not say per metric. It is built into the release and
  changed in normal pull requests.

    * `family_rules` - how a derived metric (`<base>_change_7d`, `<base>_usd`) relates to
      its base. `base` lists the possible names of the base, the first live one is used.
    * `metrics` - texts of a single metric, for siblings that share one Academy page.
    * `keywords` - words people use for the metric. Only for search, never shown.
    * `units` - units where the page is silent or wrong.
    * `difference_change` - metrics that go through zero, so their change is a difference
      and not a percentage.
    * `deduplicated_counts` - counts of unique things. Adding several of them counts the
      same thing more than once.
  """

  @path Path.join([__DIR__, "../../../../priv/mcp2/metric_overrides.json"])
  @external_resource @path
  @overrides @path |> File.read!() |> Jason.decode!()

  @type rule :: %{
          id: String.t(),
          match: Regex.t(),
          base: [String.t()],
          text: String.t(),
          unit: String.t() | nil
        }
  @type t :: %{
          rules: [rule()],
          metrics: %{String.t() => map()},
          keywords: [{Regex.t(), String.t()}],
          units: [{Regex.t(), String.t()}],
          difference_change: [Regex.t()],
          deduplicated_counts: [{Regex.t(), String.t()}]
        }

  @doc "The overrides with compiled patterns. Load once and pass it to the other functions."
  @spec load() :: t()
  def load() do
    %{
      rules:
        for rule <- @overrides["family_rules"] do
          %{
            id: rule["id"],
            match: Regex.compile!(rule["match"]),
            base: rule["base"],
            text: rule["text"],
            unit: rule["unit"]
          }
        end,
      metrics: @overrides["metrics"],
      keywords: pairs("keywords", "words"),
      units: pairs("units", "unit"),
      difference_change: Enum.map(@overrides["difference_change"], &Regex.compile!/1),
      deduplicated_counts: pairs("deduplicated_counts", "counts")
    }
  end

  @spec keywords(t(), String.t()) :: String.t()
  def keywords(overrides, metric) do
    for({regex, words} <- overrides.keywords, metric =~ regex, do: words) |> Enum.join(" ")
  end

  @spec unit(t(), String.t()) :: String.t() | nil
  def unit(overrides, metric), do: first_match(overrides.units, metric)

  @doc "What a deduplicated count counts, nil for every other metric."
  @spec deduplicated_count(t(), String.t()) :: String.t() | nil
  def deduplicated_count(overrides, metric),
    do: first_match(overrides.deduplicated_counts, metric)

  @spec change_mode(t(), String.t()) :: :difference | :percent
  def change_mode(overrides, metric) do
    if Enum.any?(overrides.difference_change, &(metric =~ &1)), do: :difference, else: :percent
  end

  @doc """
  The first family rule for the metric that has a live base, with the base and the text.
  """
  @spec family_rule(t(), String.t(), (String.t() -> boolean())) ::
          %{base: String.t(), text: String.t(), unit: String.t() | nil} | nil
  def family_rule(overrides, metric, live?) do
    Enum.find_value(overrides.rules, fn rule ->
      with true <- metric =~ rule.match,
           base when is_binary(base) <- find_base(rule, metric, live?) do
        text = rule.match |> Regex.replace(metric, rule.text) |> String.replace("{base}", base)
        %{base: base, text: text, unit: rule.unit}
      else
        _ -> nil
      end
    end)
  end

  defp find_base(rule, metric, live?) do
    rule.base
    |> Enum.map(&Regex.replace(rule.match, metric, &1))
    |> Enum.find(&(&1 != metric and live?.(&1)))
  end

  defp first_match(pairs, metric),
    do: Enum.find_value(pairs, fn {regex, value} -> if metric =~ regex, do: value end)

  defp pairs(section, value),
    do: Enum.map(@overrides[section], &{Regex.compile!(&1["match"]), &1[value]})
end

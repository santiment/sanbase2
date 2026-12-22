defmodule Sanbase.MCP2.Tools.DescribeMetrics do
  @moduledoc """
  Everything needed to use and interpret 1-5 metrics: what they measure, how to read
  them, unit, aggregations, interval and required selectors.

  With asset it also returns since when there is data, when it was last computed, and how
  the daily values were distributed over 90 days, 1 year, 3 years and all time. Compare a
  value with these bands to say whether it is high, typical or low for that asset.

  Use complete_selector to list the valid owner, label or label_fqn values of a metric
  that needs one, for example the exchanges of exchange_inflow_per_exchange. To find
  metrics use search_metrics.
  """

  use Anubis.Server.Component, type: :tool

  alias Sanbase.MCP2.AssetResolver
  alias Sanbase.MCP2.Catalog.Benchmarks
  alias Sanbase.MCP2.Catalog.MetricIndex
  alias Sanbase.MCP2.Catalog.SelectorValues
  alias Sanbase.MCP2.Error
  alias Sanbase.MCP2.Number
  alias Sanbase.MCP2.Query.Series
  alias Sanbase.MCP2.Response
  alias Sanbase.Metric

  require Logger

  @tool "describe_metrics"
  @max_metrics 5
  @default_limit 50
  @max_limit 100
  @max_variants_shown 8
  @asset_data_timeout 5_000
  @asset_data_concurrency 4
  @benchmark_columns ~w(horizon days min p10 p25 median mean p75 p90 max stddev)a

  def name(), do: @tool

  @impl true
  def annotations() do
    %{
      "title" => "Describe Metrics",
      "readOnlyHint" => true,
      "idempotentHint" => true,
      "destructiveHint" => false,
      "openWorldHint" => false
    }
  end

  schema do
    field(:metrics, {:list, :string},
      required: true,
      description: "1-5 metric names. Example: [\"mvrv_usd\"]"
    )

    field(:asset, :string,
      description:
        "Asset slug. Adds availability and the historical distribution for it. Example: bitcoin"
    )

    field(:include_benchmarks, :boolean,
      description: "Include the historical distribution when asset is set. Default: true"
    )

    embeds_one :complete_selector,
      description: "List the valid values of one selector field. Works with a single metric." do
      field(:field, :enum,
        type: :string,
        values: ~w(owner label label_fqn),
        required: true,
        description: "The selector field to list the values of"
      )

      field(:owner, :string, description: "Only labels of this owner. Example: binance")
      field(:prefix, :string, description: "Only values that start with this text")
    end

    field(:limit, :integer, description: "Selector values to return, 1-100. Default: 50")
    field(:offset, :integer, description: "Selector values to skip. Default: 0")
  end

  @impl true
  def execute(params, frame) do
    params = Map.reject(params, fn {_key, value} -> value in [nil, ""] end)
    entries = MetricIndex.visible_entries(frame.assigns.current_user.metric_access_level)

    with {:ok, metrics} <- validate_metrics(params.metrics),
         {:ok, slug, note} <- resolve_asset(params[:asset]),
         params = Map.put(params, :asset_note, note),
         {:ok, found, not_found} <- find_metrics(metrics, entries),
         {:ok, text} <- respond(found, not_found, slug, params, entries) do
      Response.ok(text, frame)
    else
      {:error, %Error{} = error} -> Response.error(error, frame)
    end
  end

  # Arguments

  defp validate_metrics(metrics) do
    metrics = metrics |> Enum.map(&(&1 |> String.trim() |> String.downcase())) |> Enum.uniq()

    if length(metrics) in 1..@max_metrics do
      {:ok, metrics}
    else
      invalid("metrics must have 1-#{@max_metrics} names, got #{length(metrics)}.")
    end
  end

  defp resolve_asset(nil), do: {:ok, nil, nil}
  defp resolve_asset(asset), do: AssetResolver.resolve(asset)

  defp find_metrics(metrics, entries) do
    by_name = Map.new(entries, &{&1.metric, &1})
    {found, not_found} = Enum.split_with(metrics, &Map.has_key?(by_name, &1))
    names = Map.keys(by_name)

    case {found, not_found} do
      {[], [first | _]} ->
        {:error,
         Error.permanent(
           :unknown_metric,
           "#{Enum.map_join(not_found, ", ", &inspect/1)} not found.",
           [did_you_mean(first, names)]
         )}

      _ ->
        {:ok, Enum.map(found, &Map.fetch!(by_name, &1)),
         Enum.map(not_found, &"- #{&1}. #{did_you_mean(&1, names)}")}
    end
  end

  defp did_you_mean(metric, names) do
    case Error.closest(metric, names, 3) do
      [] -> "Find the name with search_metrics."
      closest -> "Did you mean: #{Enum.join(closest, ", ")}?"
    end
  end

  defp invalid(message, hints \\ []),
    do: {:error, Error.permanent(:invalid_argument, message, hints)}

  defp respond([entry], [], slug, %{complete_selector: %{} = completion} = params, _entries),
    do: complete_selector(entry, slug, completion, params)

  defp respond(_found, _not_found, _slug, %{complete_selector: %{}}, _entries),
    do: invalid("complete_selector works with exactly one metric.")

  defp respond(found, not_found, slug, params, entries),
    do: {:ok, describe(found, not_found, slug, params, entries)}

  # Descriptions

  defp describe(found, not_found, slug, params, entries) do
    asset_data = asset_data(found, slug, params[:include_benchmarks] != false)
    names = MapSet.new(entries, & &1.metric)
    families = Enum.group_by(entries, & &1.family, & &1.metric)
    count = length(found)

    body =
      Enum.map(found, fn entry ->
        entry
        |> render_metric(names, families)
        |> Kernel.++(render_asset_data(entry, slug, asset_data))
        |> Enum.reject(&is_nil/1)
      end)

    not_found = if not_found != [], do: ["## not_found" | not_found], else: []

    Response.render(
      [
        @tool,
        "#{count} #{if count == 1, do: "metric", else: "metrics"}",
        slug && "asset=#{slug}"
      ],
      [body, not_found],
      [params[:asset_note]]
    )
  end

  defp render_metric(%{metric: metric, description: description} = entry, names, families) do
    {:ok, metadata} = Metric.metadata(metric)
    default_aggregation = Series.default_aggregation(metric)

    [
      "## #{metric} — #{entry.name}",
      if(entry.deprecated?, do: "deprecated: yes, prefer another metric"),
      if(not String.starts_with?(description.definition, description.summary),
        do: "summary: #{description.summary}"
      ),
      "definition: #{description.definition}",
      description.interpretation && "interpretation: #{description.interpretation}",
      "description_source: " <>
        Enum.join(Enum.reject([description.source, description.docs_url], &is_nil/1), " · "),
      "unit: #{description.unit || "not documented"}",
      description.unit_note && "unit note: #{description.unit_note}",
      render_additivity(description, default_aggregation),
      "change over time: as a " <>
        if(description.change_mode == :difference,
          do: "difference, the values can be zero or negative",
          else: "percentage"
        ),
      "default aggregation: #{default_aggregation} (valid: #{Enum.join(Series.valid_aggregations(metric), ", ")})",
      "min_interval: #{entry.min_interval}",
      render_mutability(metadata),
      render_selectors(entry),
      render_currency_pair(metric, names),
      render_variants(metric, Map.get(families, entry.family, []))
    ]
  end

  defp render_additivity(%{deduplicated: counts}, _aggregation) when is_binary(counts),
    do: "additive over time: no, it counts #{counts} and a sum counts the same ones repeatedly"

  defp render_additivity(_description, :sum), do: "additive over time: yes"
  defp render_additivity(_description, _aggregation), do: "additive over time: no"

  # Only the metrics of the registry have these fields
  defp render_mutability(metadata) do
    case {metadata[:can_mutate], metadata[:stabilization_period]} do
      {true, nil} -> "past values can change: yes"
      {true, period} -> "past values can change: yes, for #{period}"
      {false, _} -> "past values can change: no"
      {nil, _} -> nil
    end
  end

  defp render_selectors(entry) do
    accepted = Enum.map_join(entry.selectors, ", ", &selector_name/1)

    required =
      Enum.map_join(entry.required_selectors, ", ", fn alternatives ->
        Enum.map_join(alternatives, "|", &selector_name/1)
      end)

    completable =
      if extra_selectors(entry) != [],
        do: SelectorValues.completable_fields(entry.selectors, entry.required_selectors),
        else: []

    [
      "selectors: #{accepted}",
      if(required != "", do: " (required: #{required})"),
      if(completable != [],
        do: ". List the values with complete_selector: #{Enum.join(completable, ", ")}"
      )
    ]
    |> Enum.join()
  end

  # The tools call the slug selector asset
  defp selector_name(:slug), do: "asset"
  defp selector_name(selector), do: to_string(selector)

  defp extra_selectors(entry), do: Enum.reject(entry.required_selectors, &(&1 == [:slug]))

  defp render_currency_pair(metric, names) do
    pair = [metric <> "_usd", String.replace_suffix(metric, "_usd", "")]

    case Enum.find(pair, &(&1 != metric and &1 in names)) do
      nil -> nil
      other -> "differs from: #{other}, the same in another currency"
    end
  end

  defp render_variants(metric, family) do
    case family |> List.delete(metric) |> Enum.sort_by(&{String.length(&1), &1}) do
      [] ->
        nil

      variants ->
        shown = variants |> Enum.take(@max_variants_shown) |> Enum.join(", ")
        more = length(variants) - @max_variants_shown
        "variants: #{shown}" <> if(more > 0, do: " (+#{more} more)", else: "")
    end
  end

  # Asset data

  # A slow or failed query takes away its own line and not the whole answer.
  defp asset_data(_entries, nil, _benchmarks?), do: %{}

  defp asset_data(entries, slug, benchmarks?) do
    parts = if benchmarks?, do: [:availability, :benchmarks], else: [:availability]

    jobs =
      for entry <- entries, asset_only?(entry), part <- parts, do: {entry.metric, part}

    results =
      Sanbase.Parallel.map(jobs, fn {metric, part} -> load(part, metric, slug) end,
        max_concurrency: @asset_data_concurrency,
        timeout: @asset_data_timeout,
        on_timeout: :kill_task,
        request_context: Sanbase.RequestContext.current()
      )

    jobs |> Enum.zip(results) |> Map.new()
  end

  defp asset_only?(entry), do: :slug in entry.selectors and extra_selectors(entry) == []

  defp load(:availability, metric, slug) do
    with {:ok, first} <- Metric.first_datetime(metric, %{slug: slug}, []),
         {:ok, last} <- last_computed(first, metric, slug) do
      {:ok, {first, last}}
    end
  end

  defp load(:benchmarks, metric, slug), do: Benchmarks.get(metric, slug)

  defp last_computed(first, metric, slug) do
    if no_data?(first),
      do: {:ok, nil},
      else: Metric.last_datetime_computed_at(metric, %{slug: slug}, [])
  end

  # ClickHouse returns the epoch as the minimum of no rows
  defp no_data?(first), do: is_nil(first) or DateTime.to_unix(first) <= 0

  defp render_asset_data(_entry, nil, _asset_data), do: []

  defp render_asset_data(entry, slug, asset_data) do
    if asset_only?(entry) do
      availability = Map.fetch!(asset_data, {entry.metric, :availability})
      benchmarks = Map.get(asset_data, {entry.metric, :benchmarks})

      [
        render_availability(availability, entry, slug)
        | render_benchmarks(benchmarks, availability, entry, slug)
      ]
    else
      ["benchmarks: n/a (requires selector: #{render_extra_selectors(entry)})"]
    end
  end

  defp render_extra_selectors(entry) do
    case extra_selectors(entry) do
      [] ->
        Enum.map_join(entry.selectors, "|", &selector_name/1)

      extra ->
        Enum.map_join(extra, ", ", fn names -> Enum.map_join(names, "|", &selector_name/1) end)
    end
  end

  defp render_availability({:ok, {first, last}}, entry, slug) do
    if no_data?(first) do
      "availability (#{slug}): no data"
    else
      last = last && " · last computed #{format_minute(last)}"
      "availability (#{slug}): yes · first #{format_datetime(first, entry)}#{last}"
    end
  end

  defp render_availability(error, entry, slug) do
    log_failure("availability", entry.metric, slug, error)
    "availability (#{slug}): could not be loaded, retry later"
  end

  defp render_benchmarks(nil, _availability, _entry, _slug), do: []

  defp render_benchmarks({:ok, %{rows: []}}, {:ok, {first, _}}, _entry, _slug) do
    if no_data?(first),
      do: [],
      else: ["benchmarks: n/a (not enough daily values)"]
  end

  defp render_benchmarks({:ok, %{rows: []}}, _availability, _entry, _slug),
    do: ["benchmarks: n/a (not enough daily values)"]

  defp render_benchmarks({:ok, %{rows: rows} = benchmarks}, _availability, _entry, slug) do
    capped = if benchmarks.capped?, do: " · all_time is the last 10 years"

    [
      "benchmarks (#{slug}, daily values before #{benchmarks.anchor} UTC · distribution only#{capped}):",
      Enum.join(@benchmark_columns, ",")
      | Enum.map(rows, &render_benchmark_row/1)
    ]
  end

  defp render_benchmarks(error, _availability, entry, slug) do
    log_failure("benchmarks", entry.metric, slug, error)
    ["benchmarks: unavailable, retry later or pass include_benchmarks=false"]
  end

  defp render_benchmark_row(row) do
    Enum.map_join(@benchmark_columns, ",", fn
      :horizon -> row.horizon
      column -> row |> Map.fetch!(column) |> Number.format()
    end)
  end

  defp log_failure(part, metric, slug, error),
    do: Logger.warning("[MCP2] No #{part} of #{metric} for #{slug}: #{inspect(error)}")

  defp format_datetime(datetime, entry),
    do: if(entry.intraday?, do: format_minute(datetime), else: format_day(datetime))

  defp format_day(datetime), do: datetime |> DateTime.to_date() |> Date.to_iso8601()
  defp format_minute(datetime), do: Calendar.strftime(datetime, "%Y-%m-%dT%H:%MZ")

  # Selector completion

  defp complete_selector(entry, slug, completion, params) do
    limit = params[:limit] || @default_limit
    offset = params[:offset] || 0
    owner = completion[:owner]

    with :ok <- validate_page(limit, offset),
         :ok <- validate_completion(entry, completion.field, owner),
         {:ok, values} <- selector_values(entry.metric, completion.field, slug, owner) do
      prefix = String.downcase(completion[:prefix] || "")
      matching = Enum.filter(values, &String.starts_with?(String.downcase(&1), prefix))
      {:ok, render_completion(entry, slug, completion, {values, matching}, params)}
    end
  end

  defp validate_page(limit, offset) do
    cond do
      limit not in 1..@max_limit ->
        invalid("limit must be between 1 and #{@max_limit}, got #{limit}.")

      offset < 0 ->
        invalid("offset must be at least 0, got #{offset}.")

      true ->
        :ok
    end
  end

  defp validate_completion(entry, field, owner) do
    fields = SelectorValues.completable_fields(entry.selectors, entry.required_selectors)

    cond do
      field not in fields ->
        hint =
          if fields == [],
            do: "Its selectors: #{Enum.map_join(entry.selectors, ", ", &selector_name/1)}.",
            else: "Fields that can be completed: #{Enum.join(fields, ", ")}."

        invalid("#{entry.metric} has no selector field #{field} to complete.", [hint])

      owner && field != "label" ->
        invalid("owner narrows only the values of label, not of #{field}.")

      true ->
        :ok
    end
  end

  defp selector_values(metric, field, slug, owner) do
    case SelectorValues.list(metric, field, slug, owner) do
      {:ok, values} ->
        {:ok, values}

      error ->
        log_failure("#{field} values", metric, slug, error)

        {:error,
         Error.transient(:upstream_error, "Could not load the #{field} values of #{metric}.")}
    end
  end

  # The first value as an entry of the series argument, to copy from
  defp fetch_example(entry, slug, completion, value) do
    selector =
      %{"asset" => slug, completion.field => value}
      |> Map.merge(if(completion[:owner], do: %{"owner" => completion.owner}, else: %{}))

    series = Jason.encode!(%{"metric" => entry.metric, "selector" => selector})
    "in series of fetch_metrics: #{series}"
  end

  defp render_completion(entry, slug, completion, {values, matching}, params) do
    offset = params[:offset] || 0
    limit = params[:limit] || @default_limit
    page = Enum.slice(matching, offset, limit)
    total = length(matching)
    prefix = completion[:prefix]
    owner = completion[:owner]

    Response.render(
      [
        @tool,
        entry.metric,
        slug && "asset=#{slug}",
        owner && "owner=#{owner}",
        "completing #{completion.field}",
        prefix && "prefix #{inspect(prefix)}",
        "#{length(page)} of #{total}"
      ],
      [completion.field | page],
      [
        params[:asset_note],
        if(page != [] and slug != nil, do: fetch_example(entry, slug, completion, hd(page))),
        Response.next_offset(offset, length(page), total),
        if(values == [], do: "There is no data for this combination."),
        if(values != [] and matching == [],
          do: "None of the #{length(values)} values starts with the prefix."
        )
      ]
    )
  end
end

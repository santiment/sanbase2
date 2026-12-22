defmodule Sanbase.MCP2.Tools.ScreenAssets do
  @moduledoc """
  Which assets: filter and rank crypto assets by metrics. For example the stablecoins with
  the largest exchange inflows this week, or DeFi tokens with rising active addresses and a
  falling price.

  Every condition is a metric with a measure. level is the value over the window [from, to):
  use it for "largest" or "highest". change is the change from the window of the same length
  just before: use it for "fastest growing", "rising" or "falling".

  The result has one value per asset. For values over time use fetch_metrics, to find an
  asset by name use search_assets.
  """

  use Anubis.Server.Component, type: :tool

  alias Sanbase.MCP2.Catalog.AssetIndex
  alias Sanbase.MCP2.Catalog.MetricIndex
  alias Sanbase.MCP2.Csv
  alias Sanbase.MCP2.Error
  alias Sanbase.MCP2.Number
  alias Sanbase.MCP2.Query.Engine
  alias Sanbase.MCP2.Query.Measure
  alias Sanbase.MCP2.Query.Names
  alias Sanbase.MCP2.Query.Screen
  alias Sanbase.MCP2.Query.Universe
  alias Sanbase.MCP2.Response
  alias Sanbase.MCP2.TimeWindow

  @tool "screen_assets"
  @default_limit 20
  @max_limit 100
  @max_filters 5
  @max_columns 8
  @default_sort %{metric: "marketcap_usd"}
  @columns ~w(id metric measure agg unit window used_for eligible observed)
  @aggregations Enum.map(Names.aggregations(), &to_string/1)

  def name(), do: @tool

  @impl true
  def annotations() do
    %{
      "title" => "Screen Assets",
      "readOnlyHint" => true,
      "idempotentHint" => true,
      "destructiveHint" => false,
      "openWorldHint" => false
    }
  end

  schema do
    field(:from, :string,
      required: true,
      description:
        "Start of the window, included. ISO 8601 UTC or utc_now-<duration>. Example: utc_now-7d"
    )

    field(:to, :string,
      required: true,
      description: "End of the window, not included. Same formats as from. Example: utc_now"
    )

    embeds_one :universe,
      description:
        "Which assets to look at, all conditions have to hold. Default: all crypto assets" do
      field(:assets, {:list, :string}, description: "Only these assets, at most 200")
      field(:watchlist, :string, description: "Watchlist id or slug")

      field(:market_segments, {:list, :string},
        description: "Assets in any of these segments. Example: [\"Stablecoin\"]"
      )

      field(:ecosystems, {:list, :string},
        description: "Assets in any of these ecosystems. Example: [\"ethereum\"]"
      )

      field(:exchanges, {:list, :string},
        description: "Assets that trade on any of these exchanges. Example: [\"Binance\"]"
      )

      field(:asset_class, :enum,
        type: :string,
        values: ["erc20"],
        description: "Only tokens on Ethereum"
      )
    end

    field(:min_volume_usd, :float,
      description:
        "Only assets with at least this trading volume in the last 24h. Recommended for changes " <>
          "of price, which are extreme for assets that are hardly traded. Example: 1000000"
    )

    embeds_many :filters, description: "Conditions on metrics, at most 5" do
      field(:metric, :string, required: true, description: "Metric name")

      field(:measure, :enum,
        type: :string,
        values: ["level", "change"],
        description: "Default: level"
      )

      field(:operator, :enum,
        type: :string,
        values: ["greater_than", "less_than", "between", "outside"],
        required: true,
        description: "between and outside need threshold_max too"
      )

      field(:threshold, :float,
        required: true,
        description:
          "In the unit of the metric. For change in percent: 10 is +10%, -10 is a fall of 10%"
      )

      field(:threshold_max, :float, description: "The upper bound of between and outside")

      field(:aggregation, :enum,
        type: :string,
        values: @aggregations,
        description: "How the values in the window are combined. Default: the one of the metric"
      )

      field(:change_mode, :enum,
        type: :string,
        values: ["percent", "difference"],
        description: "Default: percent, or difference for metrics that can be negative"
      )
    end

    field(:filters_combinator, :enum,
      type: :string,
      values: ["and", "or"],
      description: "Whether all filters have to match or any of them. Default: and"
    )

    embeds_one :sort_by, description: "What to rank by. Default: market cap, highest first" do
      field(:metric, :string, required: true, description: "Metric name")

      field(:measure, :enum,
        type: :string,
        values: ["level", "change"],
        description: "Default: level"
      )

      field(:direction, :enum,
        type: :string,
        values: ["desc", "asc"],
        description: "Default: desc"
      )

      field(:aggregation, :enum, type: :string, values: @aggregations)
      field(:change_mode, :enum, type: :string, values: ["percent", "difference"])
    end

    embeds_many :columns,
      description:
        "More values to show for the returned assets, at most 8. The metrics of sort_by and " <>
          "filters are always shown" do
      field(:metric, :string, required: true, description: "Metric name")

      field(:measure, :enum,
        type: :string,
        values: ["level", "change"],
        description: "Default: level"
      )

      field(:aggregation, :enum, type: :string, values: @aggregations)
      field(:change_mode, :enum, type: :string, values: ["percent", "difference"])
    end

    field(:limit, :integer, description: "Assets to return, 1-100. Default: 20")
    field(:offset, :integer, description: "Assets to skip. Default: 0")
  end

  @impl true
  def execute(params, frame) do
    params = params |> clean() |> then(&Map.merge(%{limit: @default_limit, offset: 0}, &1))
    user = frame.assigns.current_user

    by_name =
      user.metric_access_level |> MetricIndex.visible_entries() |> Map.new(&{&1.metric, &1})

    with :ok <- validate(params),
         {:ok, {from, to}} <- TimeWindow.parse(params[:from], params[:to]),
         {:ok, spec} <- spec(params, by_name),
         {:ok, windows} <- windows(spec, from, to),
         {:ok, universe} <-
           Universe.resolve(params[:universe] || %{}, params[:min_volume_usd], user.id),
         {:ok, result} <- Screen.run(Enum.map(universe.assets, & &1.slug), windows, spec) do
      Response.ok(render(result, spec, windows, universe, {from, to}), frame)
    else
      {:error, %Error{} = error} -> Response.error(error, frame)
    end
  end

  # Clients can send the unused fields as null or empty
  defp clean(%{} = map) do
    map
    |> Map.new(fn {key, value} -> {key, clean(value)} end)
    |> Map.reject(fn {_key, value} -> value in [nil, "", []] or value == %{} end)
  end

  defp clean(list) when is_list(list), do: Enum.map(list, &clean/1)
  defp clean(value), do: value

  # Arguments

  defp validate(params) do
    cond do
      params.limit not in 1..@max_limit ->
        invalid("limit must be between 1 and #{@max_limit}, got #{params.limit}.")

      params.offset < 0 ->
        invalid("offset must be at least 0, got #{params.offset}.")

      length(params[:filters] || []) > @max_filters ->
        invalid("there can be at most #{@max_filters} filters.")

      length(params[:columns] || []) > @max_columns ->
        invalid("there can be at most #{@max_columns} columns.")

      true ->
        :ok
    end
  end

  defp invalid(message), do: {:error, Error.permanent(:invalid_argument, message)}

  defp spec(params, by_name) do
    sort = params[:sort_by] || @default_sort

    with {:ok, sort_measure} <- in_argument(Measure.parse(sort, by_name), "sort_by"),
         {:ok, filters} <- map_ok(params[:filters] || [], "filters", &parse_filter(&1, by_name)),
         {:ok, columns} <- map_ok(params[:columns] || [], "columns", &Measure.parse(&1, by_name)) do
      {:ok,
       %{
         sort: sort_measure,
         direction: if(sort[:direction] == "asc", do: :asc, else: :desc),
         filters: filters,
         combinator: params[:filters_combinator] || "and",
         columns: columns,
         limit: params.limit,
         offset: params.offset
       }}
    end
  end

  defp parse_filter(filter, by_name) do
    range? = filter.operator in ["between", "outside"]
    max = filter[:threshold_max]

    cond do
      range? and is_nil(max) ->
        invalid("#{filter.operator} needs threshold_max too.")

      range? and max < filter.threshold ->
        invalid("threshold_max must not be below threshold.")

      not range? and max != nil ->
        invalid("threshold_max works only with between and outside.")

      true ->
        with {:ok, measure} <- Measure.parse(filter, by_name) do
          {:ok,
           %{
             measure: measure,
             operator: filter.operator,
             threshold: filter.threshold,
             threshold_max: max
           }}
        end
    end
  end

  defp map_ok(specs, argument, fun) do
    specs
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {spec, position}, {:ok, acc} ->
      case in_argument(fun.(spec), "#{argument}[#{position}]") do
        {:ok, parsed} -> {:cont, {:ok, acc ++ [parsed]}}
        error -> {:halt, error}
      end
    end)
  end

  defp in_argument({:error, %Error{} = error}, argument),
    do: {:error, %{error | message: "#{argument}: #{error.message}"}}

  defp in_argument(result, _argument), do: result

  defp windows(spec, from, to) do
    spec
    |> measures()
    |> Enum.reduce_while({:ok, %{}}, fn measure, {:ok, acc} ->
      case Measure.windows(measure, from, to) do
        {:ok, windows} -> {:cont, {:ok, Map.put(acc, measure, windows)}}
        error -> {:halt, error}
      end
    end)
  end

  # In the order of the columns of the result
  defp measures(spec),
    do: Enum.uniq([spec.sort | Enum.map(spec.filters, & &1.measure)] ++ spec.columns)

  # Rendering

  defp render(result, spec, windows, universe, {from, to}) do
    page = Enum.slice(result.ranked, spec.offset, spec.limit)
    measures = spec |> measures() |> Enum.with_index(1)
    ranked = length(result.ranked)
    sort = spec.sort

    direction = if spec.direction == :desc, do: "highest first", else: "lowest first"

    Response.render(
      [
        @tool,
        "[#{TimeWindow.format_minute(from)}, #{TimeWindow.format_minute(to)}) UTC",
        "ranked by c1 (#{sort.entry.metric}, #{sort.measure}, #{sort.aggregation}), #{direction}",
        "#{length(page)} of #{ranked}"
      ],
      [
        "## columns",
        Csv.lines(@columns, Enum.map(measures, &column_row(&1, spec, windows, result))),
        "## data",
        "population: #{universe.description} · eligible #{length(universe.assets)} · " <>
          "matched #{result.matched} · ranked #{ranked}",
        render_rows(page, measures, result)
      ],
      universe.notes ++ notes(result, measures, spec, page, to)
    )
  end

  defp column_row({measure, index}, spec, windows, result) do
    column = Map.fetch!(result.columns, measure)
    %{current: current, previous: previous} = Map.fetch!(windows, measure)

    [
      "c#{index}",
      measure.entry.metric,
      measure.measure,
      measure.aggregation,
      unit(measure),
      format_period(current) <> if(previous, do: " vs #{format_period(previous)}", else: ""),
      used_for(measure, spec),
      column.eligible,
      Enum.count(column.values, fn {_slug, value} -> is_number(value) end)
    ]
  end

  defp unit(%{change_mode: :percent}), do: "pct"
  defp unit(%{aggregation: :count}), do: "number of values"

  defp unit(%{change_mode: :difference} = measure),
    do: "difference in #{measure.entry.description.unit}"

  defp unit(measure), do: measure.entry.description.unit

  defp format_period({from, to}), do: "[#{TimeWindow.format(from)}, #{TimeWindow.format(to)})"

  defp used_for(measure, spec) do
    filters = for %{measure: ^measure} = filter <- spec.filters, do: format_filter(filter)
    sort = if measure == spec.sort, do: ["sort"], else: []

    case sort ++ filters do
      [] -> "column"
      uses -> Enum.join(uses, "; ")
    end
  end

  defp format_filter(filter) do
    threshold = Number.format(filter.threshold)

    case filter.operator do
      "greater_than" -> "filter > #{threshold}"
      "less_than" -> "filter < #{threshold}"
      operator -> "filter #{operator} #{threshold} and #{Number.format(filter.threshold_max)}"
    end
  end

  defp render_rows([], _measures, _result), do: []

  defp render_rows(page, measures, result) do
    rows =
      for slug <- page do
        asset = AssetIndex.get(slug)

        values =
          for {measure, _index} <- measures do
            value = result.columns[measure].values[slug]
            if is_number(value), do: Number.significant(value)
          end

        [slug, asset.name, asset.ticker | values]
      end

    ids = for {_measure, index} <- measures, do: "c#{index}"
    Csv.lines(["slug", "name", "ticker" | ids], rows)
  end

  defp notes(result, measures, spec, page, to) do
    ranked = length(result.ranked)
    now = DateTime.utc_now()

    social? =
      Enum.any?(measures, fn {measure, _} -> Engine.social?(measure.entry.metric) end) and
        DateTime.diff(now, to, :hour) < 2

    [
      if(result.matched > ranked,
        do: "#{result.matched - ranked} matching assets have no value of c1 and are not ranked"
      ),
      if(Enum.any?(measures, fn {measure, _} -> measure.change_mode == :percent end),
        do:
          "a change in percent is empty when the value before was zero or negative. Such assets do not pass filters and are not ranked"
      ),
      if(social?,
        do:
          "social data of the last 2 hours is still arriving and can be revised for up to 12 hours"
      ),
      if(page == [] and spec.offset > 0 and ranked > 0,
        do: "offset #{spec.offset} is past the end, there are #{ranked} assets"
      ),
      Response.next_offset(spec.offset, length(page), ranked)
    ] ++ Enum.map(measures, &failure_note(&1, result))
  end

  defp failure_note({measure, index}, result) do
    case Map.fetch!(result.columns, measure) do
      %{error?: true} -> "c#{index} could not be loaded, retry later"
      %{failed: failed} when failed > 0 -> "c#{index} could not be loaded for #{failed} assets"
      _ -> nil
    end
  end
end

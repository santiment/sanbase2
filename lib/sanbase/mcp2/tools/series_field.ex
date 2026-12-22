defmodule Sanbase.MCP2.Tools.SeriesField do
  @moduledoc "The `series` argument, the same in all tools that take one."

  alias Sanbase.MCP2.Query.Names

  @doc "Defines the field in the schema of a tool."
  defmacro series_field(description) do
    aggregations = Enum.map(Names.aggregations(), &to_string/1)

    quote do
      embeds_many :series,
        required: true,
        description: unquote(description) do
        field(:metric, :string, required: true, description: "Metric name. Example: mvrv_usd")

        embeds_one :selector,
          required: true,
          description:
            "What the metric is about. describe_metrics lists the selectors a metric accepts" do
          field(:asset, :string, description: "Asset slug. Example: bitcoin")
          field(:assets, {:list, :string}, description: "Several assets, one series for each")
          field(:watchlist, :string, description: "Watchlist id or slug, one series per asset")

          field(:market_segments, {:list, :string},
            description: "Assets that are in any of these segments, one series per asset"
          )

          field(:ecosystem, :string,
            description: "Ecosystem name. One series per asset, or one for ecosystem_* metrics"
          )

          field(:text, :string,
            description:
              "Word or phrase, for social metrics such as social_volume_total. Example: etf approval"
          )

          field(:source, :string, description: "Social source, for social_active_users")
          field(:owner, :string, description: "Label owner. Example: binance")
          field(:label, :string, description: "Label. Example: centralized_exchange")
          field(:label_fqn, :string, description: "Full label name")
          field(:address, :string, description: "Blockchain address, for historical_balance")
          field(:contract_address, :string, description: "Contract address")
          field(:holders_count, :integer, description: "Number of top holders")
          field(:blockchain, :string, description: "Blockchain of the label")
        end

        field(:aggregation, :enum,
          type: :string,
          values: unquote(aggregations),
          description: "How the values in a bucket are combined. Default: the one of the metric"
        )

        field(:id, :string, description: "Column name in the result. Default: s1, s2, ...")
      end
    end
  end
end

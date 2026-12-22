defmodule Sanbase.Clickhouse.Exchanges do
  alias Sanbase.ClickhouseRepo, as: ClickhouseRepo
  alias Sanbase.Clickhouse.MetricAdapter.Registry

  import Sanbase.Metric.SqlQuery.Helper, only: [asset_id_filter: 2]

  @labeled_v2_table "labeled_intraday_metrics_v2"

  def top_exchanges_by_balance(%{slug: slug}, limit, _opts \\ []) when is_binary(slug) do
    case top_exchanges_by_balance_query(slug, limit) do
      {:error, _} = error ->
        error

      %Sanbase.Clickhouse.Query{} = query_struct ->
        ClickhouseRepo.query_transform(
          query_struct,
          fn [owner, label, balance, change_1d, change_7d, change_30d, first_seen_ts] ->
            first_seen_dt = if first_seen_ts, do: DateTime.from_unix!(first_seen_ts)

            %{
              owner: owner,
              label: label,
              balance: balance,
              balance_change1d: change_1d,
              balance_change7d: change_7d,
              balance_change30d: change_30d,
              datetime_of_first_transfer: first_seen_dt,
              days_since_first_transfer:
                if(first_seen_dt,
                  do: DateTime.diff(DateTime.utc_now(), first_seen_dt, :day) |> abs()
                )
            }
          end
        )
    end
  end

  @doc ~s"""
  The exchanges with the biggest positive balance of an asset, of those with an observed
  balance in the last `lookback_days` days.

  Unlike `top_exchanges_by_balance/3` it does not read the whole history and all labelled
  addresses, so it is fast for the big assets and for bitcoin, too. The blockchain of the
  asset must be one of `Sanbase.Clickhouse.ExchangeAddress.supported_blockchains/0`.

  `datetime` is the time of the last observed balance: without transfers there are no new
  observations. A change is nil when there is no observation in its period.
  """
  @spec recent_top_exchanges(String.t(), String.t(), pos_integer(), pos_integer()) ::
          {:ok, [map()]} | {:error, String.t()}
  def recent_top_exchanges(slug, blockchain, limit, lookback_days) do
    recent_top_exchanges_query(slug, blockchain, limit, lookback_days)
    |> ClickhouseRepo.query_transform(fn [owner, balance, change_1d, change_7d, change_30d, ts] ->
      %{
        owner: owner,
        balance: balance,
        balance_change1d: change_1d,
        balance_change7d: change_7d,
        balance_change30d: change_30d,
        datetime: DateTime.from_unix!(ts)
      }
    end)
  end

  def owners_by_slug_and_metric(metric, slug) do
    table = Map.get(Registry.table_map(), metric)

    case not is_nil(table) && table =~ "label" do
      true ->
        query_struct = owners_by_slug_and_metric_query(metric, slug)

        ClickhouseRepo.query_transform(query_struct, fn [owner] -> owner end)

      false ->
        {:error, "The provided metric #{metric} is not a label-based metric"}
    end
  end

  def labels_by_slug_metric_and_owner(metric, slug, owner) do
    table = Map.get(Registry.table_map(), metric)

    cond do
      # Rows in this table carry only the owner label, not the exchange type
      table == @labeled_v2_table ->
        {:error, "The labels of #{metric} cannot be listed"}

      not is_nil(table) && table =~ "label" ->
        query_struct = labels_by_slug_metric_and_owner_query(metric, slug, owner)

        ClickhouseRepo.query_transform(query_struct, fn [label] -> label end)

      true ->
        {:error, "The provided metric #{metric} is not a label-based metric"}
    end
  end

  # Private functions

  # This table has no owner column: the owner is the row's label
  defp owners_by_slug_and_metric_query(metric, slug) when is_binary(metric) do
    if Map.get(Registry.table_map(), metric) == @labeled_v2_table,
      do: owners_from_labels_query(metric, slug),
      else: owners_from_owner_column_query(metric, slug)
  end

  defp owners_from_labels_query(metric, slug) do
    params = %{
      metric: Map.get(Registry.name_to_metric_map(), metric),
      slug: slug
    }

    sql = """
    SELECT DISTINCT dictGet('labels_dict', 'value', label_id) AS owner
    FROM #{@labeled_v2_table}
    WHERE
      label_id IN (SELECT label_id FROM label_metadata WHERE key = 'owner') AND
      dt >= now() - INTERVAL 365 DAY AND
      metric_id = get_metric_id({{metric}})
      #{if slug, do: "AND asset_id = get_asset_id({{slug}})"}
    """

    Sanbase.Clickhouse.Query.new(sql, params)
  end

  defp owners_from_owner_column_query(metric, slug) do
    params = %{
      metric: Map.get(Registry.name_to_metric_map(), metric),
      slug: slug
    }

    sql = """
    SELECT DISTINCT owner
    FROM #{Map.get(Registry.table_map(), metric)}
    WHERE
      metric_id = get_metric_id({{metric}})
      #{if slug, do: "AND asset_id = get_asset_id({{slug}})"}
    """

    Sanbase.Clickhouse.Query.new(sql, params)
  end

  defp labels_by_slug_metric_and_owner_query(metric, slug, owner) do
    params = %{
      metric: Map.get(Registry.name_to_metric_map(), metric),
      slug: slug,
      owner: owner
    }

    sql = """
    SELECT DISTINCT label
    FROM #{Map.get(Registry.table_map(), metric)}
    WHERE
      metric_id = get_metric_id({{metric}})
      #{if slug, do: "AND asset_id = get_asset_id({{slug}})"}
      #{if owner, do: "AND owner = {{owner}}"}
    """

    Sanbase.Clickhouse.Query.new(sql, params)
  end

  defp recent_top_exchanges_query(slug, blockchain, limit, lookback_days) do
    sql = """
    SELECT
      dictGet(labels, 'value', label_id) AS owner,
      -- The table can have several versions of a row, the last computed one is the valid one
      argMax(value, (dt, computed_at)) AS balance,
      balance - argMinIfOrNull(value, (dt, -toUnixTimestamp(computed_at)), dt >= today() - INTERVAL 1 DAY) AS change_1d,
      balance - argMinIfOrNull(value, (dt, -toUnixTimestamp(computed_at)), dt >= today() - INTERVAL 7 DAY) AS change_7d,
      balance - argMinIfOrNull(value, (dt, -toUnixTimestamp(computed_at)), dt >= today() - INTERVAL 30 DAY) AS change_30d,
      toUnixTimestamp(max(dt)) AS last_observed
    FROM labeled_intraday_metrics_v2
    WHERE
      label_id IN (
        SELECT label_id
        FROM label_metadata
        WHERE key = 'owner' AND value IN (
          SELECT name
          FROM labeled_entities_names
          WHERE
            blockchain = {{blockchain}} AND
            label_id IN (
              SELECT label_id
              FROM label_metadata
              WHERE key IN ('centralized_exchange', 'decentralized_exchange')
            )
        )
      ) AND
      blockchain = {{blockchain}} AND
      #{asset_id_filter(%{slug: slug}, argument_name: "slug")} AND
      metric_id = dictGet(metrics_by_name, 'metric_id', 'combined_labeled_balance') AND
      dt >= today() - toIntervalDay({{lookback_days}})
    GROUP BY label_id
    HAVING balance > 0
    ORDER BY balance DESC
    LIMIT {{limit}}
    """

    params = %{slug: slug, blockchain: blockchain, limit: limit, lookback_days: lookback_days}

    Sanbase.Clickhouse.Query.new(sql, params)
  end

  defp top_exchanges_by_balance_query(slug, limit) do
    case Sanbase.Project.slug_to_blockchain(slug) do
      {:error, _} = error -> error
      blockchain -> do_top_exchanges_by_balance_query(slug, limit, blockchain)
    end
  end

  defp do_top_exchanges_by_balance_query(slug, limit, blockchain) do
    params = %{
      slug: slug,
      limit: limit,
      blockchain: blockchain
    }

    sql = """
    WITH address_hashes AS (
        SELECT
            cityHash64(address) AS address_hash, address,
            if(
                dictGet('labels', 'key', label_id) = 'centralized_exchange',
                'centralized_exchange',
                'decentralized_exchange'
            ) AS cex_or_dex_label
        FROM current_label_addresses
        WHERE blockchain = {{blockchain}}
            AND label_id IN (
                dictGet('default.labels_by_fqn', 'label_id', tuple('santiment/centralized_exchange:v1')),
                dictGet('default.labels_by_fqn', 'label_id', tuple('santiment/decentralized_exchange:v1'))
            )
    ),
    exchange_label_ids AS (
        SELECT label_id, cex_or_dex_label
        FROM current_label_addresses cla
        LEFT JOIN address_hashes ah USING address
        WHERE
            blockchain = {{blockchain}}
            AND label_id IN (SELECT label_id FROM label_metadata WHERE key = 'owner')
            AND cityHash64(address) IN (SELECT address_hash FROM address_hashes)
            AND dictGet('labels', 'value', label_id) != ''
    ),
    interesting_metrics AS (
        SELECT label_id, dt, value
        FROM labeled_intraday_metrics_v2
        WHERE
            label_id IN (SELECT label_id FROM exchange_label_ids)
            AND blockchain = {{blockchain}}
            AND #{asset_id_filter(%{slug: slug}, argument_name: "slug")}
            AND metric_id = dictGet(metrics_by_name, 'metric_id', 'combined_labeled_balance')
    ),
    all_balances AS (
        SELECT
            label_id,
            argMax(value, dt) AS latest_balance,
            argMinIfOrNull(value, dt, dt >= today() - INTERVAL 1 DAY) AS balance_1d,
            argMinIfOrNull(value, dt, dt >= today() - INTERVAL 7 DAY) AS balance_7d,
            argMinIfOrNull(value, dt, dt >= today() - INTERVAL 30 DAY) AS balance_30d,
            min(dt) AS first_seen
        FROM interesting_metrics
        GROUP BY label_id
    )
    SELECT DISTINCT
        dictGet(labels, 'value', all_balances.label_id) AS owner,
        exchange_label_ids.cex_or_dex_label,
        all_balances.latest_balance,
        all_balances.balance_1d - all_balances.latest_balance AS balance_change_1d,
        all_balances.balance_7d - all_balances.latest_balance AS balance_change_7d,
        all_balances.balance_30d - all_balances.latest_balance AS balance_change_30d,
        toUnixTimestamp(all_balances.first_seen) AS first_seen_ts
    FROM all_balances
    LEFT JOIN exchange_label_ids ON (exchange_label_ids.label_id = all_balances.label_id)
    ORDER BY latest_balance DESC
    LIMIT {{limit}}
    """

    Sanbase.Clickhouse.Query.new(sql, params)
  end
end

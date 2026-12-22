defmodule SanbaseWeb.Graphql.ExchangeMetricsApiTest do
  use SanbaseWeb.ConnCase, async: false

  import Mock
  import Sanbase.Factory
  import SanbaseWeb.Graphql.TestHelpers

  setup_with_mocks([
    {Sanbase.Clickhouse.ExchangeAddress, [:passthrough],
     exchange_addresses: fn _ ->
       {:ok,
        [
          %{address: "0x234", name: "Binance", is_dex: false},
          %{address: "0x789", name: "Binance", is_dex: false},
          %{address: "0x567", name: "Bitfinex", is_dex: false}
        ]}
     end},
    {
      Sanbase.Clickhouse.ExchangeAddress,
      [:passthrough],
      exchange_names: fn _, _ -> {:ok, ["Binance", "Bitfinex"]} end
    }
  ]) do
    []
  end

  setup do
    user = insert(:user)
    conn = setup_jwt_auth(build_conn(), user)
    infrastructure = committed_infrastructure("ETH")
    project = insert(:random_project, infrastructure: infrastructure)

    [
      exchange: "Binance",
      project: project,
      conn: conn,
      from: Timex.shift(Timex.now(), days: -10),
      to: Timex.now()
    ]
  end

  test "test all exchanges", context do
    query = ~s/{ allExchanges(slug: "ethereum") }/

    response =
      context.conn
      |> post("/graphql", query_skeleton(query, "allExchanges"))

    exchanges =
      json_response(response, 200)
      |> get_in(["data", "allExchanges"])

    assert Enum.sort(exchanges) == Enum.sort(["Binance", "Bitfinex"])
  end

  describe "top exchanges api" do
    test "get top exchanges by balance", context do
      query = top_exchanges_by_balance(context.project.slug, 10)
      dt = ~U[2024-05-01 00:00:00Z]
      now = DateTime.utc_now()

      rows = [
        [
          "binance",
          "santiment/centralized_exchange:v1",
          10_000.0,
          100.0,
          -300.0,
          1000.0,
          dt |> DateTime.to_unix()
        ],
        [
          "bitfinex",
          "santiment/centralized_exchange:v1",
          20_000.0,
          20.0,
          -600.0,
          12_000.0,
          dt |> DateTime.to_unix()
        ]
      ]

      Sanbase.Mock.prepare_mock2(&Sanbase.ClickhouseRepo.query/3, {:ok, %{rows: rows}})
      |> Sanbase.Mock.run_with_mocks(fn ->
        result = execute_query(context.conn, query, "topExchangesByBalance")

        assert %{
                 "label" => "santiment/centralized_exchange:v1",
                 "owner" => "binance",
                 "balance" => 10_000.0,
                 "balanceChange1d" => 100.0,
                 "balanceChange7d" => -300.0,
                 "balanceChange30d" => 1000.0,
                 "datetimeOfFirstTransfer" => DateTime.to_iso8601(dt),
                 "daysSinceFirstTransfer" => DateTime.diff(dt, now, :day) |> abs()
               } in result

        assert %{
                 "balance" => 20_000.0,
                 "balanceChange1d" => 20.0,
                 "balanceChange7d" => -600.0,
                 "balanceChange30d" => 12_000.0,
                 "datetimeOfFirstTransfer" => DateTime.to_iso8601(dt),
                 "daysSinceFirstTransfer" => DateTime.diff(dt, now, :day) |> abs(),
                 "label" => "santiment/centralized_exchange:v1",
                 "owner" => "bitfinex"
               } in result
      end)
    end

    test "a change is the latest balance minus the earlier one", context do
      test_pid = self()

      Sanbase.Mock.prepare_mock(Sanbase.ClickhouseRepo, :query, fn sql, _params, _opts ->
        send(test_pid, {:sql, sql})
        {:ok, %{rows: []}}
      end)
      |> Sanbase.Mock.run_with_mocks(fn ->
        query = top_exchanges_by_balance(context.project.slug, 10)
        assert execute_query(context.conn, query, "topExchangesByBalance") == []

        assert_received {:sql, sql}

        for period <- ~w(1d 7d 30d) do
          assert sql =~
                   "all_balances.latest_balance - all_balances.balance_#{period} AS balance_change_#{period}"
        end

        # The last computed version of a row is used
        assert sql =~ "argMax(value, (dt, computed_at)) AS latest_balance"
      end)
    end
  end

  describe "get label based metric owners" do
    test "returns owners for a label-based metric", context do
      rows = [["binance"], ["bitfinex"], ["kraken"]]

      Sanbase.Mock.prepare_mock2(&Sanbase.ClickhouseRepo.query/3, {:ok, %{rows: rows}})
      |> Sanbase.Mock.run_with_mocks(fn ->
        result =
          execute_query(
            context.conn,
            ~s|{ getLabelBasedMetricOwners(metric: "active_deposits_per_exchange") }|,
            "getLabelBasedMetricOwners"
          )

        assert Enum.sort(result) == ["binance", "bitfinex", "kraken"]
      end)
    end

    test "returns owners filtered by slug", context do
      rows = [["binance"], ["bitfinex"]]

      Sanbase.Mock.prepare_mock2(&Sanbase.ClickhouseRepo.query/3, {:ok, %{rows: rows}})
      |> Sanbase.Mock.run_with_mocks(fn ->
        result =
          execute_query(
            context.conn,
            ~s|{ getLabelBasedMetricOwners(metric: "active_deposits_per_exchange" slug: "bitcoin") }|,
            "getLabelBasedMetricOwners"
          )

        assert Enum.sort(result) == ["binance", "bitfinex"]
      end)
    end

    test "reads the owners of a metric without an owner column from its labels", context do
      test_pid = self()

      Sanbase.Mock.prepare_mock(Sanbase.ClickhouseRepo, :query, fn sql, _params, _opts ->
        send(test_pid, {:sql, sql})
        {:ok, %{rows: [["binance"]]}}
      end)
      |> Sanbase.Mock.run_with_mocks(fn ->
        result =
          execute_query(
            context.conn,
            ~s|{ getLabelBasedMetricOwners(metric: "labelled_historical_balance" slug: "bitcoin") }|,
            "getLabelBasedMetricOwners"
          )

        assert result == ["binance"]
        assert_received {:sql, sql}
        assert sql =~ "dictGet('labels_dict', 'value', label_id) AS owner"
        refute sql =~ "SELECT DISTINCT owner"
      end)
    end

    test "returns error for non-label-based metric", context do
      error_msg =
        execute_query_with_error(
          context.conn,
          ~s|{ getLabelBasedMetricOwners(metric: "exchange_inflow") }|,
          "getLabelBasedMetricOwners"
        )

      assert error_msg =~ "is not a label-based metric"
    end
  end

  describe "get label based metric labels" do
    test "returns labels for a label-based metric", context do
      rows = [["centralized_exchange"], ["decentralized_exchange"]]

      Sanbase.Mock.prepare_mock2(&Sanbase.ClickhouseRepo.query/3, {:ok, %{rows: rows}})
      |> Sanbase.Mock.run_with_mocks(fn ->
        result =
          execute_query(
            context.conn,
            ~s|{ getLabelBasedMetricLabels(metric: "active_deposits_per_exchange") }|,
            "getLabelBasedMetricLabels"
          )

        assert Enum.sort(result) == ["centralized_exchange", "decentralized_exchange"]
      end)
    end

    test "returns labels filtered by slug", context do
      rows = [["centralized_exchange"]]

      Sanbase.Mock.prepare_mock2(&Sanbase.ClickhouseRepo.query/3, {:ok, %{rows: rows}})
      |> Sanbase.Mock.run_with_mocks(fn ->
        result =
          execute_query(
            context.conn,
            ~s|{ getLabelBasedMetricLabels(metric: "active_deposits_per_exchange" slug: "bitcoin") }|,
            "getLabelBasedMetricLabels"
          )

        assert result == ["centralized_exchange"]
      end)
    end

    test "returns labels filtered by owner", context do
      rows = [["centralized_exchange"]]

      Sanbase.Mock.prepare_mock2(&Sanbase.ClickhouseRepo.query/3, {:ok, %{rows: rows}})
      |> Sanbase.Mock.run_with_mocks(fn ->
        result =
          execute_query(
            context.conn,
            ~s|{ getLabelBasedMetricLabels(metric: "active_deposits_per_exchange" owner: "binance") }|,
            "getLabelBasedMetricLabels"
          )

        assert result == ["centralized_exchange"]
      end)
    end

    test "returns labels filtered by both slug and owner", context do
      rows = [["centralized_exchange"]]

      Sanbase.Mock.prepare_mock2(&Sanbase.ClickhouseRepo.query/3, {:ok, %{rows: rows}})
      |> Sanbase.Mock.run_with_mocks(fn ->
        result =
          execute_query(
            context.conn,
            ~s|{ getLabelBasedMetricLabels(metric: "active_deposits_per_exchange" slug: "bitcoin" owner: "binance") }|,
            "getLabelBasedMetricLabels"
          )

        assert result == ["centralized_exchange"]
      end)
    end

    test "returns error for non-label-based metric", context do
      error_msg =
        execute_query_with_error(
          context.conn,
          ~s|{ getLabelBasedMetricLabels(metric: "exchange_inflow") }|,
          "getLabelBasedMetricLabels"
        )

      assert error_msg =~ "is not a label-based metric"
    end
  end

  defp top_exchanges_by_balance(slug, limit) do
    """
    {
      topExchangesByBalance(slug: "#{slug}" limit: #{limit}) {
        owner
        label
        balance
        balanceChange1d
        balanceChange7d
        balanceChange30d
        datetimeOfFirstTransfer
        daysSinceFirstTransfer
      }
    }
    """
  end
end

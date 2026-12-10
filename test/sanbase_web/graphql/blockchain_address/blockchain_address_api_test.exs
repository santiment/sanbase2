defmodule SanbaseWeb.Graphql.BlockchainAddressApiTest do
  use SanbaseWeb.ConnCase, async: false

  import Sanbase.Factory
  import SanbaseWeb.Graphql.TestHelpers

  setup do
    user = insert(:user)
    conn = setup_jwt_auth(build_conn(), user)
    eth_infrastructure = committed_infrastructure("ETH")

    %{
      user: user,
      conn: conn,
      eth_infrastructure: eth_infrastructure
    }
  end

  test "fetch blockchain address labels with getBlockchainAddressLabels API", context do
    rows = [["santiment/miner:v1", "Miner"], ["santiment/owner->Coinbase:v1", "owner->Coinbase"]]

    Sanbase.Mock.prepare_mock2(&Sanbase.ClickhouseRepo.query/3, {:ok, %{rows: rows}})
    |> Sanbase.Mock.run_with_mocks(fn ->
      result =
        get_blockchain_address_labels(context.conn)
        |> get_in(["data", "getBlockchainAddressLabels"])

      assert result == [
               %{
                 "humanReadableName" => "Miner",
                 "name" => "santiment/miner:v1",
                 "origin" => "santiment"
               },
               %{
                 "humanReadableName" => "owner->Coinbase",
                 "name" => "santiment/owner->Coinbase:v1",
                 "origin" => "santiment"
               }
             ]
    end)
  end

  test "fetch (create) a non-existing blockchain address", context do
    Mimic.stub(Sanbase.Clickhouse.Label, :get_address_labels, fn _, _ ->
      {:ok, %{}}
    end)

    result =
      blockchain_address(context.conn, %{
        address: "0x4efb548a2cb8f0af7c591cef21053f6875b5d38f",
        infrastructure: "ETH"
      })
      |> get_in(["data", "blockchainAddress"])

    assert result["address"] == "0x4efb548a2cb8f0af7c591cef21053f6875b5d38f"
    assert result["infrastructure"] == "ETH"
    assert result["labels"] == []
    assert result["notes"] == nil
  end

  test "fetch an existing blockchain address by id", context do
    Mimic.stub(Sanbase.Clickhouse.Label, :get_address_labels, fn _, _ ->
      {:ok, %{}}
    end)

    address_id =
      blockchain_address(context.conn, %{
        address: "0x4efb548a2cb8f0af7c591cef21053f6875b5d38f",
        infrastructure: "ETH"
      })
      |> get_in(["data", "blockchainAddress", "id"])

    result =
      blockchain_address(context.conn, %{id: address_id})
      |> get_in(["data", "blockchainAddress"])

    # The same address if fetched and a new one is not created
    assert result["id"] == address_id

    assert result["address"] == "0x4efb548a2cb8f0af7c591cef21053f6875b5d38f"
    assert result["infrastructure"] == "ETH"
    assert result["labels"] == []
    assert result["notes"] == nil
  end

  test "fetch an existing blockchain address by address and infrastructure",
       context do
    blockchain_address =
      insert(:blockchain_address,
        address: "0x4efb548a2cb8f0af7c591cef21053f6875b5d38f",
        infrastructure: context.eth_infrastructure
      )

    Mimic.stub(Sanbase.Clickhouse.Label, :get_address_labels, fn _, _ ->
      {:ok, %{}}
    end)

    result =
      blockchain_address(context.conn, %{
        address: "0x4efb548a2cb8f0af7c591cef21053f6875b5d38f",
        infrastructure: context.eth_infrastructure.code
      })
      |> get_in(["data", "blockchainAddress"])

    # The same address if fetched and a new one is not created
    assert result["id"] == blockchain_address.id
    assert result["address"] == "0x4efb548a2cb8f0af7c591cef21053f6875b5d38f"
    assert result["infrastructure"] == "ETH"
    assert result["labels"] == []
    assert result["notes"] == nil
  end

  test "an address without infrastructure returns an error", context do
    result =
      blockchain_address(context.conn, %{address: "0x4efb548a2cb8f0af7c591cef21053f6875b5d38f"})

    [error] = result["errors"]
    assert error["message"] =~ "infrastructure"
  end

  test "a null id falls back to the address and infrastructure", context do
    Mimic.stub(Sanbase.Clickhouse.Label, :get_address_labels, fn _, _ ->
      {:ok, %{}}
    end)

    result =
      blockchain_address_raw(
        context.conn,
        ~s|{id: null, address: "0x4efb548a2cb8f0af7c591cef21053f6875b5d38f", infrastructure: "ETH"}|
      )

    refute Map.has_key?(result, "errors")
    assert result["data"]["blockchainAddress"]["infrastructure"] == "ETH"
  end

  test "a null infrastructure returns an error", context do
    result =
      blockchain_address_raw(
        context.conn,
        ~s|{address: "0x4efb548a2cb8f0af7c591cef21053f6875b5d38f", infrastructure: null}|
      )

    [error] = result["errors"]
    assert error["message"] =~ "infrastructure"
  end

  test "a null address returns an error", context do
    result = blockchain_address_raw(context.conn, ~s|{address: null, infrastructure: "ETH"}|)

    [error] = result["errors"]
    assert error["message"] =~ "address"
  end

  test "a whitespace-only address returns an error", context do
    result = blockchain_address_raw(context.conn, ~s|{address: "   ", infrastructure: "ETH"}|)

    [error] = result["errors"]
    assert error["message"] =~ "address"
  end

  test "a null id with no other selector fields returns an error", context do
    result = blockchain_address_raw(context.conn, "{id: null}")

    [error] = result["errors"]
    assert error["message"] =~ "infrastructure"
  end

  describe "looking up an address without its id" do
    setup do
      Mimic.stub(Sanbase.Clickhouse.Label, :get_address_labels, fn _, _ -> {:ok, %{}} end)
      :ok
    end

    test "does not store a new address", context do
      result =
        blockchain_address_fields(
          context.conn,
          ~s|{address: "0x4efb548a2cb8f0af7c591cef21053f6875b5d38f", infrastructure: "ETH"}|,
          "address infrastructure notes labels { name } commentsCount"
        )

      assert result["data"]["blockchainAddress"] == %{
               "address" => "0x4efb548a2cb8f0af7c591cef21053f6875b5d38f",
               "infrastructure" => "ETH",
               "notes" => nil,
               "labels" => [],
               "commentsCount" => 0
             }

      assert Sanbase.Repo.aggregate(Sanbase.BlockchainAddress, :count) == 0
    end

    test "returns the stored address when it exists", context do
      insert(:blockchain_address,
        address: "0x4efb548a2cb8f0af7c591cef21053f6875b5d38f",
        infrastructure: context.eth_infrastructure,
        notes: "stored notes"
      )

      result =
        blockchain_address_fields(
          context.conn,
          ~s|{address: "0x4efb548a2cb8f0af7c591cef21053f6875b5d38f", infrastructure: "ETH"}|,
          "address notes"
        )

      assert result["data"]["blockchainAddress"]["notes"] == "stored notes"
      assert Sanbase.Repo.aggregate(Sanbase.BlockchainAddress, :count) == 1
    end

    test "a whitespace-only address returns an error", context do
      result =
        blockchain_address_fields(
          context.conn,
          ~s|{address: "   ", infrastructure: "ETH"}|,
          "address infrastructure"
        )

      [error] = result["errors"]
      assert error["message"] =~ "address"
      assert Sanbase.Repo.aggregate(Sanbase.BlockchainAddress, :count) == 0
    end

    test "stores the address when the id is requested through a fragment", context do
      query = """
      {
        blockchainAddress(selector: {address: "0x4efb548a2cb8f0af7c591cef21053f6875b5d38f", infrastructure: "ETH"}){
          ...AddressFields
        }
      }
      fragment AddressFields on BlockchainAddressDbStored { id address }
      """

      result = context.conn |> post("/graphql", query_skeleton(query)) |> json_response(200)

      assert is_integer(result["data"]["blockchainAddress"]["id"])
      assert Sanbase.Repo.aggregate(Sanbase.BlockchainAddress, :count) == 1
    end
  end

  defp blockchain_address_fields(conn, selector_str, fields) do
    query = """
    {
      blockchainAddress(selector: #{selector_str}){
        #{fields}
      }
    }
    """

    conn
    |> post("/graphql", query_skeleton(query))
    |> json_response(200)
  end

  defp blockchain_address_raw(conn, selector_str) do
    query = """
    {
      blockchainAddress(selector: #{selector_str}){
        id
        infrastructure
      }
    }
    """

    conn
    |> post("/graphql", query_skeleton(query))
    |> json_response(200)
  end

  defp blockchain_address(conn, selector) do
    query = """
    {
      blockchainAddress(selector: #{map_to_input_object_str(selector)}){
        id
        address
        infrastructure
        notes
        labels{ name }
      }
    }
    """

    conn
    |> post("/graphql", query_skeleton(query))
    |> json_response(200)
  end

  defp get_blockchain_address_labels(conn) do
    query = """
    {
      getBlockchainAddressLabels{
        name
        origin
        humanReadableName
      }
    }
    """

    conn
    |> post("/graphql", query_skeleton(query))
    |> json_response(200)
  end
end

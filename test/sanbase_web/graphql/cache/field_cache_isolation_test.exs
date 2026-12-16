defmodule SanbaseWeb.Graphql.FieldCacheIsolationTest do
  @moduledoc ~s"""
  Fields cached with `cache_resolve` must never serve one user's data to another.
  Each test makes the owner's request first, so their result is in the cache when the
  other caller asks.
  """
  use SanbaseWeb.ConnCase, async: false

  import Mockery
  import Sanbase.Factory
  import SanbaseWeb.Graphql.TestHelpers

  alias Sanbase.BlockchainAddress.BlockchainAddressUserPair

  setup do
    SanbaseWeb.Graphql.Cache.clear_all()
    :ok
  end

  test "the labels of an address in a private watchlist are not served to anyone else" do
    Mimic.stub(Sanbase.Clickhouse.Label, :get_address_labels, fn _, _ -> {:ok, %{}} end)

    owner = insert(:user)
    watchlist = insert(:watchlist, type: :blockchain_address, is_public: false, user: owner)

    {:ok, _} =
      Sanbase.UserList.update_user_list(owner, %{
        id: watchlist.id,
        list_items: [
          %{
            blockchain_address: %{address: "0x1", infrastructure: "ETH", labels: ["secret label"]}
          }
        ]
      })

    pair = Sanbase.Repo.get_by!(BlockchainAddressUserPair, user_id: owner.id)

    # The list item's id is the pair's id. Make an address with the same id, so the two
    # used to share a cache key.
    if is_nil(Sanbase.Repo.get(Sanbase.BlockchainAddress, pair.id)),
      do: insert(:blockchain_address, id: pair.id, address: "0x2")

    owner_query = """
    { watchlist(id: #{watchlist.id}) { listItems { blockchainAddress { labels { name } } } } }
    """

    assert %{
             "listItems" => [
               %{"blockchainAddress" => %{"labels" => [%{"name" => "secret label"}]}}
             ]
           } =
             execute(setup_jwt_auth(build_conn(), owner), owner_query, "watchlist")

    anonymous_query = "{ blockchainAddress(selector: {id: #{pair.id}}) { labels { name } } }"

    %{"labels" => labels} = execute(build_conn(), anonymous_query, "blockchainAddress")
    refute %{"name" => "secret label"} in labels
  end

  test "the SAN balance of a user is not served for an eth account with the same id" do
    owner = insert(:user, test_san_balance: 1000)

    other = insert(:user)

    Sanbase.Repo.insert!(%Sanbase.Accounts.EthAccount{
      id: owner.id,
      user_id: other.id,
      address: "0x#{owner.id}"
    })

    mock(Sanbase.InternalServices.Ethauth, :san_balance, {:ok, 5.0})

    assert %{"sanBalance" => 1000.0} =
             execute(
               setup_jwt_auth(build_conn(), owner),
               "{ currentUser { sanBalance } }",
               "currentUser"
             )

    assert %{"ethAccounts" => [%{"sanBalance" => 5.0}]} =
             execute(
               setup_jwt_auth(build_conn(), other),
               "{ currentUser { ethAccounts { sanBalance } } }",
               "currentUser"
             )
  end

  test "unsaved blockchain addresses do not share cached labels" do
    labels_by_address = %{
      "0xaaa" => [%{name: "label_a", origin: "santiment"}],
      "0xbbb" => [%{name: "label_b", origin: "santiment"}]
    }

    Mimic.stub(Sanbase.Clickhouse.Label, :get_address_labels, fn _infra, addresses ->
      {:ok, Map.take(labels_by_address, addresses)}
    end)

    query = fn address ->
      """
      { blockchainAddress(selector: {infrastructure: "ETH", address: "#{address}"}) { labels { name } } }
      """
    end

    assert %{"labels" => [%{"name" => "label_a"}]} =
             execute(build_conn(), query.("0xaaa"), "blockchainAddress")

    assert %{"labels" => [%{"name" => "label_b"}]} =
             execute(build_conn(), query.("0xbbb"), "blockchainAddress")
  end

  defp execute(conn, query, query_name) do
    conn
    |> post("/graphql", query_skeleton(query))
    |> json_response(200)
    |> get_in(["data", query_name])
  end
end

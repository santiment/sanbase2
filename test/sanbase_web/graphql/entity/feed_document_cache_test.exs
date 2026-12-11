defmodule SanbaseWeb.Graphql.FeedDocumentCacheTest do
  # Not async: storing in the document cache is switched on through global app env.
  use SanbaseWeb.ConnCase, async: false

  import Sanbase.Factory
  import SanbaseWeb.Graphql.TestHelpers

  @before_send SanbaseWeb.Graphql.AbsintheBeforeSend

  setup do
    # The document cache stores results only when API call exporting is enabled
    Application.put_env(@before_send, :api_call_exporting_enabled, true)
    on_exit(fn -> Application.delete_env(@before_send, :api_call_exporting_enabled) end)

    author = insert(:user, email: "author@example.com")
    post = insert(:published_post, user: author, published_at: DateTime.utc_now())

    %{author: author, post: post}
  end

  test "the votes of a user are not served to another user", context do
    voter = insert(:user)
    {:ok, _} = Sanbase.Vote.create(%{post_id: context.post.id, user_id: voter.id})

    query = """
    {
      getMostRecent(types: [INSIGHT], page: 1, pageSize: 10) {
        data { insight { votedAt votes { currentUserVotes } } }
      }
    }
    """

    assert [%{"votedAt" => voted_at, "votes" => %{"currentUserVotes" => 1}}] =
             insights(voter, query)

    assert is_binary(voted_at)

    assert [%{"votedAt" => nil, "votes" => %{"currentUserVotes" => 0}}] =
             insights(insert(:user), query)

    # And the result of a user who did not vote is not served to the voter
    assert [%{"votes" => %{"currentUserVotes" => 1}}] = insights(voter, query)
  end

  test "the email of the author is not served to another user", context do
    query = """
    {
      getMostRecent(types: [INSIGHT], page: 1, pageSize: 10) {
        data { insight { user { email } } }
      }
    }
    """

    assert [%{"user" => %{"email" => "author@example.com"}}] = insights(context.author, query)

    assert [%{"user" => %{"email" => other_email}}] = insights(insert(:user), query)
    assert other_email != "author@example.com"
  end

  test "a response without user-specific data is shared between users", context do
    query = """
    {
      getMostRecent(types: [INSIGHT], page: 1, pageSize: 10) {
        data { insight { id title } }
      }
    }
    """

    assert [%{"title" => title}] = insights(insert(:user), query)

    {:ok, _} =
      context.post |> Ecto.Changeset.change(title: "changed") |> Sanbase.Repo.update()

    assert [%{"title" => ^title}] = insights(insert(:user), query)
  end

  test "the views count of a moderator is not served to another user" do
    moderator = insert(:user)
    {:ok, _} = Sanbase.Accounts.UserRole.create(moderator.id, role(:san_moderator).id)
    Sanbase.Cache.clear_all()

    screener = insert(:screener, is_public: true)

    insert(:intercation,
      user: build(:user),
      entity_id: screener.id,
      entity_type: "watchlist",
      interaction_type: "view"
    )

    query = """
    {
      getMostRecent(types: [SCREENER], page: 1, pageSize: 10) {
        data { screener { views } }
      }
    }
    """

    assert [%{"views" => 1}] = entities(moderator, query, "screener")
    assert [%{"views" => views}] = entities(insert(:user), query, "screener")
    assert views != 1
  end

  test "the address notes of a user are not served to another user", context do
    watchlist =
      insert(:watchlist, type: :blockchain_address, is_public: true, user: context.author)

    {:ok, _} =
      Sanbase.UserList.update_user_list(context.author, %{
        id: watchlist.id,
        list_items: [
          %{blockchain_address: %{address: "0x1", infrastructure: "ETH", notes: "my note"}}
        ]
      })

    query = """
    {
      getMostRecent(types: [ADDRESS_WATCHLIST], page: 1, pageSize: 10) {
        data {
          addressWatchlist {
            listItems { blockchainAddress { currentUserAddressDetails { notes } } }
          }
        }
      }
    }
    """

    notes = fn user ->
      [%{"listItems" => [%{"blockchainAddress" => %{"currentUserAddressDetails" => details}}]}] =
        entities(user, query, "addressWatchlist")

      details["notes"]
    end

    assert notes.(context.author) == "my note"
    assert notes.(insert(:user)) != "my note"
  end

  test "the watchlist settings of a user are not served to another user", context do
    watchlist = insert(:watchlist, is_public: true, user: context.author)
    user = insert(:user)

    {:ok, _} =
      Sanbase.UserList.Settings.update_or_create_settings(watchlist.id, user.id, %{page_size: 77})

    query = """
    {
      getMostRecent(types: [PROJECT_WATCHLIST], page: 1, pageSize: 10) {
        data { projectWatchlist { settings { pageSize } } }
      }
    }
    """

    assert [%{"settings" => %{"pageSize" => 77}}] = entities(user, query, "projectWatchlist")

    assert [%{"settings" => %{"pageSize" => page_size}}] =
             entities(insert(:user), query, "projectWatchlist")

    assert page_size != 77
  end

  defp insights(user, query), do: entities(user, query, "insight")

  defp entities(user, query, type) do
    setup_jwt_auth(build_conn(), user)
    |> post("/graphql", query_skeleton(query))
    |> json_response(200)
    |> get_in(["data", "getMostRecent", "data"])
    |> Enum.map(& &1[type])
  end
end

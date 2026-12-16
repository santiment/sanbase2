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

    query = feed_query("insight { votes { currentUserVotes } }")

    assert [%{"votes" => %{"currentUserVotes" => 1}}] = insights(voter, query)
    assert [%{"votes" => %{"currentUserVotes" => 0}}] = insights(insert(:user), query)
    # And the result of a user who did not vote is not served to the voter
    assert [%{"votes" => %{"currentUserVotes" => 1}}] = insights(voter, query)
  end

  test "the voted at of a user is not served to another user", context do
    voter = insert(:user)
    {:ok, _} = Sanbase.Vote.create(%{post_id: context.post.id, user_id: voter.id})

    query = feed_query("insight { votedAt }")

    assert [%{"votedAt" => voted_at}] = insights(voter, query)
    assert is_binary(voted_at)
    assert [%{"votedAt" => nil}] = insights(insert(:user), query)
    assert [%{"votedAt" => ^voted_at}] = insights(voter, query)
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

  @title_query """
  {
    getMostRecent(types: [INSIGHT], page: 1, pageSize: 10) {
      data { insight { id title } }
    }
  }
  """

  test "a logged-in user's response is served from the cache only to that user", context do
    user = insert(:user)
    assert [%{"title" => title}] = insights(user, @title_query)

    change_title(context.post)

    # The same user is served from the cache, another user is not
    assert [%{"title" => ^title}] = insights(user, @title_query)
    assert [%{"title" => "changed"}] = insights(insert(:user), @title_query)
  end

  test "anonymous users share the cached response", context do
    assert [%{"title" => title}] = insights(nil, @title_query)

    change_title(context.post)

    assert [%{"title" => ^title}] = insights(nil, @title_query)
    # A logged-in user does not get the anonymous response
    assert [%{"title" => "changed"}] = insights(insert(:user), @title_query)
  end

  test "the private entities of a user are not served to another user" do
    query = """
    {
      getMostVoted(types: [PROJECT_WATCHLIST], currentUserDataOnly: true, page: 1, pageSize: 10) {
        data { projectWatchlist { id name } }
      }
    }
    """

    owner = insert(:user)
    watchlist = insert(:watchlist, is_public: false, user: owner, name: "owner's private list")
    {:ok, _} = Sanbase.Vote.create(%{watchlist_id: watchlist.id, user_id: owner.id})

    # The first request caches the root field. Later requests skip the root resolver,
    # which used to be the only place keeping the response out of the shared cache.
    assert [] = entities(insert(:user), query, "projectWatchlist", "getMostVoted")

    assert [%{"name" => "owner's private list"}] =
             entities(owner, query, "projectWatchlist", "getMostVoted")

    assert [] = entities(insert(:user), query, "projectWatchlist", "getMostVoted")
  end

  test "the email of the author is shown to the author after another user's request", context do
    query = """
    {
      getMostRecent(types: [INSIGHT], page: 1, pageSize: 10) {
        data { insight { user { email } } }
      }
    }
    """

    assert [%{"user" => %{"email" => other_email}}] = insights(insert(:user), query)
    assert other_email != "author@example.com"

    assert [%{"user" => %{"email" => "author@example.com"}}] = insights(context.author, query)
  end

  test "a request with a shared access token is neither served from nor stored in the cache",
       context do
    token = shared_access_token()

    assert [%{"title" => _}] = insights(nil, @title_query)
    change_title(context.post, "changed once")

    # Not read from the cache
    assert [%{"title" => "changed once"}] = insights(nil, @title_query, token)
    change_title(context.post, "changed twice")

    # Not stored either: the anonymous entry is still the first one
    assert [%{"title" => title}] = insights(nil, @title_query)
    refute title == "changed once"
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

    regular_user = insert(:user)
    assert [%{"views" => views}] = entities(regular_user, query, "screener")
    assert views != 1

    # Becoming a moderator misses the user's previous non-moderator document cache entry
    {:ok, _} = Sanbase.Accounts.UserRole.create(regular_user.id, role(:san_moderator).id)
    Sanbase.Cache.clear(:get_san_moderator_ids)

    assert [%{"views" => 1}] = entities(regular_user, query, "screener")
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

    # The settings of the same user are still served from the field cache
    {:ok, _} =
      Sanbase.UserList.Settings.update_or_create_settings(watchlist.id, user.id, %{page_size: 88})

    assert [%{"settings" => %{"pageSize" => 77}}] = entities(user, query, "projectWatchlist")
  end

  defp feed_query(selection) do
    "{ getMostRecent(types: [INSIGHT], page: 1, pageSize: 10) { data { #{selection} } } }"
  end

  defp change_title(post, title \\ "changed") do
    {:ok, _} = post |> Ecto.Changeset.change(title: title) |> Sanbase.Repo.update()
  end

  defp shared_access_token() do
    owner = insert(:user)
    insert(:subscription_pro_sanbase, user: owner, stripe_id: "test stripe id")

    chart = insert(:chart_configuration, user: owner, is_public: true, metrics: [])

    query = """
    { getChartConfigurationSharedAccessToken(chartConfigurationId: #{chart.id}) { uuid } }
    """

    setup_jwt_auth(build_conn(), owner)
    |> post("/graphql", query_skeleton(query))
    |> json_response(200)
    |> get_in(["data", "getChartConfigurationSharedAccessToken", "uuid"])
  end

  defp insights(user, query, shared_access_token \\ nil),
    do: entities(user, query, "insight", "getMostRecent", shared_access_token)

  defp entities(user, query, type, query_name \\ "getMostRecent", shared_access_token \\ nil) do
    conn = if user, do: setup_jwt_auth(build_conn(), user), else: build_conn()

    conn =
      if shared_access_token,
        do:
          put_req_header(
            conn,
            "x-sharedaccess-authorization",
            "SharedAccessToken #{shared_access_token}"
          ),
        else: conn

    # Each request in its own process, as in production. In the test process, the
    # do-not-cache flags one request sets would still be set for the next one.
    fn -> conn |> post("/graphql", query_skeleton(query)) |> json_response(200) end
    |> Task.async()
    |> Task.await()
    |> get_in(["data", query_name, "data"])
    |> Enum.map(& &1[type])
  end
end

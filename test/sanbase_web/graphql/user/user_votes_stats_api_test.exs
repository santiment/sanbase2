defmodule SanbaseWeb.Graphql.UserVotesStatsApiTest do
  use SanbaseWeb.ConnCase, async: true

  import SanbaseWeb.Graphql.TestHelpers
  import Sanbase.Factory

  setup do
    author = insert(:user)
    voter = insert(:user)
    other_voter = insert(:user)

    %{
      author: author,
      voter: voter,
      other_voter: other_voter,
      author_conn: setup_jwt_auth(build_conn(), author),
      voter_conn: setup_jwt_auth(build_conn(), voter)
    }
  end

  defp vote(user, attrs) do
    {:ok, vote} = Sanbase.Vote.create(Map.put(attrs, :user_id, user.id))
    vote
  end

  defp vote_n_times(user, attrs, n), do: for(_ <- 1..n, do: vote(user, attrs))

  defp current_user_votes_stats(conn) do
    query = """
    {
      currentUser {
        votesStats {
          insightVotes watchlistVotes chartConfigurationVotes alertVotes
          dashboardVotes queryVotes totalVotes
        }
      }
    }
    """

    conn
    |> post("/graphql", query_skeleton(query))
    |> json_response(200)
    |> get_in(["data", "currentUser", "votesStats"])
  end

  defp public_user_votes_stats(user) do
    query = """
    {
      getUser(selector: { id: #{user.id} }) {
        votesStats { insightVotes totalVotes }
      }
    }
    """

    build_conn()
    |> post("/graphql", query_skeleton(query))
    |> json_response(200)
    |> get_in(["data", "getUser", "votesStats"])
  end

  @zero_stats %{
    "insightVotes" => 0,
    "watchlistVotes" => 0,
    "chartConfigurationVotes" => 0,
    "alertVotes" => 0,
    "dashboardVotes" => 0,
    "queryVotes" => 0,
    "totalVotes" => 0
  }

  test "a user with no entities and no votes has all zeros", %{author_conn: conn} do
    assert current_user_votes_stats(conn) == @zero_stats
  end

  test "votes received on each entity type are counted per type", context do
    %{author: author, voter: voter, other_voter: other_voter} = context

    insight = insert(:published_post, user: author)
    watchlist = insert(:watchlist, user: author)
    chart_configuration = insert(:chart_configuration, user: author)
    user_trigger = insert(:user_trigger, user: author)
    dashboard = insert(:dashboard, user: author)
    query = insert(:query, user: author)

    vote_n_times(voter, %{post_id: insight.id}, 3)
    vote(other_voter, %{post_id: insight.id})
    vote_n_times(voter, %{watchlist_id: watchlist.id}, 2)
    vote(voter, %{chart_configuration_id: chart_configuration.id})
    vote_n_times(other_voter, %{user_trigger_id: user_trigger.id}, 4)
    vote(voter, %{dashboard_id: dashboard.id})
    vote_n_times(voter, %{query_id: query.id}, 5)

    assert current_user_votes_stats(context.author_conn) == %{
             "insightVotes" => 4,
             "watchlistVotes" => 2,
             "chartConfigurationVotes" => 1,
             "alertVotes" => 4,
             "dashboardVotes" => 1,
             "queryVotes" => 5,
             "totalVotes" => 17
           }
  end

  test "votes the user gave to others' entities are not counted", context do
    %{voter: voter, author: author} = context

    insight = insert(:published_post, user: author)
    dashboard = insert(:dashboard, user: author)

    vote_n_times(voter, %{post_id: insight.id}, 3)
    vote(voter, %{dashboard_id: dashboard.id})

    assert current_user_votes_stats(context.voter_conn) == @zero_stats
  end

  test "one vote changes only the stat for its entity type", context do
    %{author: author, voter: voter} = context

    insight = insert(:published_post, user: author)
    _watchlist = insert(:watchlist, user: author)

    vote(voter, %{post_id: insight.id})

    assert current_user_votes_stats(context.author_conn) ==
             Map.merge(@zero_stats, %{"insightVotes" => 1, "totalVotes" => 1})
  end

  test "votes the user gave to their own entities are counted", context do
    # Matches the votes.totalVotes of each entity, which includes the owner's votes
    %{author: author, voter: voter} = context

    insight = insert(:published_post, user: author)

    vote_n_times(author, %{post_id: insight.id}, 2)
    vote(voter, %{post_id: insight.id})

    assert current_user_votes_stats(context.author_conn) ==
             Map.merge(@zero_stats, %{"insightVotes" => 3, "totalVotes" => 3})
  end

  test "votes on deleted or hidden entities are not counted", context do
    %{author: author, voter: voter} = context

    visible = insert(:published_post, user: author)
    deleted = insert(:published_post, user: author, is_deleted: true)
    hidden = insert(:published_post, user: author, is_hidden: true)
    deleted_watchlist = insert(:watchlist, user: author, is_deleted: true)
    hidden_dashboard = insert(:dashboard, user: author, is_hidden: true)

    vote(voter, %{post_id: visible.id})
    vote_n_times(voter, %{post_id: deleted.id}, 2)
    vote_n_times(voter, %{post_id: hidden.id}, 3)
    vote(voter, %{watchlist_id: deleted_watchlist.id})
    vote(voter, %{dashboard_id: hidden_dashboard.id})

    assert current_user_votes_stats(context.author_conn) ==
             Map.merge(@zero_stats, %{"insightVotes" => 1, "totalVotes" => 1})
  end

  test "votes on other users' entities are not counted", context do
    %{author: author, voter: voter} = context

    other_insight = insert(:published_post)
    own_insight = insert(:published_post, user: author)

    vote_n_times(voter, %{post_id: other_insight.id}, 5)
    vote(voter, %{post_id: own_insight.id})

    assert current_user_votes_stats(context.author_conn) ==
             Map.merge(@zero_stats, %{"insightVotes" => 1, "totalVotes" => 1})
  end

  test "getUser returns the votes the user received", context do
    %{author: author, voter: voter} = context

    insight = insert(:published_post, user: author)
    vote_n_times(voter, %{post_id: insight.id}, 2)

    assert public_user_votes_stats(author) == %{"insightVotes" => 2, "totalVotes" => 2}
    assert public_user_votes_stats(voter) == %{"insightVotes" => 0, "totalVotes" => 0}
  end
end

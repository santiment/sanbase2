defmodule Sanbase.MCP2.ServerTest do
  @moduledoc "Who can reach `/mcp2`, both protocol eras, and what is recorded for a call."
  use SanbaseWeb.ConnCase, async: false

  import Sanbase.Factory
  import Sanbase.MCP2.TestHelpers

  alias Sanbase.MCP.ToolInvocation

  @moduletag capture_log: true

  defp invocations(user),
    do: ToolInvocation.list_invocations([]) |> Enum.filter(&(&1.user_id == user.id))

  describe "access" do
    test "a @santiment.net user lists and calls the tools" do
      auth = authorization(insert(:user, email: "Team@Santiment.net"))

      assert %{"result" => %{"tools" => tools}} = rpc("tools/list", %{}, auth)

      assert Enum.map(tools, & &1["name"]) |> Enum.sort() == [
               "describe_metrics",
               "fetch_metrics",
               "get_asset_profile",
               "get_social_trends",
               "screen_assets",
               "search_assets",
               "search_metrics",
               "show_chart"
             ]

      assert Enum.all?(tools, &(&1["annotations"]["readOnlyHint"] == true))
      assert {:ok, _} = call_tool("search_metrics", %{}, auth)
    end

    test "other users cannot list or call anything" do
      for email <- [
            "user@example.com",
            "user@santiment.net.example.com",
            "x@notsantiment.net",
            nil
          ] do
        auth = authorization(insert(:user, email: email))

        for {method, params} <- [
              {"tools/list", %{}},
              {"tools/call", %{"name" => "search_metrics", "arguments" => %{}}}
            ] do
          response = rpc(method, params, auth)
          refute Map.has_key?(response, "result")
          assert inspect(response["error"]) =~ "only to Santiment team members"
        end
      end
    end

    test "a superuser without a team email is refused" do
      auth = authorization(insert(:user, email: "root@example.com", is_superuser: true))
      assert %{"error" => _} = rpc("tools/list", %{}, auth)
    end

    test "without credentials calls get a 401 and lists are refused" do
      params = %{"name" => "search_metrics", "arguments" => %{}}

      assert post_rpc("tools/call", params, nil).status == 401
      assert %{"error" => _} = rpc("tools/list", %{}, nil)
    end

    test "a user banned from MCP is refused" do
      auth = authorization(insert(:user, email: "banned@santiment.net", is_mcp_banned: true))
      assert %{"error" => _} = rpc("tools/list", %{}, auth)
    end
  end

  test "the session based protocol works too, and a ban applies during the session" do
    user = insert(:user, email: "team@santiment.net")
    auth = authorization(user)
    session_id = start_session(auth)
    params = %{"name" => "search_metrics", "arguments" => %{"query" => "price_usd"}}

    assert %{"result" => %{"isError" => false}} =
             session_rpc("tools/call", params, auth, session_id)

    user |> Ecto.Changeset.change(is_mcp_banned: true) |> Sanbase.Repo.update!()
    assert %{"error" => _} = session_rpc("tools/call", params, auth, session_id)
  end

  describe "tracking" do
    setup do
      user = insert(:user, email: "team@santiment.net")
      %{user: user, auth: authorization(user)}
    end

    test "records successful and failed calls as mcp2", %{user: user, auth: auth} do
      {:ok, _} = call_tool("search_metrics", %{"query" => "price"}, auth)
      {:error, _} = call_tool("search_metrics", %{"limit" => 0}, auth)

      assert [failed, ok] = Enum.sort_by(invocations(user), & &1.is_successful)

      assert %{is_successful: true, server: "mcp2", tool_name: "search_metrics"} = ok
      assert ok.params == %{"query" => "price"}
      assert ok.response_size_bytes > 0
      assert %{is_successful: false, server: "mcp2"} = failed
      assert failed.error_message =~ "limit must be between"
    end

    test "v2 calls do not use up the /mcp rate limit", %{user: user, auth: auth} do
      {:ok, before} = ToolInvocation.check_rate_limit(user.id, :free)
      {:ok, _} = call_tool("search_metrics", %{}, auth)
      assert {:ok, ^before} = ToolInvocation.check_rate_limit(user.id, :free)
    end

    test "an unknown tool is a protocol error", %{auth: auth} do
      assert %{"error" => _} = rpc("tools/call", %{"name" => "nope", "arguments" => %{}}, auth)
    end
  end
end

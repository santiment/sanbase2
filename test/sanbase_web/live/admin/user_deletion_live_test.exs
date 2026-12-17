defmodule SanbaseWeb.Admin.UserDeletionLiveTest do
  use SanbaseWeb.ConnCase, async: false

  @moduletag capture_log: true

  import Mock
  import Phoenix.LiveViewTest
  import Sanbase.Factory

  alias Sanbase.Accounts.Deletion
  alias Sanbase.Accounts.{User, UserRole}
  alias Sanbase.Repo
  alias Sanbase.UserDeletionStub

  setup do
    UserDeletionStub.setup_stub()
    %{user: insert(:user, email: "to-delete@example.com")}
  end

  defp admin_conn(role_name) do
    admin = insert(:user, email: "admin#{System.unique_integer([:positive])}@santiment.net")
    {:ok, _} = UserRole.create(admin.id, role(role_name).id)
    {:ok, tokens} = SanbaseWeb.Guardian.get_jwt_tokens(admin)
    Plug.Test.init_test_session(build_conn(), tokens)
  end

  defp open(user, role_name \\ :admin_panel_editor) do
    Deletion.subscribe(user.id)
    {:ok, view, _html} = live(admin_conn(role_name), "/admin/user_deletions/#{user.id}")
    view
  end

  defp start(view, text) do
    view |> form("#delete-user-form", confirm: %{text: text}) |> render_change()
    view |> form("#delete-user-form", confirm: %{text: text}) |> render_submit()
  end

  # When the run is over, its last message is in the queue of the page too
  defp wait_for(view, status) do
    assert_receive {:user_deletion, %{status: ^status}}, 10_000

    for pid <- Task.Supervisor.children(Sanbase.TaskSupervisor) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 10_000
    end

    _ = :sys.get_state(view.pid)
  end

  test "deletes the user after a typed confirmation and shows every step", %{user: user} do
    view = open(user)

    assert has_element?(view, "#delete-user-button[disabled]")
    start(view, "someone-else@example.com")
    assert has_element?(view, "#delete-user-button[disabled]")
    refute_received {:user_deletion, _}

    start(view, "To-Delete@example.com ")
    wait_for(view, "completed")

    assert has_element?(view, "#deletion-completed")
    assert has_element?(view, "#manual-cleanup")
    refute Repo.get(User, user.id)

    for key <- Deletion.Steps.keys() do
      assert has_element?(view, "#step-#{key}[data-status=done]")
    end

    assert has_element?(view, "#step-posthog-result", "Deleted")
    assert has_element?(view, "#step-images[data-outcome=nothing_found]")
    assert has_element?(view, "#step-images-result", "Nothing found")

    # Still there for whoever opens it later
    {:ok, view, _} = live(admin_conn(:admin_panel_viewer), "/admin/user_deletions/#{user.id}")
    assert has_element?(view, "#deletion-completed")

    {:ok, view, _} = live(admin_conn(:admin_panel_viewer), "/admin/user_deletions")
    assert has_element?(view, "#user-deletions a[href='/admin/user_deletions/#{user.id}']")
  end

  test "shows the step that is running", %{user: user} do
    test_pid = self()

    UserDeletionStub.stub(%{
      posthog: fn _ ->
        send(test_pid, {:in_posthog, self()})

        receive do
          :continue -> :default
        end
      end
    })

    view = open(user)
    start(view, user.email)

    assert_receive {:in_posthog, pid}, 10_000
    _ = :sys.get_state(view.pid)
    assert has_element?(view, "#step-stripe[data-status=done]")
    assert has_element?(view, "#step-posthog[data-status=running]", "Deleting from PostHog…")
    assert has_element?(view, "#step-postgres[data-status=pending]")

    send(pid, :continue)
    wait_for(view, "completed")
    assert has_element?(view, "#deletion-completed")
  end

  test "a failed step can be retried", %{user: user} do
    UserDeletionStub.stub(%{posthog: {500, %{}}})
    view = open(user)
    start(view, user.email)
    wait_for(view, "needs_attention")

    assert has_element?(view, "#deletion-needs-attention")
    assert has_element?(view, "#step-posthog[data-status=failed]", "HTTP 500")
    assert has_element?(view, "#step-posthog-result", "Error")
    assert has_element?(view, "#step-postgres[data-status=pending]")

    UserDeletionStub.stub(%{})
    view |> element("#continue-deletion") |> render_click()
    wait_for(view, "completed")
    assert has_element?(view, "#deletion-completed")
  end

  test "images that S3 refuses are deferred and can be deleted later", %{user: user} do
    post = insert(:post, user: user)

    Repo.insert!(%Sanbase.Insight.PostImage{
      file_name: "chart.png",
      content_hash: "abc",
      hash_algorithm: "SHA256",
      image_url: "https://test-images.s3.amazonaws.com/abc_chart.png",
      post_id: post.id
    })

    refused = {:error, "S3 responded with HTTP 403"}
    view = open(user)

    with_mock Sanbase.FileStore, [:passthrough],
      delete_all_versions: fn _, _ -> refused end,
      delete_s3_keys: fn _ -> refused end do
      start(view, user.email)
      wait_for(view, "completed")
    end

    assert has_element?(view, "#deletion-completed")
    assert has_element?(view, "#step-images[data-status=deferred]", "HTTP 403")
    assert has_element?(view, "#step-images-result", "Deferred")
    assert has_element?(view, "#pending-files")

    with_mock Sanbase.FileStore, [:passthrough], delete_s3_keys: fn _ -> :ok end do
      view |> element("#delete-pending-files") |> render_click()
    end

    refute has_element?(view, "#pending-files")
    assert has_element?(view, "#step-images[data-status=done]", "Deleted later")
  end

  test "a failed step can be confirmed by hand", %{user: user} do
    UserDeletionStub.stub(%{posthog: {500, %{}}})
    view = open(user)
    start(view, user.email)
    wait_for(view, "needs_attention")

    view |> element("#confirm-posthog") |> render_click()
    wait_for(view, "completed")
    assert has_element?(view, "#step-posthog[data-status=confirmed]")
    refute Repo.get(User, user.id)
  end

  test "a viewer cannot delete", %{user: user} do
    view = open(user, :admin_panel_viewer)
    start(view, user.email)

    refute_received {:user_deletion, _}
    assert Repo.get(User, user.id)
  end

  test "an admin is not offered for deletion", %{user: user} do
    {:ok, _} = UserRole.create(user.id, role(:admin_panel_owner).id)
    view = open(user)

    assert has_element?(view, "#deletion-blocked")
    refute has_element?(view, "#delete-user-form")
  end

  test "an unknown user", %{user: user} do
    view = open(%{user | id: 999_999_999})
    assert has_element?(view, "#user-not-found")
  end
end

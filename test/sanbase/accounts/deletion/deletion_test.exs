defmodule Sanbase.Accounts.DeletionTest do
  use Sanbase.DataCase, async: false

  import Ecto.Query
  import Mock
  import Sanbase.Factory

  alias Sanbase.Accounts.Deletion
  alias Sanbase.Accounts.Deletion.{Steps, UserDeletion}
  alias Sanbase.Accounts.{User, UserRole}
  alias Sanbase.Repo
  alias Sanbase.UserDeletionStub

  @moduletag capture_log: true

  setup do
    UserDeletionStub.setup_stub()

    user = insert(:user, email: "to+delete@example.com", stripe_customer_id: "cus_main")
    Deletion.subscribe(user.id)

    %{user: user, admin: insert(:user)}
  end

  # Starts the deletion and waits until it stops
  defp delete(user, admin) do
    assert {:ok, %{status: "running"}} = Deletion.start(user.id, admin)
    wait_until_stopped(user.id)
  end

  defp wait_until_stopped(user_id) do
    assert_receive {:user_deletion, %{user_id: ^user_id, status: status} = deletion}
                   when status != "running",
                   10_000

    deletion
  end

  defp statuses(deletion),
    do: Map.new(Steps.keys(), &{&1, UserDeletion.step_status(deletion, &1)})

  defp outcomes(deletion),
    do: Map.new(Steps.keys(), &{&1, UserDeletion.step_outcome(deletion, &1)})

  # The requests received until now, which are then forgotten
  defp requests(service, acc \\ []) do
    receive do
      {:external_request, ^service, request} -> requests(service, [request | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  describe "a successful deletion" do
    test "goes through every place and deletes the user last", %{user: user, admin: admin} do
      deletion = delete(user, admin)

      assert deletion.status == "completed"
      assert deletion.completed_at
      assert Enum.all?(statuses(deletion), fn {_, status} -> status == "done" end)

      assert %{
               access: "deleted",
               stripe: "deleted",
               intercom: "deleted",
               mailjet: "deleted",
               posthog: "deleted",
               firstpromoter: "deleted",
               images: "nothing_found",
               postgres: "deleted"
             } = outcomes(deletion)

      refute Repo.get(User, user.id)

      assert [%{method: "GET", query: %{"email" => "to+delete@example.com"}}, %{method: "DELETE"}] =
               requests(:stripe)

      assert [
               %{path: "/contacts/search", body: search},
               %{path: "/user_delete_requests", version: "1.3", body: delete_request},
               %{method: "DELETE", path: "/contacts/contact_1"}
             ] = requests(:intercom)

      assert Enum.map(search["query"]["value"], & &1["value"]) == [to_string(user.id), user.email]
      assert delete_request == %{"intercom_user_id" => "contact_1"}

      assert [
               %{method: "GET", path: "/v3/REST/contact/to%2Bdelete%40example.com"},
               %{method: "DELETE", path: "/v4/contacts/77"}
             ] = requests(:mailjet)

      assert [%{path: "/api/projects/42/persons/bulk_delete/", body: posthog}] =
               requests(:posthog)

      assert posthog == %{
               "distinct_ids" => [to_string(user.id)],
               "delete_events" => true,
               "delete_recordings" => true
             }

      user_id = to_string(user.id)

      assert [
               %{
                 method: "DELETE",
                 path: "/api/v1/promoters/delete",
                 query: %{"cust_id" => ^user_id}
               },
               %{path: "/api/v1/leads/delete", query: %{"uid" => ^user_id}},
               %{path: "/api/v1/leads/delete", query: %{"uid" => ^user_id}},
               %{path: "/api/v1/leads/delete", query: %{"email" => "to+delete@example.com"}}
             ] = requests(:firstpromoter)
    end

    test "keeps no personal data in the record", %{user: user, admin: admin} do
      deletion = delete(user, admin)
      refute inspect(deletion.steps) =~ "example.com"
      refute inspect(deletion.steps) =~ user.username
    end

    test "works for a user without email, customer or data anywhere", %{admin: admin} do
      user = insert(:user, email: nil, stripe_customer_id: nil)
      Deletion.subscribe(user.id)

      UserDeletionStub.stub(%{
        intercom: {200, %{"data" => []}},
        posthog: {202, %{"persons_found" => 0, "deletion_errors" => []}},
        firstpromoter: {404, %{"error" => "Not found."}}
      })

      deletion = delete(user, admin)
      assert deletion.status == "completed"
      assert requests(:mailjet) == []
      assert requests(:stripe) == []

      for key <- [:stripe, :intercom, :mailjet, :posthog, :firstpromoter, :images] do
        assert outcomes(deletion)[key] == "nothing_found"
      end

      assert UserDeletion.step_detail(deletion, :posthog) == "No person found"
    end
  end

  describe "Stripe customers" do
    test "those with the same email are deleted too, except another user's", context do
      insert(:user, stripe_customer_id: "cus_of_other")

      UserDeletionStub.stub(%{
        stripe: fn
          %{path: "/v1/customers"} ->
            {200, %{"data" => [%{"id" => "cus_manual"}, %{"id" => "cus_of_other"}]}}

          _ ->
            :default
        end
      })

      deletion = delete(context.user, context.admin)
      assert deletion.stripe_customer_ids == ["cus_main", "cus_manual"]

      deleted = for %{method: "DELETE", path: path} <- requests(:stripe), do: path
      assert deleted == ["/v1/customers/cus_main", "/v1/customers/cus_manual"]
    end

    test "every page of customers with the email is read", context do
      UserDeletionStub.stub(%{
        stripe: fn
          %{method: "GET", path: "/v1/customers", query: %{"starting_after" => "cus_page1"}} ->
            {200, %{"data" => [%{"id" => "cus_page2"}], "has_more" => false}}

          %{method: "GET", path: "/v1/customers"} ->
            {200, %{"data" => [%{"id" => "cus_page1"}], "has_more" => true}}

          _ ->
            :default
        end
      })

      deletion = delete(context.user, context.admin)
      assert deletion.stripe_customer_ids == ["cus_main", "cus_page1", "cus_page2"]
    end

    test "an already deleted customer is fine, an unknown one is not", context do
      missing = {404, %{"error" => %{"code" => "resource_missing", "message" => "secret"}}}

      unknown = fn
        %{path: "/v1/customers"} -> :default
        _ -> missing
      end

      already_deleted = fn
        %{method: "DELETE"} -> missing
        %{path: "/v1/customers/cus_main"} -> {200, %{"id" => "cus_main", "deleted" => true}}
        _ -> :default
      end

      UserDeletionStub.stub(%{stripe: unknown})
      deletion = delete(context.user, context.admin)
      assert statuses(deletion).stripe == "failed"

      assert UserDeletion.step_detail(deletion, :stripe) ==
               "Stripe responded with HTTP 404 resource_missing"

      UserDeletionStub.stub(%{stripe: already_deleted})
      assert delete(context.user, context.admin).status == "completed"
    end
  end

  describe "FirstPromoter" do
    test "the affiliate and every lead with the email are deleted", context do
      test_pid = self()
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      UserDeletionStub.stub(%{
        firstpromoter: fn
          %{path: "/api/v1/promoters/delete"} ->
            {200, %{"message" => "Promoter removed."}}

          %{path: "/api/v1/leads/delete", query: %{"email" => _}} ->
            # Two leads with the email, then none
            if Agent.get_and_update(counter, &{&1, &1 + 1}) < 2,
              do: {200, %{"message" => "Lead removed."}},
              else: {404, %{"error" => "Lead not found."}}

          _ ->
            send(test_pid, :uid_lookup)
            {404, %{"error" => "Lead not found."}}
        end
      })

      deletion = delete(context.user, context.admin)
      assert UserDeletion.step_detail(deletion, :firstpromoter) == "Deleted 3 records"
      assert_received :uid_lookup
    end

    test "an error is reported without the response body", context do
      UserDeletionStub.stub(%{firstpromoter: {500, %{"error" => context.user.email}}})

      deletion = delete(context.user, context.admin)
      assert UserDeletion.step_status(deletion, :firstpromoter) == "failed"

      assert UserDeletion.step_detail(deletion, :firstpromoter) ==
               "FirstPromoter responded with HTTP 500"

      assert Repo.get(User, context.user.id)
    end

    test "without an API key the step fails before any request", context do
      Application.put_env(:sanbase, Sanbase.Affiliate.FirstPromoterApi, api_key: "")

      deletion = delete(context.user, context.admin)

      assert UserDeletion.step_detail(deletion, :firstpromoter) ==
               "FIRST_PROMOTER_API_KEY is not set"

      assert requests(:firstpromoter) == []
    end
  end

  test "Intercom contacts on every page of the search are deleted", context do
    UserDeletionStub.stub(%{
      intercom: fn
        %{path: "/contacts/search", body: %{"pagination" => %{"starting_after" => "cursor"}}} ->
          {200, %{"data" => [%{"id" => "second", "external_id" => nil}]}}

        %{path: "/contacts/search"} ->
          {200,
           %{
             "data" => [%{"id" => "first", "external_id" => nil}],
             "pages" => %{"next" => %{"starting_after" => "cursor"}}
           }}

        _ ->
          :default
      end
    })

    deletion = delete(context.user, context.admin)
    assert UserDeletion.step_detail(deletion, :intercom) =~ "Deleted 2 contacts"
    deleted = for %{method: "DELETE", path: path} <- requests(:intercom), do: path
    assert deleted == ["/contacts/first", "/contacts/second"]
  end

  test "Intercom contacts of another user are left alone, leads from the chat are not", context do
    UserDeletionStub.stub(%{
      intercom: fn
        %{path: "/contacts/search"} ->
          contacts = [
            %{"id" => "own", "external_id" => to_string(context.user.id)},
            %{"id" => "other", "external_id" => "999999999"},
            # A lead from the chat, with an id generated by Intercom
            %{"id" => "lead", "external_id" => "23d6f608-a83d-47ff-a964-0fe0c43a509c"}
          ]

          {200, %{"data" => contacts}}

        _ ->
          :default
      end
    })

    delete(context.user, context.admin)
    deleted = for %{method: "DELETE", path: path} <- requests(:intercom), do: path
    assert deleted == ["/contacts/own", "/contacts/lead"]
  end

  describe "a failed step" do
    test "keeps the account but not the access, and a retry finishes", context do
      %{user: user, admin: admin} = context
      UserDeletionStub.stub(%{mailjet: {500, %{"ErrorMessage" => user.email}}})

      deletion = delete(user, admin)

      assert deletion.status == "needs_attention"

      assert %{mailjet: "failed", stripe: "done", posthog: "done", postgres: "pending"} =
               statuses(deletion)

      assert UserDeletion.step_detail(deletion, :mailjet) == "Mailjet responded with HTTP 500"
      assert %User{is_banned: true} = Repo.get(User, user.id)

      requests(:posthog)
      requests(:mailjet)
      UserDeletionStub.stub(%{})

      assert delete(user, admin).status == "completed"
      refute Repo.get(User, user.id)
      # What was already done is not repeated
      assert requests(:posthog) == []
      assert [_, _] = requests(:mailjet)
    end

    test "a database error names the constraint, and a retry after the fix finishes", context do
      %{user: user, admin: admin} = context

      Repo.query!("""
      CREATE TABLE deletion_blocker (
        user_id bigint CONSTRAINT deletion_blocker_user_id_fkey REFERENCES users(id)
      )
      """)

      Repo.query!("INSERT INTO deletion_blocker VALUES ($1)", [user.id])

      deletion = delete(user, admin)
      assert deletion.status == "needs_attention"
      assert statuses(deletion).postgres == "failed"
      detail = UserDeletion.step_detail(deletion, :postgres)
      assert detail =~ "foreign_key_violation"
      assert detail =~ "deletion_blocker_user_id_fkey"
      refute detail =~ to_string(user.id)
      assert Repo.get(User, user.id)

      Repo.query!("ALTER TABLE deletion_blocker DROP CONSTRAINT deletion_blocker_user_id_fkey")
      requests(:posthog)

      assert delete(user, admin).status == "completed"
      refute Repo.get(User, user.id)
      # The places that are done are not asked again
      assert requests(:posthog) == []
    end

    test "PostHog errors in an accepted response count", %{user: user, admin: admin} do
      UserDeletionStub.stub(%{
        posthog: {202, %{"persons_found" => 1, "deletion_errors" => [%{"error" => "x"}]}}
      })

      assert statuses(delete(user, admin)).posthog == "failed"
    end

    test "missing credentials fail the step", %{user: user, admin: admin} do
      Application.put_env(:sanbase, Sanbase.PostHog, [])

      deletion = delete(user, admin)
      assert statuses(deletion).posthog == "failed"
      assert UserDeletion.step_detail(deletion, :posthog) =~ "POSTHOG_PERSONAL_API_KEY"
      assert Repo.get(User, user.id)
    end

    test "can be confirmed by hand, which continues after the last one", context do
      %{user: user, admin: admin} = context
      UserDeletionStub.stub(%{mailjet: {500, %{}}, posthog: {500, %{}}})
      assert delete(user, admin).status == "needs_attention"

      assert {:ok, %{status: "needs_attention"}} =
               Deletion.confirm_step(user.id, :mailjet, admin)

      assert wait_until_stopped(user.id).status == "needs_attention"
      assert Repo.get(User, user.id)

      assert {:error, _} = Deletion.confirm_step(user.id, :mailjet, admin)
      assert {:error, _} = Deletion.confirm_step(user.id, :postgres, admin)

      assert {:ok, %{status: "running"}} = Deletion.confirm_step(user.id, :posthog, admin)
      assert_receive {:user_deletion, %{status: "completed"} = deletion}, 10_000

      assert %{mailjet: "confirmed", posthog: "confirmed", postgres: "done"} = statuses(deletion)
      refute Repo.get(User, user.id)
    end
  end

  describe "the avatar" do
    setup do
      previous = System.get_env("POSTS_IMAGE_BUCKET")
      System.put_env("POSTS_IMAGE_BUCKET", "test-images")

      on_exit(fn ->
        if previous,
          do: System.put_env("POSTS_IMAGE_BUCKET", previous),
          else: System.delete_env("POSTS_IMAGE_BUCKET")
      end)
    end

    defp image(name, post_id) do
      url = "https://test-images.s3.amazonaws.com/#{name}.png"

      Repo.insert!(%Sanbase.Insight.PostImage{
        file_name: "#{name}.png",
        content_hash: name,
        hash_algorithm: "SHA256",
        image_url: url,
        image_url_w400: "https://test-images.s3.amazonaws.com/w400_#{name}.png",
        post_id: post_id
      })
    end

    defp set_avatar(user, url),
      do: user |> Ecto.Changeset.change(avatar_url: url) |> Repo.update!()

    test "is deleted when it is the user's upload, by the URL of any version", context do
      %{user: user, admin: admin} = context
      upload = image("own", nil)
      set_avatar(user, upload.image_url_w400)

      deletion = delete(user, admin)
      assert UserDeletion.step_detail(deletion, :images) == "Deleted 1 image"
      refute Repo.get(Sanbase.Insight.PostImage, upload.id)
    end

    test "is kept when it is an image of another user's insight", context do
      %{user: user, admin: admin} = context
      post = insert(:post, user: insert(:user))
      theirs = image("theirs", post.id)
      set_avatar(user, theirs.image_url_w400)

      deletion = delete(user, admin)
      assert UserDeletion.step_outcome(deletion, :images) == "nothing_found"
      assert Repo.get(Sanbase.Insight.PostImage, theirs.id)
    end

    test "is kept when another user has it as avatar, in another version", context do
      %{user: user, admin: admin} = context
      upload = image("shared", nil)
      set_avatar(user, upload.image_url)
      set_avatar(insert(:user), upload.image_url_w400)

      deletion = delete(user, admin)
      assert UserDeletion.step_outcome(deletion, :images) == "nothing_found"
      assert Repo.get(Sanbase.Insight.PostImage, upload.id)
    end
  end

  describe "images that S3 refuses to delete" do
    setup %{user: user} do
      post = insert(:post, user: user)

      upload =
        Repo.insert!(%Sanbase.Insight.PostImage{
          file_name: "chart.png",
          content_hash: "abc",
          hash_algorithm: "SHA256",
          image_url: "https://test-images.s3.amazonaws.com/abc_chart.png",
          post_id: post.id
        })

      %{upload: upload}
    end

    @refused {:error, "S3 responded with HTTP 403"}

    defp refusing_s3(),
      do: [delete_all_versions: fn _, _ -> @refused end, delete_s3_keys: fn _ -> @refused end]

    test "are stored for later and do not stop the deletion", context do
      %{user: user, admin: admin, upload: upload} = context

      deletion =
        with_mock Sanbase.FileStore, [:passthrough], refusing_s3() do
          delete(user, admin)
        end

      assert deletion.status == "completed"
      refute Repo.get(User, user.id)
      assert UserDeletion.step_status(deletion, :images) == "deferred"

      assert UserDeletion.step_detail(deletion, :images) ==
               "S3 responded with HTTP 403. 1 image will be deleted when S3 allows it"

      assert deletion.pending_files == Sanbase.FileStore.s3_keys("chart.png", "abc")
      refute Repo.get(Sanbase.Insight.PostImage, upload.id)
    end

    test "are deleted later, also after the user is gone", %{user: user, admin: admin} do
      with_mock Sanbase.FileStore, [:passthrough], refusing_s3() do
        delete(user, admin)
        assert :ok = Deletion.delete_pending_files()
        assert Deletion.get(user.id).pending_files != []
      end

      test_pid = self()

      with_mock Sanbase.FileStore, [:passthrough],
        delete_s3_keys: fn keys -> send(test_pid, {:deleted_keys, keys}) && :ok end do
        assert :ok = Deletion.delete_pending_files()
      end

      assert_receive {:deleted_keys, keys}
      assert keys == Sanbase.FileStore.s3_keys("chart.png", "abc")

      deletion = Deletion.get(user.id)
      assert deletion.pending_files == []
      assert UserDeletion.step_status(deletion, :images) == "done"
      assert UserDeletion.step_outcome(deletion, :images) == "deleted"
    end

    test "are not deleted while the deletion runs", %{user: user, admin: admin} do
      UserDeletionStub.stub(%{mailjet: {500, %{}}})

      with_mock Sanbase.FileStore, [:passthrough], refusing_s3() do
        delete(user, admin)
      end

      from(d in UserDeletion, where: d.user_id == ^user.id)
      |> Repo.update_all(set: [status: "running"])

      assert {:error, "The deletion is running." <> _} = Deletion.delete_pending_files(user.id)
      assert Deletion.get(user.id).pending_files != []
    end
  end

  test "old results are not trusted, as the user may have been added again", context do
    %{user: user, admin: admin} = context
    UserDeletionStub.stub(%{mailjet: {500, %{}}})
    deletion = delete(user, admin)

    two_hours_ago = DateTime.utc_now() |> DateTime.add(-2, :hour) |> DateTime.to_iso8601()
    steps = put_in(deletion.steps, ["intercom", "finished_at"], two_hours_ago)
    deletion |> UserDeletion.changeset(%{steps: steps}) |> Repo.update!()

    requests(:intercom)
    requests(:posthog)
    UserDeletionStub.stub(%{})

    assert delete(user, admin).status == "completed"
    assert [_ | _] = requests(:intercom)
    assert requests(:posthog) == []
  end

  test "a running deletion cannot be started again, one whose process died can", context do
    %{user: user, admin: admin} = context

    set_running = fn minutes_ago ->
      at = DateTime.utc_now() |> DateTime.add(-minutes_ago, :minute) |> DateTime.truncate(:second)

      Repo.insert!(
        %UserDeletion{user_id: user.id, status: "running", inserted_at: at, updated_at: at},
        on_conflict: {:replace, [:updated_at]},
        conflict_target: :user_id
      )
    end

    set_running.(1)
    assert Deletion.running?(Deletion.get(user.id))
    assert {:error, "The deletion is already running."} = Deletion.start(user.id, admin)

    set_running.(16)
    refute Deletion.running?(Deletion.get(user.id))
    assert delete(user, admin).status == "completed"
  end

  test "a run that was taken over writes nothing more", %{user: user, admin: admin} do
    test_pid = self()

    UserDeletionStub.stub(%{
      posthog: fn _ ->
        send(test_pid, {:in_posthog, self()})

        receive do
          :continue -> :default
        end
      end
    })

    assert {:ok, _} = Deletion.start(user.id, admin)
    assert_receive {:in_posthog, pid}, 10_000

    # What claiming a run that looked dead does
    {1, _} =
      from(d in UserDeletion, where: d.user_id == ^user.id)
      |> Repo.update_all(inc: [run: 1], set: [steps: %{}])

    ref = Process.monitor(pid)
    send(pid, :continue)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 10_000

    assert %{status: "running", steps: steps} = Deletion.get(user.id)
    assert steps == %{}
    assert Repo.get(User, user.id)
  end

  test "a user restored from a backup is deleted from everywhere again", context do
    %{user: user, admin: admin} = context
    assert delete(user, admin).status == "completed"
    requests(:posthog)

    restored = insert(:user, id: user.id, email: user.email)
    assert delete(restored, admin).status == "completed"
    assert [_] = requests(:posthog)
    refute Repo.get(User, user.id)
  end

  test "outside of production only our own database is touched", %{user: user, admin: admin} do
    config = Application.get_env(:sanbase, Deletion)
    Application.put_env(:sanbase, Deletion, Keyword.delete(config, :delete_external?))

    deletion = delete(user, admin)

    assert deletion.status == "completed"
    external = Map.take(statuses(deletion), Steps.external_keys())
    assert Enum.all?(external, fn {_, status} -> status == "skipped" end)
    refute_received {:external_request, _, _}
  end

  test "you, system accounts and admins cannot be deleted", %{admin: admin} do
    assert {:error, _} = Deletion.start(admin.id, admin)
    assert {:error, _} = Deletion.start(insert(:insights_fallback_user).id, admin)
    assert {:error, _} = Deletion.start(-1, admin)

    other_admin = insert(:user)
    {:ok, _} = UserRole.create(other_admin.id, role(:admin_panel_viewer).id)
    assert {:error, message} = Deletion.start(other_admin.id, admin)
    assert message =~ "admin roles"

    refute_received {:external_request, _, _}
    assert Repo.aggregate(UserDeletion, :count) == 0
  end

  test "erased_stripe_event?/1 is true only for customers of completed deletions", context do
    event = fn object -> %{"data" => %{"object" => object}} end
    invoice = event.(%{"object" => "invoice", "customer" => "cus_main"})

    refute Deletion.erased_stripe_event?(invoice)
    delete(context.user, context.admin)

    assert Deletion.erased_stripe_event?(invoice)
    assert Deletion.erased_stripe_event?(event.(%{"object" => "customer", "id" => "cus_main"}))
    refute Deletion.erased_stripe_event?(event.(%{"object" => "customer", "id" => "cus_other"}))
    refute Deletion.erased_stripe_event?(event.(%{"customer" => nil}))
    refute Deletion.erased_stripe_event?(%{})
  end
end

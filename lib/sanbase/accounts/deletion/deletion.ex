defmodule Sanbase.Accounts.Deletion do
  @moduledoc """
  Deletes a user and their personal data from our database and from every service we
  share it with. See `Sanbase.Accounts.Deletion.Steps` for the places and their order.

  The steps run in a background process and every result is stored, so closing the admin
  page does not stop them and a failed run continues from where it stopped.

  A failed step does not stop the ones after it, except the last: the user is deleted
  from Postgres only after every other place is done, skipped or confirmed by an admin.
  That makes a completed deletion mean that nothing was missed.

  The images step is the exception to the last rule: when S3 refuses to delete the
  files, their keys are stored and `delete_pending_files/0` deletes them later.

  ClickHouse, Kafka and the Postgres backups are not covered. They are cleaned by hand.
  """

  import Ecto.Query

  require Logger

  alias Sanbase.Accounts.{Role, User}
  alias Sanbase.Accounts.Deletion.{Steps, UserDeletion}
  alias Sanbase.FileStore
  alias Sanbase.Repo

  @pubsub Sanbase.PubSub

  # A run that has not reported for this long died together with its pod. Longer than
  # the slowest step, the transaction that deletes from Postgres.
  @stale_after_seconds 15 * 60

  # How long the result of a step is trusted while the deletion is not completed
  @repeat_after_seconds 60 * 60

  # Arbitrary but stable, distinct from Sanbase.Billing.Subscription.PurchaseLock (8412)
  # and Sanbase.Billing.InvoiceMirror.Sync (8413)
  @stripe_data_lock [8414, 1]

  @admin_roles [
    Role.admin_panel_viewer_role_id(),
    Role.admin_panel_editor_role_id(),
    Role.admin_panel_owner_role_id()
  ]

  @doc "Receive `{:user_deletion, deletion}` on every change of the user's deletion."
  def subscribe(user_id), do: Phoenix.PubSub.subscribe(@pubsub, topic(user_id))

  def get(user_id),
    do: UserDeletion |> Repo.get_by(user_id: user_id) |> Repo.preload(:requested_by)

  @doc "The most recent deletions, the ones that need attention first."
  def list(limit \\ 100) do
    from(d in UserDeletion,
      order_by: [asc: d.status == "completed", desc: d.updated_at],
      limit: ^limit,
      preload: :requested_by
    )
    |> Repo.all()
  end

  @doc "Whether the deletion runs right now. A run whose process died does not count."
  def running?(%UserDeletion{status: "running", updated_at: updated_at}),
    do: DateTime.diff(DateTime.utc_now(), updated_at) < @stale_after_seconds

  def running?(_), do: false

  @doc "Whether the user may be deleted at all."
  @spec check_deletable(User.t(), User.t()) :: :ok | {:error, String.t()}
  def check_deletable(%User{} = user, %User{} = admin) do
    cond do
      user.id == admin.id ->
        {:error, "You cannot delete your own account."}

      user.email in [User.anonymous_user_email(), User.sanbase_bot_email()] ->
        {:error, "This is a system account."}

      Enum.any?(@admin_roles, &Role.user_has_role?(user.id, &1)) ->
        {:error, "This user can open the admin panel. Remove their admin roles first."}

      true ->
        :ok
    end
  end

  @doc """
  Starts the deletion, or continues one that stopped. Steps that are already done do
  not run again, unless that was a while ago.
  """
  @spec start(non_neg_integer(), User.t()) :: {:ok, UserDeletion.t()} | {:error, String.t()}
  def start(user_id, %User{} = admin) do
    with %User{} = user <- Repo.get(User, user_id) || {:error, "The user does not exist."},
         :ok <- check_deletable(user, admin),
         {:ok, deletion} <- claim(user_id, admin) do
      deletion = save(deletion, %{steps: drop_old_results(deletion.steps)})

      {:ok, _pid} =
        Task.Supervisor.start_child(Sanbase.TaskSupervisor, fn -> run(deletion, user) end)

      {:ok, deletion}
    end
  end

  @doc """
  Marks a failed step as deleted by hand. When it was the last failed one, the deletion
  continues on its own.
  """
  @spec confirm_step(non_neg_integer(), atom(), User.t()) ::
          {:ok, UserDeletion.t()} | {:error, String.t()}
  def confirm_step(user_id, key, %User{} = admin) do
    deletion = get(user_id)

    if key in Steps.external_keys() and match?(%{status: "needs_attention"}, deletion) and
         UserDeletion.step_status(deletion, key) == "failed" do
      detail = "Deleted by hand, confirmed by user #{admin.id}"
      steps = UserDeletion.put_step(deletion, key, "confirmed", detail)

      case UserDeletion.update_in_own_run(deletion, %{steps: steps}) do
        {:ok, deletion} ->
          broadcast(deletion)

          if Enum.any?(Steps.keys(), &(UserDeletion.step_status(deletion, &1) == "failed")),
            do: {:ok, deletion},
            else: start(user_id, admin)

        {:error, :taken_over} ->
          {:error, "This step cannot be confirmed now."}
      end
    else
      {:error, "This step cannot be confirmed now."}
    end
  end

  @doc """
  Deletes the files that S3 refused to delete during a deletion, of every user. Runs
  every hour.
  """
  @spec delete_pending_files() :: :ok
  def delete_pending_files() do
    from(d in UserDeletion, where: d.pending_files != ^[], select: d.user_id)
    |> Repo.all()
    |> Enum.each(&delete_pending_files/1)
  end

  @doc """
  Deletes the files that S3 refused to delete during the deletion of the user. Not while
  the deletion runs, which may store more of them.
  """
  @spec delete_pending_files(non_neg_integer()) :: {:ok, UserDeletion.t()} | {:error, String.t()}
  def delete_pending_files(user_id) do
    deletion = get(user_id)

    cond do
      is_nil(deletion) or deletion.pending_files == [] ->
        {:error, "No files are waiting to be deleted."}

      deletion.status == "running" ->
        {:error, "The deletion is running. The files are deleted after it stops."}

      true ->
        case FileStore.delete_s3_keys(deletion.pending_files) do
          :ok ->
            clear_pending_files(deletion)

          {:error, reason} ->
            Logger.warning("[UserDeletion] Files of user #{user_id} not deleted: #{reason}")
            {:error, "The files are still kept: #{reason}"}
        end
    end
  end

  defp clear_pending_files(deletion) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    steps =
      if UserDeletion.step_status(deletion, :images) == "deferred",
        do: UserDeletion.put_step(deletion, :images, "done", "Deleted later", :deleted),
        else: deletion.steps

    # Only while no run started since the read: it would store files and steps too
    from(d in UserDeletion,
      where: d.id == ^deletion.id and d.run == ^deletion.run and d.status != "running",
      select: d
    )
    |> Repo.update_all(set: [pending_files: [], steps: steps, updated_at: now])
    |> case do
      {1, [saved]} ->
        saved = %{saved | requested_by: deletion.requested_by}
        broadcast(saved)
        {:ok, saved}

      {0, _} ->
        {:error, "The deletion changed in the meantime. Try again."}
    end
  end

  @doc """
  Which of the Stripe customers belonged to an account that is now deleted. What Stripe
  sends about them must not be stored again.
  """
  @spec erased_stripe_customer_ids([String.t() | nil]) :: MapSet.t(String.t())
  def erased_stripe_customer_ids(customer_ids) do
    case customer_ids |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] ->
        MapSet.new()

      ids ->
        from(d in UserDeletion,
          where: d.status == "completed",
          where: fragment("? && ?", d.stripe_customer_ids, type(^ids, {:array, :string})),
          select: d.stripe_customer_ids
        )
        |> Repo.all()
        |> List.flatten()
        |> MapSet.new()
        |> MapSet.intersection(MapSet.new(ids))
    end
  end

  @doc """
  Runs `fun` in a transaction that the end of a deletion waits for, and returns the
  result of `Repo.transaction/1`.

  Whatever stores Stripe data must check `erased_stripe_customer_ids/1` and write inside
  `fun`. A deletion that completes at the same time then either commits before the check
  sees it, or waits for the write and erases what it wrote.
  """
  def with_stripe_data_lock(fun) do
    Repo.transaction(fn ->
      Repo.query!("SELECT pg_advisory_xact_lock_shared($1, $2)", @stripe_data_lock)
      fun.()
    end)
  end

  @doc false
  # Taken by the transaction that deletes the user, see `with_stripe_data_lock/1`
  def lock_stripe_data(),
    do: Repo.query!("SELECT pg_advisory_xact_lock($1, $2)", @stripe_data_lock)

  @doc "Whether the Stripe webhook event is about the customer of a deleted account."
  @spec erased_stripe_event?(map()) :: boolean()
  def erased_stripe_event?(%{"data" => %{"object" => %{} = object}}) do
    customer_id =
      case object do
        %{"object" => "customer", "id" => id} -> id
        %{"customer" => id} when is_binary(id) -> id
        _ -> nil
      end

    MapSet.size(erased_stripe_customer_ids([customer_id])) > 0
  end

  def erased_stripe_event?(_), do: false

  # Only one run at a time: the update matches no row while another one is running.
  defp claim(user_id, admin) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    stale_before = DateTime.add(now, -@stale_after_seconds)

    # A completed deletion of an existing user means the user was restored from a backup,
    # so everything has to be deleted again. The join keeps the record of a deletion that
    # completed just now, after the caller loaded the user.
    from(d in UserDeletion,
      join: u in User,
      on: u.id == d.user_id,
      where: d.user_id == ^user_id and d.status == "completed"
    )
    |> Repo.update_all(set: [status: "needs_attention", steps: %{}, completed_at: nil])

    Repo.insert_all(
      UserDeletion,
      [%{user_id: user_id, status: "needs_attention", inserted_at: now, updated_at: now}],
      on_conflict: :nothing,
      conflict_target: :user_id
    )

    {count, _} =
      from(d in UserDeletion,
        where: d.user_id == ^user_id,
        where: d.status == "needs_attention" or d.updated_at < ^stale_before
      )
      |> Repo.update_all(
        set: [status: "running", requested_by_id: admin.id, updated_at: now],
        inc: [run: 1]
      )

    if count == 1, do: {:ok, get(user_id)}, else: {:error, "The deletion is already running."}
  end

  # While a deletion waits for an admin the user still exists, so a nightly job can add
  # them to a service again. Those steps are repeated. They are safe to repeat.
  defp drop_old_results(steps) do
    Map.reject(steps, fn {_key, step} ->
      with "done" <- step["status"],
           {:ok, finished_at, _} <- DateTime.from_iso8601(step["finished_at"] || "") do
        DateTime.diff(DateTime.utc_now(), finished_at) > @repeat_after_seconds
      else
        _ -> false
      end
    end)
  end

  defp run(deletion, user) do
    deletion = Enum.reduce(Steps.keys() -- [:postgres], deletion, &run_step(&1, &2, user))

    deletion =
      if Enum.all?(Steps.keys() -- [:postgres], &UserDeletion.settled?(deletion, &1)),
        do: run_step(:postgres, deletion, user),
        else: deletion

    if deletion.status != "completed", do: save(deletion, %{status: "needs_attention"})
  catch
    :taken_over ->
      Logger.warning("[UserDeletion] A newer run took over the deletion of #{deletion.user_id}")
  end

  defp run_step(key, deletion, user) do
    cond do
      UserDeletion.settled?(deletion, key) ->
        deletion

      Steps.skip?(key) ->
        detail = "Not production, so nothing was deleted"
        save(deletion, %{steps: UserDeletion.put_step(deletion, key, "skipped", detail)})

      true ->
        deletion = save(deletion, %{steps: UserDeletion.put_step(deletion, key, "running")})
        result = safe_run(key, deletion, user)
        # The step may have changed the record too. The run stays this one.
        finish_step(key, %{get(deletion.user_id) | run: deletion.run}, result)
    end
  end

  # Deleting from Postgres also completes the record, in the same transaction
  defp finish_step(:postgres, deletion, {:ok, _outcome, _detail}) do
    Logger.info("[UserDeletion] User #{deletion.user_id} is deleted")
    broadcast(deletion)
    deletion
  end

  defp finish_step(key, deletion, {:ok, outcome, detail}),
    do: save(deletion, %{steps: UserDeletion.put_step(deletion, key, "done", detail, outcome)})

  defp finish_step(key, deletion, {:deferred, detail}) do
    Logger.warning("[UserDeletion] #{key} deferred for user #{deletion.user_id}: #{detail}")
    save(deletion, %{steps: UserDeletion.put_step(deletion, key, "deferred", detail)})
  end

  defp finish_step(key, deletion, {:error, reason}) do
    Logger.error("[UserDeletion] #{key} failed for user #{deletion.user_id}: #{reason}")
    save(deletion, %{steps: UserDeletion.put_step(deletion, key, "failed", reason)})
  end

  # An exception must not leave the deletion stuck as running. Its message can contain
  # the user's data, so only what is known to be safe is stored.
  defp safe_run(key, deletion, user) do
    Steps.run(key, deletion, user)
  rescue
    error ->
      Logger.error(Exception.format(:error, error, __STACKTRACE__))
      {:error, describe_exception(error)}
  catch
    kind, _reason ->
      {:error, "Unexpected #{kind}, see the logs"}
  end

  # The code, table and constraint name an admin needs to fix the database. Not the
  # message or the detail: they repeat the values of the row.
  defp describe_exception(%Postgrex.Error{postgres: %{code: code} = postgres}) do
    where =
      [table: postgres[:table], constraint: postgres[:constraint]]
      |> Enum.reject(fn {_, value} -> is_nil(value) end)
      |> Enum.map_join(", ", fn {name, value} -> "#{name} #{value}" end)

    if where == "",
      do: "The database refused it: #{code}",
      else: "The database refused it: #{code} (#{where})"
  end

  defp describe_exception(%DBConnection.ConnectionError{}),
    do: "The database connection failed or timed out, try again"

  defp describe_exception(error), do: "Unexpected #{inspect(error.__struct__)}, see the logs"

  # Stops the run when a newer one took over, see `run/2`
  defp save(deletion, attrs) do
    case UserDeletion.update_in_own_run(deletion, attrs) do
      {:ok, deletion} ->
        broadcast(deletion)
        deletion

      {:error, :taken_over} ->
        throw(:taken_over)
    end
  end

  defp broadcast(deletion) do
    Phoenix.PubSub.broadcast(@pubsub, topic(deletion.user_id), {:user_deletion, deletion})
  end

  defp topic(user_id), do: "user_deletion:#{user_id}"
end

defmodule SanbaseWeb.Admin.UserDeletionLive do
  @moduledoc ~s"""
  Deletes a user from everywhere and shows the progress, place by place.

  The work is done by `Sanbase.Accounts.Deletion` in the background. This page only
  starts it and follows it, so it can be closed and opened again at any time, also after
  the user is gone. Viewers can read the page; deleting needs the Editor role.
  """

  use SanbaseWeb, :live_view

  on_mount {SanbaseWeb.AdminEditPermission,
            {:write_events, ~w(start continue confirm_step delete_pending_files)}}

  alias Sanbase.Accounts.Deletion
  alias Sanbase.Accounts.Deletion.{Steps, UserDeletion}
  alias Sanbase.Accounts.User
  alias Sanbase.Repo

  # A fallback for missed updates. It also notices a run that died with its pod.
  @refresh_ms 5_000

  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, :page_title, "User deletions")}
  end

  @impl true
  def handle_params(%{"user_id" => user_id}, _uri, socket) do
    case Integer.parse(user_id) do
      {user_id, ""} ->
        if connected?(socket) do
          Deletion.subscribe(user_id)
          Process.send_after(self(), :refresh, @refresh_ms)
        end

        {:noreply,
         socket
         |> assign(:user_id, user_id)
         |> assign(:confirm_form, to_form(%{"text" => ""}, as: :confirm))
         |> assign(:confirmed?, false)
         |> load()}

      _ ->
        {:noreply,
         socket
         |> put_flash(:error, "Invalid user id")
         |> push_navigate(to: ~p"/admin/user_deletions")}
    end
  end

  def handle_params(_params, _uri, socket) do
    {:noreply, stream(socket, :deletions, Deletion.list(), reset: true)}
  end

  @impl true
  def handle_event("validate", %{"confirm" => %{"text" => text}}, socket) do
    {:noreply,
     socket
     |> assign(:confirm_form, to_form(%{"text" => text}, as: :confirm))
     |> assign(:confirmed?, confirmed?(text, socket.assigns.user))}
  end

  def handle_event("start", %{"confirm" => %{"text" => text}}, socket) do
    if confirmed?(text, socket.assigns.user),
      do: start(socket),
      else: {:noreply, put_flash(socket, :error, "The text does not match the user.")}
  end

  # Only continues: the first start has to be confirmed
  def handle_event("continue", _params, socket) do
    if socket.assigns.deletion, do: start(socket), else: {:noreply, socket}
  end

  def handle_event("confirm_step", %{"step" => step}, socket) do
    %{user_id: user_id, current_user: admin} = socket.assigns

    with key when not is_nil(key) <-
           Enum.find(Steps.external_keys(), &(Atom.to_string(&1) == step)),
         {:ok, deletion} <- Deletion.confirm_step(user_id, key, admin) do
      {:noreply, assign_deletion(socket, deletion)}
    else
      {:error, message} -> {:noreply, socket |> put_flash(:error, message) |> load()}
      nil -> {:noreply, socket}
    end
  end

  def handle_event("delete_pending_files", _params, socket) do
    case Deletion.delete_pending_files(socket.assigns.user_id) do
      {:ok, deletion} ->
        {:noreply,
         socket |> put_flash(:info, "The images are deleted.") |> assign_deletion(deletion)}

      {:error, message} ->
        {:noreply, socket |> put_flash(:error, message) |> load()}
    end
  end

  @impl true
  def handle_info({:user_deletion, deletion}, socket) do
    {:noreply, assign_deletion(socket, deletion)}
  end

  def handle_info(:refresh, socket) do
    Process.send_after(self(), :refresh, @refresh_ms)

    if match?(%{status: "running"}, socket.assigns.deletion),
      do: {:noreply, load(socket)},
      else: {:noreply, socket}
  end

  defp start(socket) do
    case Deletion.start(socket.assigns.user_id, socket.assigns.current_user) do
      {:ok, deletion} -> {:noreply, socket |> clear_flash() |> assign_deletion(deletion)}
      {:error, message} -> {:noreply, socket |> put_flash(:error, message) |> load()}
    end
  end

  defp load(socket) do
    # Read before the user: a deletion that completes in between must not look like
    # the deletion of a user restored from a backup
    deletion = Deletion.get(socket.assigns.user_id)
    user = Repo.get(User, socket.assigns.user_id)

    blocked =
      with %User{} <- user,
           {:error, message} <- Deletion.check_deletable(user, socket.assigns.current_user) do
        message
      else
        _ -> nil
      end

    # A completed deletion of an existing user: they were restored from a backup
    deletion = if user && match?(%{status: "completed"}, deletion), do: nil, else: deletion

    socket
    |> assign(:user, user)
    |> assign(:blocked, blocked)
    |> assign_deletion(deletion)
  end

  defp assign_deletion(socket, deletion) do
    socket
    |> assign(:deletion, deletion)
    |> assign(:running?, Deletion.running?(deletion))
  end

  defp confirmed?(text, %User{} = user),
    do: String.downcase(String.trim(text)) == String.downcase(confirm_text(user))

  defp confirmed?(_text, _user), do: false

  defp confirm_text(user), do: user.email || user.username || to_string(user.id)

  # ── Render ──────────────────────────────────────────────────────────────

  @impl true
  def render(%{live_action: :index} = assigns) do
    ~H"""
    <div class="max-w-4xl mx-auto px-6 py-8 space-y-6">
      <div>
        <h1 class="text-2xl font-bold">User deletions</h1>
        <p class="text-sm text-base-content/60 mt-1">
          To delete a user, open them in
          <.link navigate={~p"/admin/user_overview"} class="link link-primary">User Overview</.link>
          and click Delete user.
        </p>
      </div>

      <div class="overflow-x-auto bg-base-100 border border-base-300 rounded-box">
        <table class="table table-sm">
          <thead>
            <tr>
              <th>User id</th>
              <th>Status</th>
              <th>Started by</th>
              <th>Started</th>
              <th>Completed</th>
            </tr>
          </thead>
          <tbody id="user-deletions" phx-update="stream">
            <tr id="no-user-deletions" class="hidden only:table-row">
              <td colspan="5" class="text-center text-base-content/60">No deletions yet</td>
            </tr>
            <tr :for={{id, deletion} <- @streams.deletions} id={id} class="hover:bg-base-200">
              <td>
                <.link
                  navigate={~p"/admin/user_deletions/#{deletion.user_id}"}
                  class="link link-primary"
                >
                  {deletion.user_id}
                </.link>
              </td>
              <td class="space-x-1">
                <span class={["badge badge-sm", status_class(deletion.status)]}>
                  {status_text(deletion.status)}
                </span>
                <span :if={deletion.pending_files != []} class="badge badge-sm badge-warning">
                  Images left in S3
                </span>
              </td>
              <td>{requested_by(deletion)}</td>
              <td>{format_dt(deletion.inserted_at)}</td>
              <td>{format_dt(deletion.completed_at)}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  def render(assigns) do
    ~H"""
    <div class="max-w-2xl mx-auto px-6 py-8 space-y-6">
      <.link
        navigate={~p"/admin/user_deletions"}
        class="text-sm text-base-content/60 hover:text-base-content transition-colors"
      >
        <.icon name="hero-arrow-left" class="size-3" /> All deletions
      </.link>

      <div>
        <h1 class="text-2xl font-bold">Delete user everywhere</h1>
        <p :if={@user} id="user-identity" class="text-sm text-base-content/60 mt-1">
          {confirm_text(@user)} · id {@user.id} · joined {Calendar.strftime(
            @user.inserted_at,
            "%Y-%m-%d"
          )}
        </p>
        <p :if={!@user} class="text-sm text-base-content/60 mt-1">User id {@user_id}</p>
      </div>

      <%= cond do %>
        <% @deletion -> %>
          <.progress_banner deletion={@deletion} running?={@running?} />
          <.steps deletion={@deletion} running?={@running?} />
          <.pending_files :if={@deletion.pending_files != []} running?={@running?} />
          <.manual_cleanup :if={@deletion.status == "completed"} user_id={@user_id} />
        <% is_nil(@user) -> %>
          <div id="user-not-found" class="alert">There is no user with this id.</div>
        <% @blocked -> %>
          <div id="deletion-blocked" class="alert alert-warning">{@blocked}</div>
        <% true -> %>
          <.steps deletion={nil} running?={false} />
          <.confirmation user={@user} form={@confirm_form} confirmed?={@confirmed?} />
      <% end %>
    </div>
    """
  end

  attr :deletion, :map, required: true
  attr :running?, :boolean, required: true

  defp progress_banner(assigns) do
    settled = Enum.count(Steps.keys(), &UserDeletion.settled?(assigns.deletion, &1))

    failed =
      Enum.count(Steps.keys(), &(UserDeletion.step_status(assigns.deletion, &1) == "failed"))

    skipped? =
      Enum.any?(Steps.keys(), &(UserDeletion.step_status(assigns.deletion, &1) == "skipped"))

    assigns =
      assign(assigns,
        settled: settled,
        failed: failed,
        skipped?: skipped?,
        total: length(Steps.keys())
      )

    ~H"""
    <div id="deletion-progress" aria-live="polite" class="space-y-3">
      <%= cond do %>
        <% @deletion.status == "completed" and @skipped? -> %>
          <div id="deletion-completed-locally" class="alert alert-warning">
            <.icon name="hero-exclamation-triangle" class="size-6" />
            <span>
              Deleted from this environment's database only. Other services were skipped
              because this is not production.
            </span>
          </div>
        <% @deletion.status == "completed" -> %>
          <div id="deletion-completed" class="alert alert-success">
            <.icon name="hero-check-circle" class="size-6" />
            <span>
              User deleted. All {@total} steps are done since {format_dt(@deletion.completed_at)}.
            </span>
          </div>
        <% @running? -> %>
          <div class="flex items-center justify-between text-sm">
            <span class="font-medium">Deleting… You can close this page, it will continue.</span>
            <span class="text-base-content/60">{@settled} of {@total}</span>
          </div>
        <% true -> %>
          <div id="deletion-needs-attention" class="alert alert-error">
            <.icon name="hero-exclamation-triangle" class="size-6" />
            <div class="flex-1">
              <p class="font-semibold">The user is not fully deleted yet</p>
              <p class="text-sm">
                {if @failed > 0,
                  do:
                    "#{@failed} of #{@total} steps failed. The account is kept until they are done.",
                  else: "The deletion was interrupted."}
              </p>
            </div>
            <button id="continue-deletion" phx-click="continue" class="btn btn-sm">
              {if @failed > 0, do: "Retry failed", else: "Continue"}
            </button>
          </div>
      <% end %>

      <progress
        :if={@deletion.status != "completed"}
        class={["progress w-full", if(@running?, do: "progress-primary", else: "progress-error")]}
        value={@settled}
        max={@total}
      ></progress>
    </div>
    """
  end

  attr :deletion, :any, required: true, doc: "nil before the deletion starts"
  attr :running?, :boolean, required: true

  defp steps(assigns) do
    ~H"""
    <ol class="bg-base-100 border border-base-300 rounded-box divide-y divide-base-300">
      <.step
        :for={{key, name} <- Steps.all()}
        key={key}
        name={name}
        status={step_status(@deletion, key, @running?)}
        detail={@deletion && UserDeletion.step_detail(@deletion, key)}
        outcome={@deletion && UserDeletion.step_outcome(@deletion, key)}
        can_confirm?={
          @deletion != nil and @deletion.status == "needs_attention" and
            key in Steps.external_keys()
        }
        warning={(is_nil(@deletion) and not Steps.skip?(key)) && Steps.missing_config(key)}
        skip?={is_nil(@deletion) and Steps.skip?(key)}
      />
    </ol>
    """
  end

  attr :key, :atom, required: true
  attr :name, :string, required: true
  attr :status, :string, required: true
  attr :detail, :string, default: nil
  attr :outcome, :string, default: nil, doc: "deleted or nothing_found, for a done step"
  attr :can_confirm?, :boolean, required: true
  attr :warning, :any, default: nil
  attr :skip?, :boolean, default: false

  defp step(assigns) do
    ~H"""
    <li
      id={"step-#{@key}"}
      data-status={@status}
      data-outcome={@status == "done" && @outcome}
      class={["flex items-start gap-3 p-4 transition-colors", @status == "running" && "bg-base-200"]}
    >
      <span class="mt-0.5 size-5 shrink-0">
        <%= case @status do %>
          <% "running" -> %>
            <span class="loading loading-spinner loading-sm text-primary"></span>
          <% "done" when @outcome == "nothing_found" -> %>
            <.icon name="hero-check-circle" class="size-5 text-base-content/50" />
          <% status when status in ["done", "confirmed"] -> %>
            <.icon name="hero-check-circle-solid" class="size-5 text-success" />
          <% "failed" -> %>
            <.icon name="hero-x-circle-solid" class="size-5 text-error" />
          <% "skipped" -> %>
            <.icon name="hero-minus-circle" class="size-5 text-warning" />
          <% "deferred" -> %>
            <.icon name="hero-clock" class="size-5 text-warning" />
          <% _ -> %>
            <span class="block size-4 m-0.5 rounded-full border-2 border-base-300"></span>
        <% end %>
      </span>

      <div class="flex-1 min-w-0">
        <p class={["font-medium", @status == "pending" && "text-base-content/70"]}>
          {step_title(@key, @name, @status)}
        </p>
        <p class={[
          "text-sm break-words",
          if(@status == "failed", do: "text-error", else: "text-base-content/60")
        ]}>
          {@detail || Steps.description(@key)}
        </p>
        <p :if={@warning} class="text-sm text-warning mt-1">
          {@warning}. You will have to delete the user there by hand.
        </p>
        <p :if={@skip?} class="text-sm text-warning mt-1">
          Will be skipped, because this is not production.
        </p>
      </div>

      <span
        :if={result_label(@status, @outcome)}
        id={"step-#{@key}-result"}
        class={["badge badge-sm shrink-0", result_class(@status, @outcome)]}
      >
        {result_label(@status, @outcome)}
      </span>

      <button
        :if={@status == "failed" and @can_confirm?}
        id={"confirm-#{@key}"}
        phx-click="confirm_step"
        phx-value-step={@key}
        data-confirm={"Confirm that you deleted this user from #{@name} yourself?"}
        class="btn btn-xs btn-soft"
      >
        I deleted it by hand
      </button>
    </li>
    """
  end

  attr :user, :map, required: true
  attr :form, :map, required: true
  attr :confirmed?, :boolean, required: true

  defp confirmation(assigns) do
    ~H"""
    <.form
      for={@form}
      id="delete-user-form"
      phx-change="validate"
      phx-submit="start"
      autocomplete="off"
      class="border border-error/40 rounded-box p-4 space-y-3"
    >
      <p class="text-sm">
        <strong>This cannot be undone.</strong>
        Paid subscriptions are cancelled immediately, with no refund. To confirm, type
        <code class="font-mono bg-base-200 px-1 rounded select-all">{confirm_text(@user)}</code>
      </p>
      <.input field={@form[:text]} type="text" aria-label="Confirmation text" />
      <button
        id="delete-user-button"
        type="submit"
        disabled={not @confirmed?}
        phx-disable-with="Starting…"
        class="btn btn-error w-full"
      >
        <.icon name="hero-trash" class="size-4" /> Delete user everywhere
      </button>
    </.form>
    """
  end

  attr :running?, :boolean, required: true

  defp pending_files(assigns) do
    ~H"""
    <section
      id="pending-files"
      class="flex items-start gap-3 border border-warning/40 bg-warning/5 rounded-box p-4"
    >
      <.icon name="hero-photo" class="size-5 mt-0.5 shrink-0 text-warning" />
      <div class="flex-1 space-y-1">
        <h2 class="font-semibold">Images still in S3</h2>
        <p class="text-sm text-base-content/60">
          S3 refused to delete the user's images. Their keys are stored and the deletion is
          retried every hour, also after the user is deleted.
        </p>
      </div>
      <button
        id="delete-pending-files"
        phx-click="delete_pending_files"
        phx-disable-with="Deleting…"
        disabled={@running?}
        class="btn btn-sm btn-soft shrink-0"
      >
        Delete now
      </button>
    </section>
    """
  end

  attr :user_id, :integer, required: true

  defp manual_cleanup(assigns) do
    ~H"""
    <section id="manual-cleanup" class="border border-base-300 rounded-box p-4 space-y-2">
      <h2 class="font-semibold">Still to delete by hand</h2>
      <p class="text-sm text-base-content/60">
        This page does not cover these. Use user id
        <code class="font-mono bg-base-200 px-1 rounded select-all">{@user_id}</code>
      </p>
      <ul class="list-disc list-inside text-sm">
        <li>ClickHouse</li>
        <li>Kafka</li>
        <li>Postgres backups</li>
      </ul>
    </section>
    """
  end

  # A step cannot be running when nothing runs: its process died
  defp step_status(nil, _key, _running?), do: "pending"

  defp step_status(deletion, key, running?) do
    case UserDeletion.step_status(deletion, key) do
      "running" when not running? -> "pending"
      status -> status
    end
  end

  defp step_title(:access, _name, "running"), do: "Blocking account access…"
  defp step_title(_key, name, "running"), do: "Deleting from #{name}…"
  defp step_title(_key, name, _status), do: name

  # What happened at the place, next to the detail
  defp result_label("done", "nothing_found"), do: "Nothing found"
  defp result_label("done", _outcome), do: "Deleted"
  defp result_label("confirmed", _outcome), do: "Deleted by hand"
  defp result_label("failed", _outcome), do: "Error"
  defp result_label("skipped", _outcome), do: "Skipped"
  defp result_label("deferred", _outcome), do: "Deferred"
  defp result_label(_status, _outcome), do: nil

  defp result_class("done", "nothing_found"), do: "badge-ghost"
  defp result_class(status, _outcome) when status in ["done", "confirmed"], do: "badge-success"
  defp result_class("failed", _outcome), do: "badge-error"
  defp result_class(_status, _outcome), do: "badge-warning"

  defp status_text("completed"), do: "Completed"
  defp status_text("running"), do: "Running"
  defp status_text("needs_attention"), do: "Needs attention"

  defp status_class("completed"), do: "badge-success"
  defp status_class("running"), do: "badge-info"
  defp status_class("needs_attention"), do: "badge-error"

  defp requested_by(%{requested_by: %User{} = user}), do: user.email || user.username || user.id
  defp requested_by(_), do: "-"

  defp format_dt(nil), do: "-"
  defp format_dt(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M UTC")
end

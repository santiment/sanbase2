defmodule Sanbase.Metric.Registry.ChangeSuggestion do
  use Ecto.Schema

  import Ecto.Query
  import Ecto.Changeset

  alias Sanbase.Metric.Registry
  alias Sanbase.Utils.Config

  @statuses ["approved", "declined", "pending_approval"]
  schema "metric_registry_change_suggestions" do
    belongs_to(:metric_registry, Registry, foreign_key: :metric_registry_id)

    field(:notes, :string)
    field(:status, :string)
    field(:submitted_by, :string)

    field(:changes, :string)

    timestamps()
  end

  def changeset(%__MODULE__{} = struct, attrs) do
    struct
    |> cast(attrs, [
      :metric_registry_id,
      :notes,
      :changes,
      :status,
      :submitted_by
    ])
    |> validate_required([:changes])
    |> validate_inclusion(:status, @statuses)
  end

  def by_id(id) do
    case Sanbase.Repo.get(__MODULE__, id) do
      %__MODULE__{} = record -> {:ok, record}
      nil -> {:error, "Metric Registry Change Request with id #{id} not found"}
    end
  end

  def list_all_submissions() do
    from(cs in __MODULE__, preload: [:metric_registry])
    |> Sanbase.Repo.all()
  end

  @doc """
  Return the number of pending change requests per metric registry id.
  Change requests that create a new metric are counted under the `nil` key.
  """
  @spec pending_counts_by_metric_registry_id() :: %{(integer() | nil) => non_neg_integer()}
  def pending_counts_by_metric_registry_id() do
    from(cs in __MODULE__,
      where: cs.status == "pending_approval",
      group_by: cs.metric_registry_id,
      select: {cs.metric_registry_id, count(cs.id)}
    )
    |> Sanbase.Repo.all()
    |> Map.new()
  end

  @doc """
  Update the status of a change suggestion. Approving a pending suggestion applies
  its changes to the metric registry record.

  Applying changes marks the metric as unverified. Pass `verify: true` together
  with the "approved" status to mark the metric as verified in the same
  transaction - used when the approver has already checked the change and does
  not need a separate verification step. Not allowed for change requests that
  create a new metric - a new metric always needs to be tested before it is
  verified. Not allowed when the metric is currently unverified either - it has
  other applied changes that still need to be tested.

  Approving or declining a request that is no longer pending (e.g. it was handled
  from another page) returns an error and changes nothing.
  """
  def update_status(id, new_status, opts \\ [])
      when is_integer(id) and new_status in @statuses do
    verify? = Keyword.get(opts, :verify, false) and new_status == "approved"

    Ecto.Multi.new()
    |> Ecto.Multi.run(:get_suggestion, fn _, _ -> lock_by_id(id) end)
    |> Ecto.Multi.run(:check_pending, fn _, %{get_suggestion: struct} ->
      check_pending(struct, new_status)
    end)
    |> Ecto.Multi.run(:check_verify, fn _, %{get_suggestion: struct} ->
      check_verify(struct, verify?)
    end)
    |> Ecto.Multi.run(:apply_suggestion, fn _, %{get_suggestion: struct} ->
      maybe_apply_suggestion(struct, new_status, verified: verify?)
    end)
    |> Ecto.Multi.run(:update_status, fn _, %{get_suggestion: struct} ->
      do_update_status(struct, new_status)
    end)
    |> Sanbase.Repo.transaction()
    |> handle_update_status_result()
  end

  defp handle_update_status_result(
         {:ok, %{get_suggestion: struct, update_status: record, apply_suggestion: maybe_struct}}
       ) do
    action_type =
      if struct.metric_registry_id, do: :update_metric_registry, else: :create_metric_registry

    handle_metric_regisry_action(action_type, maybe_struct)

    {:ok, record}
  end

  defp handle_update_status_result({:error, _name, error, _changes_so_far}), do: {:error, error}

  def undo(id) do
    Ecto.Multi.new()
    |> Ecto.Multi.run(:get_suggestion, fn _, _ -> lock_by_id(id) end)
    |> Ecto.Multi.run(:maybe_apply_suggestions, fn _, %{get_suggestion: struct} ->
      if struct.status == "approved" do
        undo_suggestion(struct)
      else
        {:ok, :noop}
      end
    end)
    |> Ecto.Multi.run(:update_status, fn _, %{get_suggestion: struct} ->
      do_update_status(struct, "pending_approval")
    end)
    |> Sanbase.Repo.transaction()
    |> case do
      {:ok, %{update_status: record, maybe_apply_suggestions: maybe_struct}} ->
        handle_metric_regisry_action(:update_metric_registry, maybe_struct)

        {:ok, record}

      {:error, _name, error, _changes_so_far} ->
        {:error, error}
    end
  end

  defp maybe_apply_suggestion(
         %__MODULE__{status: "pending_approval"} = struct,
         "approved",
         opts
       ),
       do: apply_suggestion(struct, opts)

  defp maybe_apply_suggestion(_struct, _new_status, _opts), do: {:ok, :noop}

  # Read the request with a row lock, so two approvals of the same request at the same
  # time cannot both apply its changes - the second one waits and sees the new status.
  defp lock_by_id(id) do
    from(cs in __MODULE__, where: cs.id == ^id, lock: "FOR UPDATE")
    |> Sanbase.Repo.one()
    |> case do
      %__MODULE__{} = record -> {:ok, record}
      nil -> {:error, "Metric Registry Change Request with id #{id} not found"}
    end
  end

  # Approving or declining is allowed only while the request is pending. Otherwise a
  # request already handled from another page would get its status rewritten without
  # its changes being applied or reverted.
  defp check_pending(%__MODULE__{status: status}, new_status)
       when status != "pending_approval" and new_status in ["approved", "declined"] do
    {:error,
     "The change request is no longer pending, so nothing was changed. Reload the page to see its current status."}
  end

  defp check_pending(_suggestion, _new_status), do: {:ok, :pending}

  # Approve & Verify checks. They run before anything is applied, so a refused request
  # leaves both the metric and the request unchanged.
  defp check_verify(_suggestion, false = _verify?), do: {:ok, :skip}

  defp check_verify(%__MODULE__{metric_registry_id: nil}, true) do
    {:error,
     "Approve & Verify is not allowed for new metrics. Approve the change and verify the metric after it is tested."}
  end

  # Verifying the metric verifies all of its applied changes, not only this one.
  # If it is unverified, other approved changes are still waiting to be tested.
  defp check_verify(%__MODULE__{metric_registry_id: id}, true) do
    case Registry.by_id(id) do
      {:ok, %Registry{is_verified: true}} ->
        {:ok, :verifiable}

      {:ok, %Registry{}} ->
        {:error,
         "Approve & Verify is not allowed while the metric is unverified, because its other changes still need to be tested. Approve the change and verify the metric after it is tested."}

      {:error, error} ->
        {:error, error}
    end
  end

  defp handle_metric_regisry_action(action_type, maybe_struct) do
    if match?(%Registry{}, maybe_struct) do
      Registry.EventEmitter.emit_event({:ok, maybe_struct}, action_type, %{})

      Node.list()
      |> Enum.each(fn node ->
        Node.spawn(node, fn ->
          # The caller is sanbase-admin pod. Emit the event to every of the sanbase-web pods
          # in the cluster.
          # Process the event only by the metric registry subscriber, otherwise the event
          # will be recorded multiple in kafka and trigger multiple notifications
          Registry.EventEmitter.emit_event({:ok, maybe_struct}, action_type, %{
            __only_process_by__: [Sanbase.EventBus.MetricRegistrySubscriber]
          })
        end)
      end)
    end
  end

  defp apply_suggestion(
         %__MODULE__{status: "pending_approval", metric_registry_id: nil} = suggestion,
         _opts
       ) do
    changes = decode_changes(suggestion.changes)
    params = changes_to_changeset_params(%Registry{}, changes)

    # Do not emit an event as this is called from within a transaction.
    Registry.create(params, emit_event: false)
  end

  defp apply_suggestion(%__MODULE__{status: "pending_approval"} = suggestion, opts) do
    with {:ok, metric_registry} <- Registry.by_id(suggestion.metric_registry_id) do
      changes = decode_changes(suggestion.changes)
      apply_changes("change_request_approve", suggestion, metric_registry, changes, opts)
    end
  end

  defp undo_suggestion(%__MODULE__{status: "approved"} = suggestion) do
    with {:ok, metric_registry} <- Registry.by_id(suggestion.metric_registry_id) do
      changes = decode_changes(suggestion.changes) |> ExAudit.Diff.reverse()
      apply_changes("change_request_undo", suggestion, metric_registry, changes, [])
    end
  end

  defp apply_changes(
         change_trigger,
         %__MODULE__{} = suggestion,
         %Registry{} = metric_registry,
         changes,
         opts
       ) do
    params = changes_to_changeset_params(metric_registry, changes)
    maybe_debug_applying_changes(metric_registry, changes, params, suggestion)

    # Do not emit the event as this is called from within a transaction.
    # After the transaction is commited and if the update is applied,
    # update_status/2 or undo/1 will emit the event. This is done so the event is emitted
    # only after the DB changes are commited and not from insite the transaction. If the event
    # is emitted from inside the transaction, the event handler can be invoked before the DB
    # changes are commited and this handler will have no effect.
    # `verified: true` keeps the metric verified (Approve & Verify). It is set in the
    # same update so only one version is recorded - the notifications handler reads
    # only the last version to detect deprecation changes.
    update_opts = [emit_event: false, verified: Keyword.get(opts, :verified, false)]

    case Registry.update(metric_registry, params, update_opts) do
      {:ok, updated_metric_registry} ->
        registry_changeset = Registry.changeset(metric_registry, params)

        {:ok, _} =
          Registry.Changelog.create_changeset(registry_changeset, change_trigger: change_trigger)
          |> Sanbase.Repo.insert()

        {:ok, updated_metric_registry}

      {:error, error} ->
        {:error, error}
    end
  end

  def create_change_suggestion(%Registry{} = registry, params, notes, submitted_by) do
    # After change suggestion is applied, put the metric in a unverified state and mark
    # is as not synced. Someone needs to manually verify the metric after it is tested.
    # When the data is synced between stage and prod, the sync status will be updated.

    # Convert all keys to strings so we don't get error if atom keys come from some caller
    params = Map.new(params, fn {k, v} -> {to_string(k), v} end)

    case Registry.changeset(registry, params) do
      %{valid?: false} = changeset ->
        {:error, changeset}

      %{valid?: true} = changeset ->
        old = changeset.data
        new = changeset |> Ecto.Changeset.apply_changes()

        changes = ExAudit.Diff.diff(old, new) |> encode_changes()

        attrs = %{
          metric_registry_id: registry.id,
          notes: notes,
          submitted_by: submitted_by,
          changes: changes
        }

        do_create(attrs)
    end
  end

  def update_change_suggestion(%__MODULE__{} = suggestion, %Registry{} = registry, params, notes) do
    params = Map.new(params, fn {k, v} -> {to_string(k), v} end)

    case Registry.changeset(registry, params) do
      %{valid?: false} = changeset ->
        {:error, changeset}

      %{valid?: true} = changeset ->
        old = changeset.data
        new = changeset |> Ecto.Changeset.apply_changes()

        changes = ExAudit.Diff.diff(old, new) |> encode_changes()

        suggestion
        |> changeset(%{
          notes: notes,
          changes: changes
        })
        |> Sanbase.Repo.update()
    end
  end

  def encode_changes(changes) do
    changes
    |> :erlang.term_to_binary()
    |> Base.encode64()
  end

  def decode_changes(changes) do
    changes
    |> Base.decode64!()
    |> :erlang.binary_to_term()
  end

  def changes_to_changeset_params(%Registry{} = metric_registry, changes) do
    Enum.reduce(changes, %{}, fn {key, change}, acc ->
      case change do
        {:changed, {:primitive_change, _old, new}} ->
          Map.put(acc, key, new)

        {:changed, [_ | _] = list} ->
          Map.put(acc, key, list_change(Map.fetch!(metric_registry, key), list))
      end
    end)
  end

  # Private

  defp maybe_debug_applying_changes(metric_registry, changes, params, suggestion) do
    # If the debug_applying_changes is set to true, we check if our computation of params
    # is the same as applying the patch via ExAudit. Enabled in tests
    if Config.module_get(__MODULE__, :debug_applying_changes, false) do
      changeset =
        Registry.changeset(metric_registry, params)

      same_as_applying_patch? =
        Ecto.Changeset.apply_changes(changeset) == ExAudit.Patch.patch(metric_registry, changes)

      if !same_as_applying_patch? do
        raise("Applying patch failed for suggestion #{suggestion.id}")
      end
    end
  end

  defp do_update_status(%__MODULE__{} = record, new_status) do
    record
    |> changeset(%{status: new_status})
    |> Sanbase.Repo.update()
  end

  defp list_change(current_value_list, changes_list) when is_list(changes_list) do
    ExAudit.Patch.patch(current_value_list, changes_list)
    |> embeds_to_maps()
  end

  defp embeds_to_maps(list) do
    # In changesets the embeds must be maps, not structs
    list
    |> Enum.map(fn
      struct when is_struct(struct) -> Map.from_struct(struct)
      map when is_map(map) -> map
    end)
  end

  defp do_create(%{metric_registry_id: id} = attrs) when not is_nil(id) do
    # Change request to update an existing record
    %__MODULE__{}
    |> changeset(attrs)
    |> Sanbase.Repo.insert()
  end

  defp do_create(%{} = attrs) do
    # Change request to create a new record
    if unique_metric_registry?(attrs) do
      %__MODULE__{}
      |> changeset(attrs)
      |> Sanbase.Repo.insert()
    else
      {:error,
       "The change request is trying to create a metric registry (metric/data type/fixed paramters combination) that already exists."}
    end
  end

  defp unique_metric_registry?(attrs) do
    changes = decode_changes(attrs.changes)

    params = changes_to_changeset_params(%Registry{}, changes)

    # TODO: Improve hardcoding of data_type and fixed_parameters
    case Registry.by_name(
           params.metric,
           params[:data_type] || "timeseries",
           params[:fixed_parameters] || %{}
         ) do
      {:ok, _} -> false
      {:error, _} -> true
    end
  end
end

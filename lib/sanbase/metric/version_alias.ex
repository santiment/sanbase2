defmodule Sanbase.Metric.VersionAlias do
  @moduledoc ~s"""
  Human-readable names for metric versions: "2.1" is "modern_pit:v1".

  Names always end in `:vN`, so they can never be mistaken for a version ("2.1",
  "Experimental (Weighted Age)"). A version without a row passes through untouched
  as a number, but no plan can use it - access comes from the row's `plan_access`.

  Applied only at the GraphQL boundary (`to_version_num/3` on the way in,
  `to_maps/3` on the way out) from a single `:persistent_term`; everything in
  between keeps seeing the canonical version.

  Every row belongs to a scope (see `Sanbase.Metric.version_scope/1`). A scope sees
  its own rows and the "global" ones; its own win for the same version.

  A row also says where the version can be used (`exposed_in`), which plans may use
  it (`plan_access`, see `Sanbase.Metric.VersionPlanAccess`), whether only the
  Santiment team may see and use it (`team_only`) and its `status`. All are enforced by
  `Sanbase.Billing.Plan.MetricVersionAccess`.
  """

  use Ecto.Schema
  import Ecto.Changeset
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Sanbase.Repo
  alias Sanbase.Metric.VersionPlanAccess

  @type t :: %__MODULE__{}

  @version_name_regex ~r/^[a-z][a-z0-9_]*:v\d+(\.\d+)*$/
  @term_key {__MODULE__, :aliases}
  # Changed by every clear. A load that a clear overlapped may have read rows from
  # before the change, so it does not store them - see `store_aliases/2`.
  @generation_key {__MODULE__, :generation}
  # Admin saves clear the cache on every connected node right away; the TTL is a
  # safety net for a node that missed a broadcast or a direct database edit.
  @ttl_seconds 10 * 60
  # How long a background TTL refresh holds the single-flight lock before another
  # caller may start a replacement (also the retry backoff when a refresh fails).
  @refresh_timeout_seconds 30

  # In the test build each async test keeps its own copy of the cached rows, so it
  # never reads aliases loaded from another test's sandbox. See
  # Sanbase.TestCacheScope (test/support). Other builds use :persistent_term.
  if Application.compile_env(:sanbase, :env) == :test do
    defp term_get(key, default), do: Sanbase.TestCacheScope.term_get(key, default)
    defp term_put(key, value), do: Sanbase.TestCacheScope.term_put(key, value)
    defp term_erase(key), do: Sanbase.TestCacheScope.term_erase(key)
  else
    @compile {:inline, term_get: 2, term_put: 2, term_erase: 1}
    defp term_get(key, default), do: :persistent_term.get(key, default)
    defp term_put(key, value), do: :persistent_term.put(key, value)
    defp term_erase(key), do: :persistent_term.erase(key)
  end

  @scopes ["global", "github", "social"]
  @no_aliases %{by_num: %{}, by_name: %{}}

  # The products a version can be used in, keyed by `exposed_in`.
  @exposures %{
    "all" => ["SANAPI", "SANBASE"],
    "api_only" => ["SANAPI"],
    "sanbase_only" => ["SANBASE"]
  }

  @doc "The scopes a row can belong to."
  @spec scopes() :: [String.t()]
  def scopes(), do: @scopes

  @doc "The values of `exposed_in`."
  @spec exposures() :: [String.t()]
  def exposures(), do: Map.keys(@exposures)

  schema "metric_version_aliases" do
    field(:scope, :string, default: "global")
    field(:version_num, :string)
    field(:version_name, :string)
    field(:description, :string)
    field(:exposed_in, :string, default: "all")
    # Seen and used only by @santiment.net users, who still need the plan access (or,
    # for an Experimental version, alpha access).
    field(:team_only, :boolean, default: false)
    # alpha/beta/released. Released adds no limit: the metric's own status applies.
    field(:status, :string, default: "released")

    has_many(:plan_access, VersionPlanAccess)

    timestamps()
  end

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(%__MODULE__{} = version_alias, attrs) do
    version_alias
    |> cast(attrs, [
      :scope,
      :version_num,
      :version_name,
      :description,
      :exposed_in,
      :team_only,
      :status
    ])
    |> update_change(:version_num, &trim/1)
    |> update_change(:version_name, &trim/1)
    |> validate_required([:scope, :version_num, :version_name, :exposed_in, :team_only, :status])
    |> validate_inclusion(:scope, @scopes)
    |> validate_inclusion(:exposed_in, Map.keys(@exposures))
    |> validate_default_version_exposed()
    |> validate_team_only()
    |> validate_inclusion(:status, Sanbase.Metric.Registry.allowed_statuses())
    |> check_constraint(:status,
      name: :metric_version_aliases_status_check,
      message: "is invalid"
    )
    |> validate_default_version_released()
    |> validate_format(:version_name, @version_name_regex,
      message: "must look like modern_pit:v1 - lowercase, digits, underscores, then :vN or :vN.N"
    )
    |> validate_change(:version_num, fn :version_num, num ->
      if looks_like_version_name?(num),
        do: [version_num: "looks like a name, not a version"],
        else: []
    end)
    |> unique_constraint([:scope, :version_num],
      error_key: :version_num,
      message: "already has a name"
    )
    |> unique_constraint([:scope, :version_name],
      error_key: :version_name,
      message: "is already the name of another version"
    )
  end

  # Requests without a version get the default one, so it has to work everywhere.
  defp validate_default_version_exposed(changeset) do
    if get_field(changeset, :version_num) == Sanbase.Metric.default_version() and
         get_field(changeset, :exposed_in) != "all" do
      add_error(changeset, :exposed_in, "must be all for the default version")
    else
      changeset
    end
  end

  # The default version is available to everyone, so it cannot be limited to the team.
  defp validate_team_only(changeset) do
    if get_field(changeset, :team_only) == true and
         get_field(changeset, :version_num) == Sanbase.Metric.default_version(),
       do: add_error(changeset, :team_only, "cannot be set for the default version"),
       else: changeset
  end

  # Access checks skip the default version, so a status on it would never apply.
  defp validate_default_version_released(changeset) do
    if get_field(changeset, :status) != "released" and
         get_field(changeset, :version_num) == Sanbase.Metric.default_version(),
       do: add_error(changeset, :status, "must be released for the default version"),
       else: changeset
  end

  # A cleared form field arrives as a change to nil.
  defp trim(nil), do: nil
  defp trim(string), do: String.trim(string)

  @doc "Drop the cached rows on every node; each reloads on its next read."
  @spec clear_cache() :: :ok
  def clear_cache() do
    clear_local_cache()

    for node <- Node.list() do
      Node.spawn(node, __MODULE__, :clear_local_cache, [])
    end

    :ok
  end

  @doc false
  # The generation changes before the erase, so a load running across them sees it.
  def clear_local_cache() do
    term_put(@generation_key, make_ref())
    term_erase(@term_key)
    :ok
  end

  @doc """
  Name to canonical version. Anything not shaped like a name passes through.

  The names of team-only versions are unknown unless `include_team_only?: true` is
  given, so a caller outside the team cannot tell they exist.
  """
  @spec to_version_num(String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, String.t()}
  def to_version_num(input, scope \\ "global", opts \\ []) when is_binary(input) do
    if not looks_like_version_name?(input) do
      {:ok, input}
    else
      %{by_name: by_name, by_num: by_num} = aliases(scope)
      include_team_only? = Keyword.get(opts, :include_team_only?, false)

      case Map.fetch(by_name, input) do
        {:ok, num} ->
          if include_team_only? or not team_only?(by_num[num]),
            do: {:ok, num},
            else: unknown_name_error(input, by_name, by_num, include_team_only?)

        :error ->
          unknown_name_error(input, by_name, by_num, include_team_only?)
      end
    end
  end

  defp unknown_name_error(input, by_name, by_num, include_team_only?) do
    known =
      for({name, num} <- by_name, include_team_only? or not team_only?(by_num[num]), do: name)
      |> Enum.sort()
      |> Enum.join(", ")

    {:error,
     "#{inspect(input)} is not a known version name. Known names: #{known}. " <>
       "Numeric versions are always accepted."}
  end

  @doc """
  Versions decorated for `availableVersions`. The name falls back to the version itself.

  The name and description of a team-only version are left out unless
  `include_team_only?: true` is given, as in `to_version_num/3`.
  """
  @spec to_maps([String.t()], String.t(), keyword()) :: [map()]
  def to_maps(versions, scope \\ "global", opts \\ []) when is_list(versions) do
    %{by_num: by_num} = aliases(scope)
    include_team_only? = Keyword.get(opts, :include_team_only?, false)

    Enum.map(versions, fn version ->
      row = Map.get(by_num, version)
      # A version that became team-only after it was checked shows no name or
      # description to a caller outside the team.
      row = if team_only?(row) and not include_team_only?, do: nil, else: row

      %{
        version: version,
        version_num: version,
        version_name: (row && row.version_name) || version,
        description: row && row.description
      }
    end)
  end

  @doc "Canonical version to its name. Falls back to the version itself."
  @spec to_version_name(String.t(), String.t()) :: String.t()
  def to_version_name(version_num, scope \\ "global") when is_binary(version_num) do
    %{by_num: by_num} = aliases(scope)

    case Map.get(by_num, version_num) do
      %{version_name: name} -> name
      nil -> version_num
    end
  end

  @doc "The row of a canonical version, with its `plan_access`, or nil."
  @spec get(String.t(), String.t()) :: t() | nil
  def get(version_num, scope \\ "global") when is_binary(version_num) do
    %{by_num: by_num} = aliases(scope)
    Map.get(by_num, version_num)
  end

  @doc "Like `get/2`, but `:error` when the rows cannot be read, so a failed read is not taken for a missing row."
  @spec fetch(String.t(), String.t()) :: {:ok, t() | nil} | :error
  def fetch(version_num, scope \\ "global") when is_binary(version_num) do
    with {:ok, aliases_by_scope} <- aliases_by_scope() do
      %{by_num: by_num} = Map.get(aliases_by_scope, scope, @no_aliases)
      {:ok, Map.get(by_num, version_num)}
    end
  end

  @doc "Every row the scope sees."
  @spec rows(String.t()) :: [t()]
  def rows(scope \\ "global") do
    %{by_num: by_num} = aliases(scope)
    Map.values(by_num)
  end

  @doc "Every row of every scope with its `plan_access`, read from the database."
  @spec list_with_plan_access() :: [t()]
  def list_with_plan_access() do
    from(a in __MODULE__, preload: :plan_access)
    |> Repo.all()
    |> Enum.sort_by(
      &{Enum.find_index(@scopes, fn s -> s == &1.scope end), sort_key(&1.version_num)}
    )
  end

  @doc "The row with its `plan_access`, read from the database."
  @spec get_with_plan_access!(integer() | String.t()) :: t()
  def get_with_plan_access!(id), do: __MODULE__ |> Repo.get!(id) |> Repo.preload(:plan_access)

  @spec create(map()) :: {:ok, t()} | {:error, Ecto.Changeset.t()}
  def create(attrs) do
    %__MODULE__{}
    |> changeset(attrs)
    |> Repo.insert()
    |> tap(&clear_cache_on_ok/1)
  end

  @doc """
  Update the row. Plan access for a product the version is no longer exposed in is
  deleted with it - it could never match, and would come back silently if the
  version were exposed there again.
  """
  @spec update(t(), map()) :: {:ok, t()} | {:error, Ecto.Changeset.t()}
  def update(%__MODULE__{} = version_alias, attrs) do
    if locked?(version_alias),
      do: locked_error(version_alias),
      else: do_update(version_alias, attrs)
  end

  defp do_update(version_alias, attrs) do
    Ecto.Multi.new()
    |> Ecto.Multi.update(:version_alias, changeset(version_alias, attrs))
    |> Ecto.Multi.delete_all(:unexposed_plan_access, fn %{version_alias: updated} ->
      from(p in VersionPlanAccess,
        where:
          p.version_alias_id == ^updated.id and
            p.product not in ^Map.fetch!(@exposures, updated.exposed_in)
      )
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{version_alias: updated}} ->
        clear_cache()
        {:ok, updated}

      {:error, :version_alias, changeset, _changes} ->
        {:error, changeset}
    end
  end

  @doc "Delete the row and its plan access."
  @spec delete(t()) :: {:ok, t()} | {:error, Ecto.Changeset.t()}
  def delete(%__MODULE__{} = version_alias) do
    if locked?(version_alias),
      do: locked_error(version_alias),
      else: version_alias |> Repo.delete() |> tap(&clear_cache_on_ok/1)
  end

  @doc """
  Whether the row is the global row of the default version. Every request without a
  version uses it and every plan has it, so it cannot be changed or deleted -
  renaming or deleting it would break every client that sends its name. A scope's
  own row for it can be, as the global one is there to fall back to.
  """
  @spec locked?(t()) :: boolean()
  def locked?(%__MODULE__{scope: scope, version_num: num}),
    do: scope == "global" and num == Sanbase.Metric.default_version()

  @doc false
  def locked_error(%__MODULE__{} = version_alias) do
    {:error,
     version_alias
     |> change()
     |> add_error(:version_num, "is the default version, which cannot be changed or deleted")}
  end

  defp clear_cache_on_ok({:ok, _}), do: clear_cache()
  defp clear_cache_on_ok(_), do: :ok

  @doc """
  Sorts versions numerically ("2.0" before "10.0"). Non-numeric parts
  ("Experimental (Weighted Age)") sort first instead of raising.
  """
  @spec sort_key(String.t()) :: [integer()]
  def sort_key(version) do
    version
    |> String.split(".")
    |> Enum.map(fn part ->
      case Integer.parse(part) do
        {int, ""} -> int
        _ -> -1
      end
    end)
  end

  @doc """
  Whether the version can be used in the product ("SANAPI" or "SANBASE"). A version
  without a row is exposed everywhere.
  """
  @spec exposed_in?(t() | nil, String.t()) :: boolean()
  def exposed_in?(nil, _product), do: true

  def exposed_in?(%__MODULE__{exposed_in: exposed_in}, product),
    do: product in Map.get(@exposures, exposed_in, [])

  @doc "Whether only the Santiment team may see and use the version. No row is not."
  @spec team_only?(t() | nil) :: boolean()
  def team_only?(%__MODULE__{team_only: true}), do: true
  def team_only?(_), do: false

  # Only the shape ("modern_pit:v1"), not whether such a name exists. Versions never
  # have this shape (see `changeset/2`), so anything else is a version number.
  defp looks_like_version_name?(input), do: Regex.match?(@version_name_regex, input)

  defp aliases(scope) do
    case aliases_by_scope() do
      {:ok, aliases_by_scope} -> Map.get(aliases_by_scope, scope, @no_aliases)
      :error -> @no_aliases
    end
  end

  defp aliases_by_scope() do
    now = monotonic_seconds()

    case term_get(@term_key, :undefined) do
      {aliases_by_scope, loaded_at, _refresh_flag} when now - loaded_at < @ttl_seconds ->
        {:ok, aliases_by_scope}

      {stale_aliases, _loaded_at, refresh_flag} ->
        maybe_refresh_async(refresh_flag, now)
        {:ok, stale_aliases}

      :undefined ->
        load_aliases()
    end
  end

  # Atomic single-flight refresh: exactly one caller flips the refresh flag and spawns
  # a task while everyone else keeps reading `stale_aliases`. If the task hangs or fails
  # (leaving the flag at `now`), another caller may take over after `@refresh_timeout_seconds`.
  defp maybe_refresh_async(refresh_flag, now) do
    started_at = :atomics.get(refresh_flag, 1)

    if started_at == 0 or now - started_at >= @refresh_timeout_seconds do
      case :atomics.compare_exchange(refresh_flag, 1, started_at, now) do
        :ok ->
          generation = term_get(@generation_key, nil)

          start_refresh_task(fn ->
            refresh_aliases(generation, refresh_flag, now)
          end)

        _already_refreshing ->
          :ok
      end
    end
  end

  defp start_refresh_task(fun) do
    if Process.whereis(Sanbase.TaskSupervisor) do
      case Task.Supervisor.start_child(Sanbase.TaskSupervisor, fun) do
        {:ok, _pid} ->
          :ok

        {:error, reason} ->
          Logger.warning("Failed to start metric version alias refresh: #{inspect(reason)}")
      end
    else
      spawn(fun)
      :ok
    end
  end

  defp refresh_aliases(generation, refresh_flag, started_at) do
    if term_get(@generation_key, nil) == generation do
      case fetch_aliases() do
        {:ok, aliases_by_scope} ->
          # Skip if a newer refresh already took over or replaced the cache entry.
          if :atomics.get(refresh_flag, 1) == started_at and
               match?({_, _, ^refresh_flag}, term_get(@term_key, :undefined)) do
            store_aliases(aliases_by_scope, generation)
          end

        :error ->
          :ok
      end
    end
  end

  # Synchronous load for a cold cache. On failure nothing is stored so the next read
  # retries.
  defp load_aliases() do
    generation = term_get(@generation_key, nil)

    case fetch_aliases() do
      {:ok, aliases_by_scope} ->
        store_aliases(aliases_by_scope, generation)
        {:ok, aliases_by_scope}

      :error ->
        :error
    end
  end

  # Nothing is stored when a clear ran during the load: the rows may predate the change
  # it was for.
  defp store_aliases(aliases_by_scope, generation) do
    if term_get(@generation_key, nil) == generation do
      term_put(@term_key, {aliases_by_scope, monotonic_seconds(), :atomics.new(1, signed: true)})

      # A clear changes the generation before it erases, so one that ran between the
      # check and the put is seen here - drop what may be stale.
      if term_get(@generation_key, nil) != generation,
        do: term_erase(@term_key)
    end
  end

  defp fetch_aliases() do
    rows_by_scope =
      Repo.all(from(a in __MODULE__, where: a.scope in ^@scopes, preload: :plan_access))
      |> Enum.group_by(& &1.scope)

    global_rows = Map.get(rows_by_scope, "global", [])

    aliases_by_scope =
      Map.new(@scopes, fn
        "global" -> {"global", index(global_rows)}
        scope -> {scope, index(global_rows ++ Map.get(rows_by_scope, scope, []))}
      end)

    {:ok, aliases_by_scope}
  rescue
    e ->
      Logger.error("Failed to load metric version aliases: #{Exception.message(e)}")

      # A dropped database connection fixes itself on the next read. Anything else
      # is a bug, and every read retries it, so the Sentry throttle keeps it in check.
      if not is_struct(e, DBConnection.ConnectionError) do
        Sentry.capture_exception(e,
          stacktrace: __STACKTRACE__,
          fingerprint: ["metric_version_alias_load_failed", inspect(e.__struct__)]
        )
      end

      :error
  end

  # Strictly positive monotonic seconds, so 0 in the atomic refresh flag always means idle.
  defp monotonic_seconds() do
    System.convert_time_unit(
      System.monotonic_time() - :erlang.system_info(:start_time),
      :native,
      :second
    ) + 1
  end

  # Later rows win, and the name of an overridden row is dropped with it.
  defp index(rows) do
    by_num = Map.new(rows, &{&1.version_num, &1})

    by_name =
      rows
      |> Enum.filter(&(by_num[&1.version_num] == &1))
      |> Map.new(&{&1.version_name, &1.version_num})

    %{by_num: by_num, by_name: by_name}
  end
end

defprotocol Sanbase.Alert.Settings do
  @moduledoc ~s"""
  A protocol that must be implemented by all trigger settings.

  Every trigger has settings that define how it is evaluated, how it's cached
  and how to check if the evaluated alert is triggered.

  After creating the module 3 things should be done in order to run the signal:
  - Add a map between the StructMapTransformation
  """

  @spec evaluate(map(), map()) :: {:ok, map} | {:error, any()}
  def evaluate(trigger_settings, trigger)

  @spec triggered?(struct()) :: boolean()
  def triggered?(trigger)

  @spec cache_key(struct()) :: String.t() | :nocache
  def cache_key(trigger)
end

defprotocol Sanbase.Alert.History do
  @spec historical_trigger_points(struct(), String.t()) :: {:ok, list(any())} | {:error, any()}
  def historical_trigger_points(trigger, cooldown)
end

defmodule Sanbase.Alert.Trigger do
  @moduledoc ~s"""
  Module that represents an embedded schema that is used in UserTrigger`s `jsonb`
  column. It represents a trigger, providing some common fields:
    - `is_public` - boolean, indicating if other people can see that trigger
    - `last_triggered` - the last datetime when it was triggered
    - `cooldown` - after how long the trigger can be triggered and sent again.
    - `settings` field is a map that gets converted to one of the available
  TriggerSettings modules. They implement a protocol that allows the evaluator
  to easily process them.
  """
  use Ecto.Schema
  use Vex.Struct

  import Ecto.Changeset

  alias __MODULE__

  embedded_schema do
    field(:settings, :map)
    field(:is_frozen, :boolean, default: false)
    field(:title, :string)
    field(:description, :string)
    field(:is_public, :boolean, default: false)
    field(:last_triggered, :map, default: %{})
    field(:cooldown, :string, default: "24h")
    field(:icon_url, :string)
    field(:is_active, :boolean, default: true)
    field(:is_repeating, :boolean, default: true)
    # Failed-sends streak, used to auto-disable alerts. Set while all send
    # attempts fail, cleared on the first successful send.
    field(:failing_since, :utc_datetime)
    field(:failed_attempts, :integer, default: 0)
    field(:consecutive_failed_days, :integer, default: 0)
    field(:last_failed_on, :date)
  end

  @type t :: %__MODULE__{
          settings: map() | struct(),
          is_public: boolean(),
          cooldown: String.t(),
          last_triggered: map(),
          title: String.t(),
          description: String.t(),
          icon_url: String.t(),
          is_active: boolean(),
          is_repeating: boolean(),
          failing_since: DateTime.t() | nil,
          failed_attempts: non_neg_integer(),
          consecutive_failed_days: non_neg_integer(),
          last_failed_on: Date.t() | nil
        }

  @doc false
  @fields [
    :settings,
    :is_public,
    :is_frozen,
    :cooldown,
    :last_triggered,
    :title,
    :description,
    :icon_url,
    :is_active,
    :is_repeating,
    :failing_since,
    :failed_attempts,
    :consecutive_failed_days,
    :last_failed_on
  ]

  def create_changeset(%__MODULE__{} = trigger, args \\ %{}) do
    trigger
    |> cast(args, @fields)
    |> validate_required([:settings, :title])
    |> validate_change(:icon_url, &validate_url/2)
  end

  def update_changeset(%__MODULE__{} = trigger, args \\ %{}) do
    trigger
    |> cast(args, @fields)
    |> validate_change(:icon_url, &validate_url/2)
  end

  defp validate_url(:icon_url, url) do
    case Sanbase.Utils.Validation.valid_url?(url) do
      :ok -> []
      {:error, reason} -> [icon_url: reason]
    end
  end

  def payload_to_string(%Trigger{settings: %{payload: {template, kv}}}) do
    Sanbase.TemplateEngine.run!(template, params: kv)
  end

  def payload_to_string({template, kv}) do
    Sanbase.TemplateEngine.run!(template, params: kv)
  end

  def get_filtered_target(%Trigger{settings: %{target: target}} = trigger) do
    remove_targets_on_cooldown(target, trigger)
  end

  def evaluate(%Trigger{settings: trigger_settings} = trigger) do
    case valid_watchlists_access?(trigger_settings) do
      :ok -> do_evaluate(trigger)
      {:error, error} -> {:error, {:disable_alert, error}}
    end
  end

  # An alert can be created only on watchlists that are public or owned by the alert
  # owner, but a watchlist can be made private later. Such alerts are disabled.
  defp valid_watchlists_access?(%{owner_user_id: owner_user_id} = settings)
       when is_integer(owner_user_id),
       do: Sanbase.Alert.Validation.Target.valid_watchlists_access?(settings, owner_user_id)

  defp valid_watchlists_access?(_settings), do: :ok

  defp do_evaluate(%Trigger{settings: %{target: target} = trigger_settings} = trigger) do
    filtered_target = remove_targets_on_cooldown(target, trigger)
    trigger_settings = %{trigger_settings | filtered_target: filtered_target}

    case filtered_target do
      %{list: []} ->
        settings = %{trigger_settings | triggered?: false}
        {:ok, %{trigger | settings: settings}}

      _ ->
        case Sanbase.Alert.Settings.evaluate(trigger_settings, trigger) do
          {:ok, trigger_settings} ->
            trigger = %{trigger | settings: trigger_settings}
            {:ok, trigger}

          {:error, error} ->
            {:error, error}
        end
    end
  end

  @spec historical_trigger_points(Sanbase.Alert.Trigger.t()) :: {:error, any} | {:ok, [any]}
  def historical_trigger_points(%Trigger{settings: trigger_settings, cooldown: cooldown}) do
    Sanbase.Alert.History.historical_trigger_points(trigger_settings, cooldown)
  end

  def triggered?(%Trigger{settings: trigger_settings}) do
    Sanbase.Alert.Settings.triggered?(trigger_settings)
  end

  def cache_key(%Trigger{settings: trigger_settings}) do
    case Sanbase.Alert.Settings.cache_key(trigger_settings) do
      :nocache ->
        :nocache

      key ->
        {maybe_add_owner_to_cache_key(key, trigger_settings),
         settings_fingerprint(trigger_settings)}
    end
  end

  # Fields that hold evaluation state or do not change the evaluated result.
  # `owner_user_id` matters only for watchlist targets, which add it to the key above.
  @fingerprint_excluded_fields [
    :__struct__,
    :filtered_target,
    :triggered?,
    :payload,
    :template_kv,
    :state,
    :owner_user_id,
    :channel
  ]

  # The evaluated result, its `template_kv` included, is shared by every trigger with
  # the same key. The settings-specific keys list only the fields the data depends on,
  # but the notification text also uses user-written fields such as `template` and
  # `extra_explanation`. So the key covers all the settings: triggers share a result
  # only when their settings are the same. A field missing from the list above only
  # makes fewer triggers share a result.
  defp settings_fingerprint(%{} = settings) do
    settings
    |> Map.drop(@fingerprint_excluded_fields)
    |> Sanbase.Cache.hash()
  end

  defguardp is_watchlist_target(target)
            when is_map_key(target, :watchlist_id) or is_map_key(target, :user_list)

  @doc ~s"""
  Drop `owner_user_id` from a trigger whose cache key does not include the owner, so a
  shared cached evaluation cannot depend on the first caller's user id.
  """
  def strip_owner_unless_keyed(%Trigger{settings: %{target: target}} = trigger)
      when is_watchlist_target(target),
      do: trigger

  def strip_owner_unless_keyed(%Trigger{settings: %{owner_user_id: _} = settings} = trigger) do
    %{trigger | settings: %{settings | owner_user_id: nil}}
  end

  def strip_owner_unless_keyed(%Trigger{} = trigger), do: trigger

  # A watchlist target resolves to different projects for different owners, as
  # only public watchlists and the owner's private ones are resolved.
  defp maybe_add_owner_to_cache_key(key, %{target: target, owner_user_id: owner_user_id})
       when is_watchlist_target(target),
       do: {key, owner_user_id}

  defp maybe_add_owner_to_cache_key(key, _settings), do: key

  def last_triggered(%Trigger{last_triggered: lt}, _target) when map_size(lt) == 0, do: nil

  def last_triggered(%Trigger{last_triggered: lt}, target) do
    case Map.get(lt, target) do
      nil -> nil
      last_triggered -> last_triggered |> Sanbase.Utils.DateTime.from_iso8601!()
    end
  end

  def has_cooldown?(%Trigger{} = trigger, target) do
    case last_triggered(trigger, target) do
      nil ->
        false

      %DateTime{} = target_last_triggered ->
        DateTime.compare(
          Sanbase.Utils.DateTime.after_interval(trigger.cooldown, target_last_triggered),
          Timex.now()
        ) == :gt
    end
  end

  def human_readable_settings_type(type) do
    type
    |> String.replace("_", " ")
    |> String.split()
    |> Enum.map(&String.capitalize/1)
    |> Enum.join(" ")
  end

  defp remove_targets_on_cooldown(%{user_list: user_list_id}, trigger) do
    remove_targets_on_cooldown(%{watchlist_id: user_list_id}, trigger)
  end

  defp remove_targets_on_cooldown(%{watchlist_id: watchlist_id}, trigger) do
    owner_user_id = Map.get(trigger.settings, :owner_user_id)

    case Sanbase.UserList.fetch_accessible({:watchlist_id, watchlist_id}, owner_user_id) do
      {:error, _} ->
        %{list: [], type: :slug}

      {:ok, watchlist} ->
        case Sanbase.UserList.get_projects(watchlist) do
          {:ok, %{projects: projects}} ->
            projects
            |> Enum.map(& &1.slug)
            |> remove_targets_on_cooldown(trigger, :slug)

          {:error, _error} ->
            []
        end
    end
  end

  defp remove_targets_on_cooldown(%{market_segments: market_segments} = target, trigger) do
    combinator = Map.get(target, :market_segments_combinator, "and")

    projects =
      case combinator do
        "and" -> Sanbase.Project.List.by_market_segment_all_of(market_segments)
        "or" -> Sanbase.Project.List.by_market_segment_any_of(market_segments)
      end

    Enum.map(projects, & &1.slug)
    |> remove_targets_on_cooldown(trigger, :slug)
  end

  defp remove_targets_on_cooldown(%{slug: slug}, trigger)
       when is_binary(slug) or is_list(slug) do
    slug
    |> List.wrap()
    |> remove_targets_on_cooldown(trigger, :slug)
  end

  defp remove_targets_on_cooldown(%{word: slug}, trigger)
       when is_binary(slug) or is_list(slug) do
    slug
    |> List.wrap()
    |> remove_targets_on_cooldown(trigger, :word)
  end

  defp remove_targets_on_cooldown(%{text: text}, trigger)
       when is_binary(text) do
    text
    |> List.wrap()
    |> remove_targets_on_cooldown(trigger, :text)
  end

  defp remove_targets_on_cooldown(%{eth_address: address}, trigger)
       when is_binary(address) or is_list(address) do
    address
    |> List.wrap()
    |> Enum.map(&Sanbase.BlockchainAddress.to_internal_format/1)
    |> remove_targets_on_cooldown(trigger, :eth_address)
  end

  defp remove_targets_on_cooldown(%{address: address}, trigger)
       when is_binary(address) or is_list(address) do
    address
    |> List.wrap()
    |> Enum.map(&Sanbase.BlockchainAddress.to_internal_format/1)
    |> remove_targets_on_cooldown(trigger, :address)
  end

  defp remove_targets_on_cooldown(target, trigger) do
    target
    |> List.wrap()
    |> remove_targets_on_cooldown(trigger, :slug)
  end

  defp remove_targets_on_cooldown(target_list, trigger, type) when is_list(target_list) do
    target_list =
      target_list
      |> Enum.reject(&Sanbase.Alert.Trigger.has_cooldown?(trigger, &1))

    %{list: target_list, type: type}
  end
end

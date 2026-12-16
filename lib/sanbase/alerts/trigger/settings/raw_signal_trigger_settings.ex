defmodule Sanbase.Alert.Trigger.RawSignalTriggerSettings do
  @moduledoc ~s"""
  An alert based on the ClickHouse signals.

  The signal we're following is configured via the 'signal' parameter

  Example parameters:
  ```
  %{
    type: "raw_signal_data",
    signal: "mvrv_usd_30d_lower_zone"
    channel: "telegram",
    target: %{slug: ["ethereum", "bitcoin"]},
    time_window: "10d"
  }
  ```
  The above parameters mean: Fire an alert if there is a record in CH signals table for:
  1. signal: `mvrv_usd_30d_lower_zone`
  2. assets: "ethereum" or "bitcoin"
  3. in the interval: [now()-10d, now()]
  and send it to this telegram channel.
  """

  use Vex.Struct
  use Sanbase.Alert.Trigger.Settings.TriggerSettingsBase, trigger_type: "raw_signal_data"

  import Sanbase.Utils.Validation
  import Sanbase.Utils.DateTime, only: [round_datetime: 1, str_to_sec: 1]

  alias __MODULE__
  alias Sanbase.Project
  alias Sanbase.Alert.Type
  alias Sanbase.Cache
  alias Sanbase.Signal

  @enforce_keys [:type, :channel, :signal, :target]
  defstruct [
              type: @trigger_type,
              signal: nil,
              channel: nil,
              target: nil,
              time_window: "1d"
            ] ++ TriggerSettingsBase.private_struct_fields()

  @type t :: %__MODULE__{
          signal: Type.signal(),
          type: Type.trigger_type(),
          channel: Type.channel(),
          target: Type.complex_target(),
          time_window: Type.time_window(),
          # Private fields, not stored in DB.
          filtered_target: Type.filtered_target(),
          triggered?: boolean(),
          payload: Type.payload(),
          template_kv: Type.template_kv()
        }

  validates(:signal, &valid_signal?/1)
  validates(:time_window, &valid_time_window?/1)

  def new(settings) do
    struct(RawSignalTriggerSettings, settings)
  end

  def get_data(%{} = settings) do
    %{filtered_target: %{list: target_list, type: _type}} = settings

    with {:ok, data} <- fetch_signal(target_list, settings) do
      fired_slugs = Enum.map(data, & &1.slug)

      data =
        target_list
        |> Enum.filter(fn slug -> slug in fired_slugs end)

      {:ok, data}
    end
  end

  defp fetch_signal(slug_or_slugs, settings) do
    %{signal: signal, time_window: time_window} = settings

    cache_key =
      {__MODULE__, :fetch_raw_signal_data, signal, slug_or_slugs, time_window,
       round_datetime(Timex.now())}
      |> Sanbase.Cache.hash()

    %{from: from, to: to} = timerange_params(settings)

    Cache.get_or_store(cache_key, fn ->
      Signal.raw_data([signal], %{slug: slug_or_slugs}, from, to)
    end)
  end

  defp timerange_params(%RawSignalTriggerSettings{} = settings) do
    interval_seconds = str_to_sec(settings.time_window)
    now = Timex.now()

    %{
      from: Timex.shift(now, seconds: -interval_seconds),
      to: now
    }
  end

  defimpl Sanbase.Alert.Settings, for: RawSignalTriggerSettings do
    import Sanbase.Alert.Utils

    alias Sanbase.Alert.OperationText
    alias Sanbase.Alert.Trigger.Settings.TriggerSettingsBase

    def triggered?(%RawSignalTriggerSettings{triggered?: triggered}), do: triggered

    def evaluate(%RawSignalTriggerSettings{} = settings, _trigger) do
      TriggerSettingsBase.default_evaluate(RawSignalTriggerSettings, settings, fn data ->
        build_result(data, settings)
      end)
    end

    defp build_result(
           fired_slugs,
           %RawSignalTriggerSettings{filtered_target: %{list: slugs}} = settings
         ) do
      template_kv =
        Enum.reduce(fired_slugs, %{}, fn slug, acc ->
          if slug in slugs do
            Map.put(acc, slug, template_kv(settings, slug))
          else
            acc
          end
        end)

      settings =
        case template_kv != %{} do
          true ->
            %{settings | triggered?: true, template_kv: template_kv}

          false ->
            %{settings | triggered?: false}
        end

      {:ok, settings}
    end

    def cache_key(%RawSignalTriggerSettings{} = settings) do
      construct_cache_key([
        settings.type,
        settings.signal,
        settings.target,
        settings.time_window
      ])
    end

    defp template_kv(settings, slug) do
      project = Project.by_slug(slug)

      {:ok, human_readable_name} = Sanbase.Signal.human_readable_name(settings.signal)

      {details_template, details_kv} = OperationText.details(:signal, settings)

      kv =
        %{
          type: settings.type,
          signal: settings.signal,
          project_name: project.name,
          project_slug: project.slug,
          project_ticker: project.ticker,
          sanbase_project_link: "https://app.santiment.net/charts?slug=#{project.slug}",
          signal_human_readable_name: human_readable_name
        }
        |> OperationText.merge_kvs(details_kv)

      template = """
      🔔 [\#{{project_ticker}}]({{sanbase_project_link}}) | {{signal_human_readable_name}} signal fired for *{{project_name}}*.

      #{details_template}
      """

      {template, kv}
    end
  end
end

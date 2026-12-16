defmodule Sanbase.Alert.EvaluatorCacheIsolationTest do
  @moduledoc ~s"""
  Alerts with the same data settings share one evaluation through the evaluator cache.
  The notification text of one user must never reach another.
  """
  use Sanbase.DataCase, async: false

  import Sanbase.Factory
  import Sanbase.TestHelpers

  alias Sanbase.Alert.{Evaluator, Trigger, UserTrigger}
  alias Sanbase.Alert.Trigger.MetricTriggerSettings

  setup do
    clean_task_supervisor_children()
    Sanbase.Cache.clear_all(:alerts_evaluator_cache)

    project = insert(:random_project)

    Mimic.stub(Sanbase.Clickhouse.MetricAdapter, :aggregated_timeseries_data, fn _, _, _, _, _ ->
      {:ok, %{project.slug => 5000}}
    end)

    %{project: project}
  end

  defp create_trigger(project, settings_overrides) do
    user = insert(:user, user_settings: %{settings: %{alert_notify_telegram: true}})

    Sanbase.Accounts.UserSettings.set_telegram_chat_id(
      user.id,
      System.unique_integer([:positive])
    )

    settings =
      Map.merge(
        %{
          type: "metric_signal",
          metric: "active_addresses_24h",
          target: %{slug: project.slug},
          channel: "telegram",
          operation: %{above: 300}
        },
        settings_overrides
      )

    {:ok, trigger} =
      UserTrigger.create_user_trigger(user, %{
        title: "Generic title",
        is_public: false,
        cooldown: "12h",
        settings: settings
      })

    trigger
  end

  test "each alert is sent with its own extra explanation", %{project: project} do
    first = create_trigger(project, %{extra_explanation: "first user's private note"})
    second = create_trigger(project, %{extra_explanation: "second user's private note"})

    payloads =
      MetricTriggerSettings.type()
      |> UserTrigger.get_active_triggers_by_type()
      |> Evaluator.run()
      |> Map.new(fn ut -> {ut.id, ut.trigger.settings.payload |> Map.values() |> hd()} end)

    assert payloads[first.id] =~ "first user's private note"
    refute payloads[first.id] =~ "second user's private note"

    assert payloads[second.id] =~ "second user's private note"
    refute payloads[second.id] =~ "first user's private note"
  end

  describe "Trigger.cache_key/1" do
    defp trigger(overrides) do
      settings =
        struct!(
          MetricTriggerSettings,
          Map.merge(
            %{
              type: MetricTriggerSettings.type(),
              metric: "active_addresses_24h",
              target: %{slug: "santiment"},
              channel: "telegram",
              operation: %{above: 300}
            },
            overrides
          )
        )

      %Trigger{settings: settings}
    end

    test "differs per user-written text" do
      base = Trigger.cache_key(trigger(%{}))

      refute Trigger.cache_key(trigger(%{template: "my template"})) == base
      refute Trigger.cache_key(trigger(%{extra_explanation: "my note"})) == base
    end

    test "is shared between alerts whose settings differ only in the channel or state" do
      base = Trigger.cache_key(trigger(%{}))

      assert Trigger.cache_key(trigger(%{channel: "email"})) == base
      assert Trigger.cache_key(trigger(%{owner_user_id: 1, triggered?: true})) == base
    end
  end
end

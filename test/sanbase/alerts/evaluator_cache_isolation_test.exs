defmodule Sanbase.Alert.EvaluatorCacheIsolationTest do
  @moduledoc ~s"""
  Alerts with the same data settings share one evaluation through the evaluator cache.
  The notification text of one user must never reach another.
  """
  use Sanbase.DataCase, async: false

  import Sanbase.Factory
  import Sanbase.TestHelpers

  alias Sanbase.Alert.{Evaluator, Settings, Trigger, UserTrigger}

  alias Sanbase.Alert.Trigger.{
    DailyMetricTriggerSettings,
    MetricTriggerHelper,
    MetricTriggerSettings,
    RawSignalTriggerSettings,
    SignalTriggerSettings,
    WalletAssetsHeldTriggerSettings
  }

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

    test "returns :nocache for stateful wallet assets held alerts" do
      settings = %WalletAssetsHeldTriggerSettings{
        type: WalletAssetsHeldTriggerSettings.type(),
        target: %{address: "0x123"},
        selector: %{infrastructure: "ETH"},
        channel: "telegram",
        state: %{slugs_held_by_address: ["ethereum"]}
      }

      assert Trigger.cache_key(%Trigger{settings: settings}) == :nocache
    end
  end

  describe "Trigger.strip_owner_unless_keyed/1" do
    test "clears owner_user_id for non-watchlist targets and keeps it for watchlists" do
      slug_trigger = trigger(%{target: %{slug: "santiment"}, owner_user_id: 42})

      assert Trigger.strip_owner_unless_keyed(slug_trigger).settings.owner_user_id == nil

      for target <- [%{watchlist_id: 10}, %{user_list: 10}] do
        watchlist_trigger = trigger(%{target: target, owner_user_id: 42})

        assert Trigger.strip_owner_unless_keyed(watchlist_trigger).settings.owner_user_id == 42
      end
    end
  end

  test "wallet assets held alerts with different state do not collide in the evaluator cache" do
    address = "0x0000000000000000000000000000000000000abc"

    for slug <- ["ethereum", "santiment"] do
      unless Sanbase.Project.by_slug(slug), do: insert(:random_erc20_project, slug: slug)
    end

    Sanbase.Cache.clear_all()
    Sanbase.Cache.clear_all(:alerts_evaluator_cache)

    Mimic.stub(Sanbase.Clickhouse.HistoricalBalance, :assets_held_by_address, fn _ ->
      {:ok, [%{slug: "ethereum", balance: 10.0}, %{slug: "santiment", balance: 5.0}]}
    end)

    build_wallet_trigger = fn id, initial_slugs ->
      %UserTrigger{
        id: id,
        user_id: id,
        trigger: %Trigger{
          title: "Wallet assets held",
          is_active: true,
          cooldown: "12h",
          last_triggered: %{},
          settings: %WalletAssetsHeldTriggerSettings{
            type: WalletAssetsHeldTriggerSettings.type(),
            target: %{address: address},
            selector: %{infrastructure: "ETH"},
            channel: "telegram",
            state: %{slugs_held_by_address: %{address => initial_slugs}}
          }
        }
      }
    end

    # First already holds both slugs (must not trigger); second only held ethereum (must trigger).
    # Evaluating the non-triggering one first would suppress the second if they shared a cache entry.
    already_synced = build_wallet_trigger.(1, ["ethereum", "santiment"])
    missing_san = build_wallet_trigger.(2, ["ethereum"])

    triggered_ids =
      [already_synced, missing_san]
      |> Evaluator.run()
      |> Enum.map(& &1.id)

    assert triggered_ids == [missing_san.id]
  end

  describe "Settings.cache_key/1 for signal triggers" do
    test "RawSignalTriggerSettings includes signal in cache_key" do
      base = %RawSignalTriggerSettings{
        type: RawSignalTriggerSettings.type(),
        signal: "anomaly_active_addresses",
        target: %{slug: "santiment"},
        channel: "telegram",
        time_window: "1d"
      }

      refute Settings.cache_key(base) ==
               Settings.cache_key(%{base | signal: "anomaly_transaction_volume"})
    end

    test "SignalTriggerSettings includes signal in cache_key" do
      base = %SignalTriggerSettings{
        type: SignalTriggerSettings.type(),
        signal: "large_exchange_deposit",
        target: %{slug: "santiment"},
        channel: "telegram",
        time_window: "1d",
        operation: %{above: 100}
      }

      refute Settings.cache_key(base) ==
               Settings.cache_key(%{base | signal: "large_exchange_withdrawal"})
    end
  end

  test "MetricTriggerHelper.get_data/1 does not collide between rolling and daily metric triggers" do
    Sanbase.Cache.clear_all()

    parent = self()

    Mimic.stub(Sanbase.Metric, :aggregated_timeseries_data, fn _metric, _selector, from, to ->
      send(parent, {:range, from, to})
      {:ok, %{"santiment" => 100}}
    end)

    rolling = %MetricTriggerSettings{
      type: MetricTriggerSettings.type(),
      metric: "active_addresses_24h",
      target: %{slug: "santiment"},
      filtered_target: %{list: ["santiment"], type: :slug},
      channel: "telegram",
      time_window: "1d",
      operation: %{above: 50}
    }

    daily = %DailyMetricTriggerSettings{
      type: DailyMetricTriggerSettings.type(),
      metric: "active_addresses_24h",
      target: %{slug: "santiment"},
      filtered_target: %{list: ["santiment"], type: :slug},
      channel: "telegram",
      time_window: "1d",
      operation: %{above: 50}
    }

    assert {:ok, [{"santiment", [%{datetime: rolling_dt} | _]}]} =
             MetricTriggerHelper.get_data(rolling)

    assert {:ok, [{"santiment", [%{datetime: daily_dt} | _]}]} =
             MetricTriggerHelper.get_data(daily)

    refute rolling_dt == daily_dt
  end
end

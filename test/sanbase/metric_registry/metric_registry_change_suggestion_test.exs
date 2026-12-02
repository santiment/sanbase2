defmodule Sanbase.MetricRegisty.MetricRegistryChangeSuggestionTest do
  use Sanbase.DataCase

  alias Sanbase.Metric.Registry
  alias Sanbase.Metric.Registry.ChangeSuggestion

  @moduletag capture_log: true

  test "creating a change suggestion" do
    assert {:ok, metric} = Sanbase.Metric.Registry.by_name("price_usd_5m", "timeseries")

    assert {:ok, %{id: id, metric_registry_id: metric_registry_id, changes: changes}} =
             ChangeSuggestion.create_change_suggestion(
               metric,
               changes(),
               _note = "Testing purposes",
               _submitted_by = "ivan@santiment.net"
             )

    assert metric_registry_id == metric.id
    assert %{} = ChangeSuggestion.decode_changes(changes)
    assert [%{id: ^id}] = ChangeSuggestion.list_all_submissions()

    # The changes are not applied

    assert {:ok, metric} = Registry.by_name("price_usd_5m", "timeseries")

    assert metric.access == "free"
    assert metric.sanbase_min_plan == "free"
    assert metric.is_deprecated == false
    assert metric.deprecation_note == nil
  end

  test "accepting a change suggestion updates the metric" do
    assert {:ok, metric} = Registry.by_name("price_usd_5m", "timeseries")

    assert metric.is_verified == true
    assert metric.sync_status == "synced"

    assert {:ok, struct} =
             ChangeSuggestion.create_change_suggestion(
               metric,
               changes(),
               _note = "Testing purposes",
               _submitted_by = "ivan@santiment.net"
             )

    # Creating a change suggestion does not change the metric is_verified and sync_status
    assert {:ok, metric} = Registry.by_name("price_usd_5m", "timeseries")
    assert metric.is_verified == true
    assert metric.sync_status == "synced"
    assert {:ok, _} = ChangeSuggestion.update_status(struct.id, "approved")

    assert {:ok, metric} = Registry.by_name("price_usd_5m", "timeseries")

    assert metric.access == "restricted"
    assert metric.sanbase_min_plan == "max"
    assert metric.is_deprecated == true
    assert metric.deprecation_note == "Because reasons."
    assert metric.selectors |> Enum.map(&Map.get(&1, :type)) == ["slug", "slugs", "quote_asset"]
    assert metric.required_selectors |> hd() |> Map.get(:type) == "slug|slugs|quote_asset"
    assert metric.tables |> hd() |> Map.get(:name) == "new_intraday_table"

    # Approving a change puts the metric in a unverified and unsynced state
    assert metric.is_verified == false
    assert metric.sync_status == "not_synced"
  end

  test "approving with verify: true applies the changes and keeps the metric verified" do
    assert {:ok, metric} = Registry.by_name("price_usd_5m", "timeseries")

    assert {:ok, struct} =
             ChangeSuggestion.create_change_suggestion(
               metric,
               %{"sanbase_min_plan" => "max"},
               _note = "Testing purposes",
               _submitted_by = "ivan@santiment.net"
             )

    assert {:ok, %{status: "approved"}} =
             ChangeSuggestion.update_status(struct.id, "approved", verify: true)

    assert {:ok, metric} = Registry.by_name("price_usd_5m", "timeseries")
    assert metric.sanbase_min_plan == "max"
    assert metric.is_verified == true
    # Still needs to be synced to prod
    assert metric.sync_status == "not_synced"
  end

  test "approving with verify: true is refused for a new metric" do
    assert {:ok, struct} =
             ChangeSuggestion.create_change_suggestion(
               %Registry{id: nil},
               %{
                 "metric" => "zz_new_metric_from_cr",
                 "internal_metric" => "zz_new_metric_from_cr",
                 "human_readable_name" => "New metric",
                 "min_interval" => "1d",
                 "default_aggregation" => "avg",
                 "access" => "free",
                 "data_type" => "timeseries",
                 "tables" => [%{"name" => "daily_metrics_v2"}]
               },
               _note = "Testing purposes",
               _submitted_by = "ivan@santiment.net"
             )

    assert {:error, error} = ChangeSuggestion.update_status(struct.id, "approved", verify: true)
    assert error =~ "not allowed for new metrics"

    # The whole transaction is rolled back - the metric is not created
    assert {:error, _} = Registry.by_name("zz_new_metric_from_cr", "timeseries")
    assert {:ok, %{status: "pending_approval"}} = ChangeSuggestion.by_id(struct.id)
  end

  test "approving with verify: true fails when the request is no longer pending" do
    {:ok, metric} = Registry.by_name("price_usd_5m", "timeseries")

    {:ok, struct} =
      ChangeSuggestion.create_change_suggestion(
        metric,
        %{"sanbase_min_plan" => "max"},
        _note = "Testing purposes",
        _submitted_by = "ivan@santiment.net"
      )

    # Approved from another page first - the metric is now unverified
    {:ok, _} = ChangeSuggestion.update_status(struct.id, "approved")

    assert {:error, error} = ChangeSuggestion.update_status(struct.id, "approved", verify: true)
    assert error =~ "no longer pending"

    assert {:ok, %{is_verified: false}} = Registry.by_name("price_usd_5m", "timeseries")
  end

  test "approving with verify: true is refused while the metric is unverified" do
    {:ok, metric} = Registry.by_name("price_usd_5m", "timeseries")

    {:ok, first} =
      ChangeSuggestion.create_change_suggestion(
        metric,
        %{"sanbase_min_plan" => "max"},
        "Testing purposes",
        "ivan@santiment.net"
      )

    {:ok, second} =
      ChangeSuggestion.create_change_suggestion(
        metric,
        %{"access" => "restricted"},
        "Testing purposes",
        "ivan@santiment.net"
      )

    # The first change is applied and waits for testing
    {:ok, _} = ChangeSuggestion.update_status(first.id, "approved")

    assert {:error, error} = ChangeSuggestion.update_status(second.id, "approved", verify: true)
    assert error =~ "while the metric is unverified"

    # Nothing is applied and the untested first change is not verified
    assert {:ok, %{is_verified: false, access: "free"}} =
             Registry.by_name("price_usd_5m", "timeseries")

    assert {:ok, %{status: "pending_approval"}} = ChangeSuggestion.by_id(second.id)
  end

  test "approving with verify: true records a single version with the changes" do
    {:ok, metric} = Registry.by_name("price_usd_5m", "timeseries")

    {:ok, struct} =
      ChangeSuggestion.create_change_suggestion(
        metric,
        %{"is_deprecated" => true, "hard_deprecate_after" => "2030-01-01T00:00:00Z"},
        "Testing purposes",
        "ivan@santiment.net"
      )

    {:ok, _} = ChangeSuggestion.update_status(struct.id, "approved", verify: true)

    # The notifications handler reads only the last version to detect deprecations
    last_version = Sanbase.Notifications.Handler.fetch_last_version(Registry, metric.id)

    assert %{hard_deprecate_after: {:changed, _}, is_deprecated: {:changed, _}} =
             last_version.patch

    refute Map.has_key?(last_version.patch, :is_verified)
  end

  test "declining with verify: true does not verify or change the metric" do
    {:ok, metric} = Registry.by_name("price_usd_5m", "timeseries")
    {:ok, _} = Registry.update_is_verified(metric, false)
    {:ok, metric} = Registry.by_name("price_usd_5m", "timeseries")

    assert {:ok, struct} =
             ChangeSuggestion.create_change_suggestion(
               metric,
               %{"sanbase_min_plan" => "max"},
               _note = "Testing purposes",
               _submitted_by = "ivan@santiment.net"
             )

    assert {:ok, %{status: "declined"}} =
             ChangeSuggestion.update_status(struct.id, "declined", verify: true)

    assert {:ok, metric} = Registry.by_name("price_usd_5m", "timeseries")
    assert metric.sanbase_min_plan == "free"
    assert metric.is_verified == false
  end

  test "approving or declining a request that is no longer pending changes nothing" do
    {:ok, metric} = Registry.by_name("price_usd_5m", "timeseries")

    {:ok, struct} =
      ChangeSuggestion.create_change_suggestion(
        metric,
        %{"sanbase_min_plan" => "max"},
        "Testing purposes",
        "ivan@santiment.net"
      )

    # Declined from another page, then approved from a stale one
    {:ok, _} = ChangeSuggestion.update_status(struct.id, "declined")

    assert {:error, error} = ChangeSuggestion.update_status(struct.id, "approved")
    assert error =~ "no longer pending"
    assert {:ok, %{status: "declined"}} = ChangeSuggestion.by_id(struct.id)
    assert {:ok, %{sanbase_min_plan: "free"}} = Registry.by_name("price_usd_5m", "timeseries")

    # Approved, then declined from a stale page - the applied change is kept and the
    # request stays approved, so Undo still reverts the right change
    {:ok, _} = ChangeSuggestion.undo(struct.id)
    {:ok, _} = ChangeSuggestion.update_status(struct.id, "approved")

    assert {:error, _} = ChangeSuggestion.update_status(struct.id, "declined")
    assert {:ok, %{status: "approved"}} = ChangeSuggestion.by_id(struct.id)
    assert {:ok, %{sanbase_min_plan: "max"}} = Registry.by_name("price_usd_5m", "timeseries")
  end

  test "declining a change suggestion does not update the metric" do
    assert {:ok, metric} = Registry.by_name("price_usd_5m", "timeseries")

    assert {:ok, struct} =
             ChangeSuggestion.create_change_suggestion(
               metric,
               changes(),
               _note = "Testing purposes",
               _submitted_by = "ivan@santiment.net"
             )

    assert {:ok, _} = ChangeSuggestion.update_status(struct.id, "declined")

    assert {:ok, metric} = Registry.by_name("price_usd_5m", "timeseries")

    assert metric.access == "free"
    assert metric.sanbase_min_plan == "free"
    assert metric.is_deprecated == false
    assert metric.deprecation_note == nil
  end

  test "change parameters - 1" do
    assert {:ok, metric} = Registry.by_name("mvrv_usd_{{timebound}}")

    params = %{
      "parameters" => [
        %{"timebound" => "1y"},
        %{"timebound" => "2y"},
        %{"timebound" => "3y"},
        %{"timebound" => "5y"},
        %{"timebound" => "7y"},
        %{"timebound" => "10y"}
      ]
    }

    assert {:ok, struct} =
             ChangeSuggestion.create_change_suggestion(
               metric,
               params,
               _note = "Testing purposes",
               _submitted_by = ""
             )

    assert {:ok, _} = ChangeSuggestion.update_status(struct.id, "approved")

    assert {:ok, metric} = Registry.by_name("mvrv_usd_{{timebound}}")

    assert metric.parameters == params["parameters"]
  end

  test "change parameters - 2" do
    assert {:ok, metric} = Registry.by_name("mvrv_usd_{{timebound}}")

    params = %{
      "parameters" => metric.parameters |> List.delete_at(0)
    }

    assert {:ok, struct} =
             ChangeSuggestion.create_change_suggestion(metric, params, "Testing purposes", "")

    assert {:ok, _} = ChangeSuggestion.update_status(struct.id, "approved")

    assert {:ok, metric} = Registry.by_name("mvrv_usd_{{timebound}}")

    assert metric.parameters == params["parameters"]
  end

  test "change parameters - 3" do
    assert {:ok, metric} = Registry.by_name("mvrv_usd_{{timebound}}")

    params = %{
      "parameters" => metric.parameters |> List.insert_at(2, %{"timebound" => "22d"})
    }

    assert {:ok, struct} =
             ChangeSuggestion.create_change_suggestion(metric, params, "Testing purposes", "")

    assert {:ok, _} = ChangeSuggestion.update_status(struct.id, "approved")

    assert {:ok, metric} = Registry.by_name("mvrv_usd_{{timebound}}")

    assert metric.parameters == params["parameters"]
  end

  test "change parameters - 4" do
    assert {:ok, metric} = Registry.by_name("mvrv_usd_{{timebound}}")

    # Swap the first 2 params
    params = %{
      "parameters" =>
        metric.parameters
        |> List.replace_at(1, Enum.at(metric.parameters, 0))
        |> List.replace_at(0, Enum.at(metric.parameters, 1))
    }

    assert {:ok, struct} =
             ChangeSuggestion.create_change_suggestion(metric, params, "Testing purposes", "")

    assert {:ok, _} = ChangeSuggestion.update_status(struct.id, "approved")

    assert {:ok, metric} = Registry.by_name("mvrv_usd_{{timebound}}")

    assert metric.parameters == params["parameters"]
  end

  test "change parameters - 5" do
    assert {:ok, metric} = Registry.by_name("mvrv_usd_{{timebound}}")

    # Swap the first 2 params
    params = %{"parameters" => []}

    assert {:error, %Ecto.Changeset{valid?: false, errors: [parameters: {params_error, _}]}} =
             ChangeSuggestion.create_change_suggestion(metric, params, "Testing purposes", "")

    assert params_error =~ "metric is labeled as template"
    assert params_error =~ "parameters cannot be empty"
  end

  test "change parameters - 6" do
    assert {:ok, metric} = Registry.by_name("mvrv_usd_{{timebound}}")

    # Swap the first 2 params
    params = %{"parameters" => metric.parameters |> List.insert_at(0, %{"mistyped_key" => "2y"})}

    assert {:error, %Ecto.Changeset{valid?: false, errors: [parameters: {params_error, _}]}} =
             ChangeSuggestion.create_change_suggestion(metric, params, "Testing purposes", "")

    assert params_error =~ "provided parameters do not match the captures"
  end

  defp changes() do
    %{
      tables: [%{name: "new_intraday_table"}],
      access: "restricted",
      sanbase_min_plan: "max",
      is_deprecated: true,
      selectors: [%{type: "slug"}, %{type: "slugs"}, %{type: "quote_asset"}],
      required_selectors: [%{type: "slug|slugs|quote_asset"}],
      deprecation_note: "Because reasons."
    }
  end
end

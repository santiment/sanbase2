defmodule Sanbase.Metric.VersionAliasTest do
  use Sanbase.DataCase, async: false

  import ExUnit.CaptureLog
  import Ecto.Changeset, only: [get_field: 2]
  import Ecto.Query, only: [from: 2]
  import Sanbase.MetricVersionAliasHelpers, only: [create_alias!: 1, ensure_alias!: 1]

  alias Sanbase.Repo
  alias Sanbase.Metric.VersionAlias

  setup do
    VersionAlias.clear_cache()
    :ok
  end

  describe "changeset" do
    test "names end in :vN and versions never look like names" do
      for bad <- ["Seven-PIT", "seven", "seven:1", "seven:v", "7.0"] do
        assert %{version_name: [error]} =
                 errors_on(changeset(%{version_num: "7.0", version_name: bad}))

        assert error =~ "must look like", bad
      end

      for good <- ["seven:v1", "seven_pit:v1.2", "s7:v10"] do
        assert changeset(%{version_num: "7.0", version_name: good}).valid?, good
      end

      assert %{version_num: ["looks like a name, not a version"]} =
               errors_on(changeset(%{version_num: "seven:v1", version_name: "other:v1"}))

      assert changeset(%{version_num: "Experimental (Weighted Age)", version_name: "exp:v1"}).valid?
    end

    test "the scope is global by default, and must be a known scope" do
      assert changeset(%{version_num: "7.0", version_name: "seven:v1"}).valid?
      assert changeset(%{scope: "global", version_num: "7.0", version_name: "seven:v1"}).valid?
      assert changeset(%{scope: "github", version_num: "7.0", version_name: "seven:v1"}).valid?
      assert changeset(%{scope: "social", version_num: "7.0", version_name: "seven:v1"}).valid?

      assert %{scope: ["is invalid"]} =
               errors_on(
                 changeset(%{scope: "category", version_num: "7.0", version_name: "s:v1"})
               )
    end

    test "both fields are required, also when cleared in the edit form" do
      assert %{version_num: ["can't be blank"], version_name: ["can't be blank"]} =
               errors_on(changeset(%{}))

      row = create_alias!(%{version_num: "7.0", version_name: "seven:v1"})

      assert %{version_name: ["can't be blank"]} =
               errors_on(VersionAlias.changeset(row, %{version_name: "  "}))
    end

    test "a version has one name and a name belongs to one version" do
      create_alias!(%{version_num: "7.0", version_name: "seven:v1"})

      assert {:error, changeset} = insert(%{version_num: "7.0", version_name: "other:v1"})
      assert %{version_num: ["already has a name"]} = errors_on(changeset)

      assert {:error, changeset} = insert(%{version_num: "7.1", version_name: "seven:v1"})
      assert %{version_name: ["is already the name of another version"]} = errors_on(changeset)
    end
  end

  describe "resolution" do
    test "a row names the version, both ways" do
      create_alias!(%{version_num: "7.0", version_name: "seven:v1", description: "Seven"})

      assert [
               %{
                 version: "7.0",
                 version_num: "7.0",
                 version_name: "seven:v1",
                 description: "Seven"
               }
             ] =
               VersionAlias.to_maps(["7.0"])

      assert {:ok, "7.0"} == VersionAlias.to_version_num("seven:v1")
    end

    test "anything not shaped like a name passes through and falls back to itself" do
      assert [%{version_num: "7.9", version_name: "7.9", description: nil}] =
               VersionAlias.to_maps(["7.9"])

      for version <- ["7.9", "Experimental (Weighted Age)", "beta", "latest", "v2"] do
        assert {:ok, version} == VersionAlias.to_version_num(version)
      end
    end

    test "an unknown name is an error listing the known names" do
      create_alias!(%{version_num: "7.0", version_name: "seven:v1"})

      assert {:error, error} = VersionAlias.to_version_num("nope_pit:v9")
      assert error =~ ~s("nope_pit:v9" is not a known version name)
      assert error =~ "seven:v1"
    end

    test "a scope's own rows override the global ones" do
      create_alias!(%{version_num: "2.0", version_name: "modern:v1"})
      create_alias!(%{scope: "github", version_num: "2.0", version_name: "filtered:v1"})

      assert [%{version_name: "modern:v1"}] = VersionAlias.to_maps(["2.0"])
      assert [%{version_name: "filtered:v1"}] = VersionAlias.to_maps(["2.0"], "github")
      assert VersionAlias.to_version_name("2.0", "github") == "filtered:v1"
      assert version_nums("github") == ["2.0"]

      assert {:ok, "2.0"} == VersionAlias.to_version_num("filtered:v1", "github")
      assert {:error, error} = VersionAlias.to_version_num("modern:v1", "github")
      assert error =~ "filtered:v1"
      refute error =~ "modern:v1."
      assert {:error, _} = VersionAlias.to_version_num("filtered:v1")
    end

    test "every scope sees the global rows" do
      create_alias!(%{version_num: "1.0", version_name: "original:v1"})
      create_alias!(%{scope: "social", version_num: "2.0", version_name: "modern:v1"})

      for scope <- ["github", "social"] do
        assert VersionAlias.to_version_name("1.0", scope) == "original:v1"
        assert {:ok, "1.0"} == VersionAlias.to_version_num("original:v1", scope)
      end

      assert version_nums("social") == ["1.0", "2.0"]
      assert version_nums("github") == ["1.0"]
      assert version_nums("global") == ["1.0"]
    end

    test "rows are cached until clear_cache/0" do
      assert [%{version_name: "7.0"}] = VersionAlias.to_maps(["7.0"])

      Repo.insert!(%VersionAlias{version_num: "7.0", version_name: "seven:v1"})

      assert [%{version_name: "7.0"}] = VersionAlias.to_maps(["7.0"])

      VersionAlias.clear_cache()

      assert [%{version_name: "seven:v1"}] = VersionAlias.to_maps(["7.0"])
    end

    test "a load that a clear ran during is used but not cached" do
      Repo.insert!(%VersionAlias{version_num: "7.0", version_name: "seven:v1"})
      VersionAlias.clear_cache()

      # An admin change lands (and clears the cache) while the rows are being read
      clear_during_read = fn query ->
        result = Mimic.call_original(Sanbase.Repo, :all, [query])
        VersionAlias.clear_local_cache()
        result
      end

      Sanbase.MimicHelpers.with_stubs([{Sanbase.Repo, [], [all: clear_during_read]}], fn ->
        assert [%{version_name: "seven:v1"}] = VersionAlias.to_maps(["7.0"])
      end)

      assert :persistent_term.get({VersionAlias, :aliases}, :undefined) == :undefined

      # The next read loads and caches as usual
      assert [%{version_name: "seven:v1"}] = VersionAlias.to_maps(["7.0"])
      assert {%{}, _loaded_at, _refresh_flag} = :persistent_term.get({VersionAlias, :aliases})
    end

    test "returns stale rows immediately after TTL expiry and reloads once in the background" do
      assert [%{version_name: "7.0"}] = VersionAlias.to_maps(["7.0"])

      Repo.insert!(%VersionAlias{version_num: "7.0", version_name: "seven:v1"})
      assert [%{version_name: "7.0"}] = VersionAlias.to_maps(["7.0"])

      {cached, loaded_at, flag} = :persistent_term.get({VersionAlias, :aliases})
      :persistent_term.put({VersionAlias, :aliases}, {cached, loaded_at - 600, flag})

      test_pid = self()

      gated_load = fn query ->
        send(test_pid, {:load_started, self()})

        receive do
          :proceed -> Mimic.call_original(Sanbase.Repo, :all, [query])
        end
      end

      Sanbase.MimicHelpers.with_stubs([{Sanbase.Repo, [], [all: gated_load]}], fn ->
        # Concurrent readers all get stale rows right away; only one spawns a refresh
        results =
          1..10
          |> Enum.map(fn _ -> Task.async(fn -> VersionAlias.to_maps(["7.0"]) end) end)
          |> Task.await_many()

        assert Enum.all?(results, &match?([%{version_name: "7.0"}], &1))

        assert_receive {:load_started, refresh_pid}
        refute_receive {:load_started, _}

        ref = Process.monitor(refresh_pid)
        send(refresh_pid, :proceed)
        assert_receive {:DOWN, ^ref, :process, ^refresh_pid, :normal}
      end)

      assert [%{version_name: "seven:v1"}] = VersionAlias.to_maps(["7.0"])
      assert {%{}, refreshed_at, _new_flag} = :persistent_term.get({VersionAlias, :aliases})
      assert refreshed_at >= loaded_at
    end

    test "starts a replacement refresh after 30 seconds and ignores the late one" do
      assert [%{version_name: "7.0"}] = VersionAlias.to_maps(["7.0"])

      {cached, loaded_at, flag} = :persistent_term.get({VersionAlias, :aliases})
      :persistent_term.put({VersionAlias, :aliases}, {cached, loaded_at - 600, flag})

      test_pid = self()

      gated_load = fn query ->
        result = Mimic.call_original(Sanbase.Repo, :all, [query])
        send(test_pid, {:load_started, self()})

        receive do
          :proceed -> result
        end
      end

      Sanbase.MimicHelpers.with_stubs([{Sanbase.Repo, [], [all: gated_load]}], fn ->
        # First refresh reads the DB before the row exists, then hangs
        assert [%{version_name: "7.0"}] = VersionAlias.to_maps(["7.0"])
        assert_receive {:load_started, first_pid}
        first_ref = Process.monitor(first_pid)

        # Row is inserted later; first refresh has been running for 30s
        Repo.insert!(%VersionAlias{version_num: "7.0", version_name: "seven:v1"})
        :atomics.put(flag, 1, :atomics.get(flag, 1) - 30)

        # Next read spawns a replacement refresh that reads the new row
        assert [%{version_name: "7.0"}] = VersionAlias.to_maps(["7.0"])
        assert_receive {:load_started, second_pid}
        second_ref = Process.monitor(second_pid)

        # Second refresh finishes first and updates the cache
        send(second_pid, :proceed)
        assert_receive {:DOWN, ^second_ref, :process, ^second_pid, :normal}
        assert [%{version_name: "seven:v1"}] = VersionAlias.to_maps(["7.0"])

        # First refresh finishes late with its older snapshot and does not overwrite the cache
        send(first_pid, :proceed)
        assert_receive {:DOWN, ^first_ref, :process, ^first_pid, :normal}
        assert [%{version_name: "seven:v1"}] = VersionAlias.to_maps(["7.0"])
      end)
    end

    test "keeps the previous cached rows when a TTL refresh fails and retries after 30s" do
      Repo.insert!(%VersionAlias{version_num: "7.0", version_name: "seven:v1"})
      assert [%{version_name: "seven:v1"}] = VersionAlias.to_maps(["7.0"])

      Repo.insert!(%VersionAlias{version_num: "8.0", version_name: "eight:v1"})

      {cached, loaded_at, flag} = :persistent_term.get({VersionAlias, :aliases})
      expired = {cached, loaded_at - 600, flag}
      :persistent_term.put({VersionAlias, :aliases}, expired)

      test_pid = self()

      fail = fn _query ->
        send(test_pid, {:load_failed, self()})
        raise DBConnection.ConnectionError, message: "db down"
      end

      log =
        capture_log(fn ->
          Sanbase.MimicHelpers.with_stubs([{Sanbase.Repo, [], [all: fail]}], fn ->
            assert [%{version_name: "seven:v1"}] = VersionAlias.to_maps(["7.0"])
            assert_receive {:load_failed, fail_pid}
            ref = Process.monitor(fail_pid)
            assert_receive {:DOWN, ^ref, :process, ^fail_pid, :normal}

            # Within the 30s backoff window, another read keeps using stale rows without retrying
            assert [%{version_name: "seven:v1"}] = VersionAlias.to_maps(["7.0"])
            refute_receive {:load_failed, _}
          end)
        end)

      assert log =~ "Failed to load metric version aliases: db down"
      assert :persistent_term.get({VersionAlias, :aliases}) == expired

      # After 30s, the next read retries in the background and picks up the new rows
      :atomics.put(flag, 1, :atomics.get(flag, 1) - 30)

      notify_load = fn query ->
        result = Mimic.call_original(Sanbase.Repo, :all, [query])
        send(test_pid, {:load_done, self()})
        result
      end

      Sanbase.MimicHelpers.with_stubs([{Sanbase.Repo, [], [all: notify_load]}], fn ->
        assert [%{version_name: "8.0"}] = VersionAlias.to_maps(["8.0"])
        assert_receive {:load_done, retry_pid}
        ref = Process.monitor(retry_pid)
        assert_receive {:DOWN, ^ref, :process, ^retry_pid, :normal}
      end)

      assert [%{version_name: "eight:v1"}] = VersionAlias.to_maps(["8.0"])
    end
  end

  describe "exposed_in" do
    test "is all by default, and must be a known value" do
      assert get_field(changeset(%{version_num: "7.0", version_name: "seven:v1"}), :exposed_in) ==
               "all"

      for exposed_in <- ["all", "api_only", "sanbase_only"] do
        assert changeset(%{version_num: "7.0", version_name: "seven:v1", exposed_in: exposed_in}).valid?
      end

      assert %{exposed_in: ["is invalid"]} =
               errors_on(
                 changeset(%{
                   version_num: "7.0",
                   version_name: "seven:v1",
                   exposed_in: "sansheets"
                 })
               )
    end

    test "the default version is exposed everywhere" do
      assert %{exposed_in: ["must be all for the default version"]} =
               errors_on(
                 changeset(%{
                   version_num: "1.0",
                   version_name: "original:v1",
                   exposed_in: "api_only"
                 })
               )
    end

    test "says in which products a version can be used" do
      api_only =
        create_alias!(%{version_num: "7.0", version_name: "seven:v1", exposed_in: "api_only"})

      all = create_alias!(%{version_num: "8.0", version_name: "eight:v1"})

      assert VersionAlias.exposed_in?(api_only, "SANAPI")
      refute VersionAlias.exposed_in?(api_only, "SANBASE")
      assert VersionAlias.exposed_in?(all, "SANAPI")
      assert VersionAlias.exposed_in?(all, "SANBASE")

      # A version without a row is exposed everywhere
      assert VersionAlias.exposed_in?(nil, "SANBASE")
    end
  end

  describe "team_only" do
    test "is off by default, and can be set for any version but the default one" do
      refute get_field(changeset(%{version_num: "7.0", version_name: "seven:v1"}), :team_only)

      assert changeset(%{version_num: "7.0", version_name: "seven:v1", team_only: true}).valid?

      assert %{team_only: ["can't be blank"]} =
               errors_on(
                 changeset(%{version_num: "7.0", version_name: "seven:v1", team_only: nil})
               )

      assert %{team_only: ["cannot be set for the default version"]} =
               errors_on(
                 changeset(%{version_num: "1.0", version_name: "original:v1", team_only: true})
               )

      assert changeset(%{
               version_num: "Experimental (Weighted Age)",
               version_name: "experimental_weighted_age:v1",
               team_only: true
             }).valid?
    end

    test "the name of a team-only version is known only when asked to include them" do
      create_alias!(%{version_num: "7.0", version_name: "seven:v1", team_only: true})
      create_alias!(%{version_num: "8.0", version_name: "eight:v1"})

      assert {:error, error} = VersionAlias.to_version_num("seven:v1")

      assert [_, known] =
               Regex.run(~r/is not a known version name. Known names: (.*)\. Numeric/, error)

      # A migrated test database also has the seeded names
      assert known =~ "eight:v1"
      refute known =~ "seven"

      assert {:ok, "7.0"} ==
               VersionAlias.to_version_num("seven:v1", "global", include_team_only?: true)

      assert {:ok, "8.0"} == VersionAlias.to_version_num("eight:v1")
      # Numbers pass through either way - the access check decides about them
      assert {:ok, "7.0"} == VersionAlias.to_version_num("7.0")
    end

    test "to_maps/3 shows the name of a team-only version only when asked to include them" do
      create_alias!(%{
        version_num: "7.0",
        version_name: "seven:v1",
        description: "Seven",
        team_only: true
      })

      assert [%{version_name: "7.0", description: nil}] = VersionAlias.to_maps(["7.0"])

      assert [%{version_name: "seven:v1", description: "Seven"}] =
               VersionAlias.to_maps(["7.0"], "global", include_team_only?: true)
    end

    test "team_only?/1" do
      assert VersionAlias.team_only?(%VersionAlias{team_only: true})
      refute VersionAlias.team_only?(%VersionAlias{team_only: false})
      refute VersionAlias.team_only?(nil)
    end
  end

  describe "status" do
    test "is released by default, and alpha, beta or released" do
      assert get_field(changeset(%{version_num: "7.0", version_name: "seven:v1"}), :status) ==
               "released"

      for status <- ["alpha", "beta", "released"] do
        assert changeset(%{version_num: "7.0", version_name: "seven:v1", status: status}).valid?
      end

      assert %{status: ["can't be blank"]} =
               errors_on(changeset(%{version_num: "7.0", version_name: "seven:v1", status: nil}))

      assert %{status: ["is invalid"]} =
               errors_on(changeset(%{version_num: "7.0", version_name: "seven:v1", status: "x"}))

      assert %{status: ["must be released for the default version"]} =
               errors_on(
                 changeset(%{version_num: "1.0", version_name: "original:v1", status: "beta"})
               )
    end

    test "the database check constraint rejects typos bypassing the changeset" do
      now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

      assert_raise Postgrex.Error, ~r/metric_version_aliases_status_check/, fn ->
        Sanbase.Repo.insert_all(VersionAlias, [
          %{
            scope: "global",
            version_num: "7.9",
            version_name: "seven_typo:v1",
            status: "alpa",
            inserted_at: now,
            updated_at: now
          }
        ])
      end
    end
  end

  describe "plan access" do
    test "comes with the cached row of the scope" do
      create_alias!(%{
        version_num: "7.0",
        version_name: "seven:v1",
        plan_access: [%{product: "SANAPI", plan: "BUSINESS_PRO"}]
      })

      create_alias!(%{
        scope: "social",
        version_num: "7.0",
        version_name: "social_seven:v1",
        plan_access: [%{product: "SANBASE", plan: "MAX"}]
      })

      assert %VersionAlias{plan_access: [%{product: "SANAPI", plan: "BUSINESS_PRO"}]} =
               VersionAlias.get("7.0")

      assert %VersionAlias{plan_access: [%{product: "SANBASE", plan: "MAX"}]} =
               VersionAlias.get("7.0", "social")

      assert VersionAlias.get("9.0") == nil
      assert ["7.0"] = VersionAlias.rows("github") |> Enum.map(& &1.version_num)
    end

    test "is deleted with its alias row" do
      row =
        create_alias!(%{
          version_num: "7.0",
          version_name: "seven:v1",
          plan_access: [%{product: "SANAPI", plan: "BUSINESS_PRO"}]
        })

      Repo.delete!(row)

      assert Repo.aggregate(Sanbase.Metric.VersionPlanAccess, :count) ==
               Repo.aggregate(
                 from(p in Sanbase.Metric.VersionPlanAccess,
                   join: a in assoc(p, :version_alias),
                   select: p.id
                 ),
                 :count
               )
    end
  end

  describe "the default version" do
    test "cannot be changed, deleted or have its plan access replaced" do
      row = ensure_alias!(%{version_num: "1.0", version_name: "original:v1"})

      assert {:error, changeset} = VersionAlias.update(row, %{version_name: "renamed:v1"})
      assert {"is the default version" <> _, _} = changeset.errors[:version_num]
      assert {:error, _} = VersionAlias.delete(row)
      assert {:error, _} = Sanbase.Metric.VersionPlanAccess.replace_all(row, [])

      assert %VersionAlias{version_name: "original:v1"} = Repo.get(VersionAlias, row.id)
    end

    test "other versions can be changed and deleted" do
      row = create_alias!(%{version_num: "7.0", version_name: "seven:v1"})

      assert {:ok, %VersionAlias{version_name: "seven:v2"} = row} =
               VersionAlias.update(row, %{version_name: "seven:v2"})

      assert {:ok, _} = VersionAlias.delete(row)
    end
  end

  defp version_nums(scope),
    do: scope |> VersionAlias.rows() |> Enum.map(& &1.version_num) |> Enum.sort()

  defp changeset(attrs), do: VersionAlias.changeset(%VersionAlias{}, attrs)

  defp insert(attrs), do: attrs |> changeset() |> Repo.insert()
end

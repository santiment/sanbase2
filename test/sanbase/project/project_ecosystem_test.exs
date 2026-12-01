defmodule Sanbase.Project.EcosystemTest do
  use SanbaseWeb.ConnCase, async: true

  import Sanbase.Factory

  describe "string ecosystem and full ecosystem path - OLD" do
    test "compute full path ecosystem" do
      # Unique slugs (other async tests insert the same ones); the ecosystem of a
      # project is the slug of another project, so all share one suffix
      n = System.unique_integer([:positive])

      [eth, btc, san, arb, xyz, abc, ykc] =
        Enum.map(~w(ethereum bitcoin santiment arbitrum xyz abc ykc), &"#{&1}-#{n}")

      insert(:project, name: "Ethereum", slug: eth, ecosystem: eth)
      insert(:project, name: "Bitcoin", slug: btc, ecosystem: btc)
      insert(:project, name: "Santiment", slug: san, ecosystem: eth)
      insert(:project, name: "Arbitrum", slug: arb, ecosystem: eth)
      insert(:project, name: "Xyz", slug: xyz, ecosystem: arb)
      insert(:project, name: "Abc", slug: abc, ecosystem: arb)
      insert(:project, name: "Ykc", slug: ykc, ecosystem: abc)

      list =
        Sanbase.Project.Job.compute_ecosystem_full_path()
        |> Enum.map(fn {p, e} -> {p.slug, e} end)

      expected_list = [
        {abc, "/#{eth}/#{arb}/#{abc}/"},
        {arb, "/#{eth}/#{arb}/"},
        {btc, "/#{btc}/"},
        {eth, "/#{eth}/"},
        {san, "/#{eth}/#{san}/"},
        {xyz, "/#{eth}/#{arb}/#{xyz}/"},
        {ykc, "/#{eth}/#{arb}/#{abc}/#{ykc}/"}
      ]

      assert Enum.sort(list) == Enum.sort(expected_list)
    end
  end

  describe "multiple ecosystems per project" do
    test "add ecosystem" do
      [eth, btc] = [unique_str("ethereum"), unique_str("bitcoin")]

      assert {:ok, _} = Sanbase.Ecosystem.create_ecosystem(eth)
      assert {:ok, _} = Sanbase.Ecosystem.create_ecosystem(btc)
      assert {:error, _} = Sanbase.Ecosystem.create_ecosystem(eth)

      assert {:ok, ecosystems} = Sanbase.Ecosystem.get_ecosystems()

      assert Enum.sort(ecosystems) == Enum.sort([btc, eth])
    end

    test "add ecosystem to a project" do
      project = insert(:random_erc20_project)

      assert {:ok, ecosystem_eth} = Sanbase.Ecosystem.create_ecosystem(unique_str("ethereum"))
      assert {:ok, ecosystem_arb} = Sanbase.Ecosystem.create_ecosystem(unique_str("arbitrum"))
      assert {:ok, _} = Sanbase.Ecosystem.create_ecosystem(unique_str("bitcoin"))

      assert {:ok, _} = Sanbase.Ecosystem.add_ecosystem_to_project(project.id, ecosystem_eth.id)
      assert {:ok, _} = Sanbase.Ecosystem.add_ecosystem_to_project(project.id, ecosystem_arb.id)

      assert {:ok, ecosystems} = Sanbase.Ecosystem.get_project_ecosystems(project.id)

      assert Enum.sort(ecosystems) ==
               Enum.sort([ecosystem_arb.ecosystem, ecosystem_eth.ecosystem])
    end

    test "get all projects in an ecosystem" do
      project = insert(:random_erc20_project)
      project2 = insert(:random_erc20_project)
      project3 = insert(:random_erc20_project)

      assert {:ok, ecosystem_eth} = Sanbase.Ecosystem.create_ecosystem(unique_str("ethereum"))
      assert {:ok, ecosystem_arb} = Sanbase.Ecosystem.create_ecosystem(unique_str("arbitrum"))

      assert {:ok, _} = Sanbase.Ecosystem.add_ecosystem_to_project(project.id, ecosystem_eth.id)
      assert {:ok, _} = Sanbase.Ecosystem.add_ecosystem_to_project(project2.id, ecosystem_eth.id)
      assert {:ok, _} = Sanbase.Ecosystem.add_ecosystem_to_project(project3.id, ecosystem_arb.id)

      assert {:ok, projects} =
               Sanbase.Ecosystem.get_projects_by_ecosystem_names([ecosystem_eth.ecosystem])

      assert Enum.sort(Enum.map(projects, & &1.id)) == Enum.sort([project.id, project2.id])

      assert {:ok, projects} =
               Sanbase.Ecosystem.get_projects_by_ecosystem_names([ecosystem_arb.ecosystem])

      assert Enum.map(projects, & &1.id) == [project3.id]
    end
  end
end

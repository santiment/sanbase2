defmodule Sanbase.Accounts.RoleTest do
  use Sanbase.DataCase, async: true

  alias Sanbase.Accounts.Role

  test "all/0 has every role whose id the module exposes, once" do
    ids = Enum.map(Role.all(), & &1.id)

    exposed_ids =
      for {fun, 0} <- Role.__info__(:functions),
          String.ends_with?(Atom.to_string(fun), "_role_id"),
          do: apply(Role, fun, [])

    assert Enum.sort(ids) == Enum.uniq(ids) |> Enum.sort()
    assert Enum.sort(exposed_ids) == Enum.sort(ids)
  end

  test "the test seeds committed all roles" do
    for role <- Role.all() do
      assert %Role{name: name} = Sanbase.Repo.get(Role, role.id)
      assert name == role.name
    end
  end
end

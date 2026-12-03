defmodule Sanbase.CaseHelpers do
  @doc ~s"""
  Check out a sandboxed connection for the test (shared with every process for
  sync tests).

  The connection is owned by a separate process that `on_exit` stops, so the
  test's transaction is rolled back before the next test starts. With a plain
  `Sandbox.checkout/1` in the test process the rollback happens asynchronously
  after the test process exits, and the next test could still see the previous
  test's transaction and its locks (e.g. `pg_try_advisory_xact_lock` in
  `Sanbase.Knowledge.Academy` returned `:reindex_already_running`).
  """
  defmacro checkout_shared(tags) do
    quote bind_quoted: [tags: tags] do
      repos =
        if tags[:checkout_repo] do
          tags[:checkout_repo]
        else
          Sanbase.Repo
        end

      # Allow defining of multiple repos
      repos
      |> List.wrap()
      |> Enum.each(fn repo ->
        owner = Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: not tags[:async])
        ExUnit.Callbacks.on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
      end)
    end
  end
end

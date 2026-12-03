defmodule Engram.DataMigrations.NoteNameKeyFleetTest do
  # The fleet path prod takes (docs/context/fleet-path-only-data-migration-bugs.md):
  # `note_name_key`'s pass on `Engram.Repo.Maintenance` as `engram_maintenance`
  # keys a real unkeyed row and then closes. `MaintenancePoolRegistryTest`
  # runs this pass too, but its fixtures are keyed at insert, so there the
  # fleet UPDATE touches nothing.
  use Engram.DataCase, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.{Crypto, Notes, Repo}
  alias Engram.DataMigrations.NoteNameKey
  alias Engram.Repo.Maintenance

  @query_event [:engram, :repo, :query]

  # Committed: the pool is a second connection and cannot see sandbox rows.
  setup do
    {user, note} =
      Sandbox.unboxed_run(Repo, fn ->
        {:ok, user} = Crypto.ensure_user_dek(insert(:user))
        insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
        {:ok, vault, _} = Engram.Vaults.register_vault(user, "Fleet", Ecto.UUID.generate())

        {:ok, note} =
          Notes.upsert_note(user, vault, %{"path" => "A/n.md", "content" => "x"}, actor: "api")

        # A row written before the `notes_set_name_key` trigger: no key.
        {:ok, _} =
          Repo.transaction(fn ->
            Repo.query!("SET LOCAL session_replication_role = replica")

            Repo.query!("UPDATE notes SET name_key = NULL WHERE id = $1", [
              Ecto.UUID.dump!(note.id)
            ])
          end)

        {user, note}
      end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        # The committed upsert also committed its `NoteCommitted` dispatcher,
        # and `oban_jobs` has no FK to users: left behind, the next test that
        # runs every pending dispatcher (`NoteCommittedDispatch.run/0`)
        # enqueues this note's jobs (ExtractNoteLinksTest, CI 2026-12-03).
        Repo.query!("DELETE FROM oban_jobs WHERE args->>'user_id' = $1", [user.id])

        Repo.delete_all(from(v in Engram.Vaults.Vault, where: v.user_id == ^user.id),
          skip_tenant_check: true
        )

        Repo.delete!(user, skip_tenant_check: true)
      end)
    end)

    assert [[nil]] = key(note.id)
    Engram.Test.MaintenancePool.start!()
    %{note: note}
  end

  defp key(id) do
    Sandbox.unboxed_run(Repo, fn ->
      Repo.query!("SELECT name_key FROM notes WHERE id = $1", [Ecto.UUID.dump!(id)]).rows
    end)
  end

  test "the fleet pass keys an unkeyed note and then closes", %{note: note} do
    test_pid = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      @query_event,
      fn _, _, %{repo: repo, query: sql}, _ ->
        if repo == Maintenance and sql =~ "UPDATE notes AS n",
          do: send(test_pid, :fleet_update)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:more, found} = NoteNameKey.run_pass()
    assert found[:rows] >= 1
    assert_received :fleet_update
    assert [[<<_, _::binary>>]] = key(note.id)
    assert :done = NoteNameKey.run_pass()
  end
end

defmodule Engram.DataMigrations.FolderTableLockTest do
  @moduledoc """
  FolderTable's SKIP LOCKED path, on REAL connections (see
  `Engram.CheckpointInterleave`): in the sandbox every process shares one
  connection, so a row lock never blocks and SKIP LOCKED never skips.

  A pass that skipped a note a writer held pointed nothing at its folder, but
  the note still needs it. Reporting `:done` there would close the ledger
  over an unresolved row.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import Engram.Factory

  alias Engram.CheckpointInterleave
  alias Engram.DataMigrations.FolderTable
  alias Engram.Repo

  setup do
    CheckpointInterleave.checkout_real!()
    # A live note with no folder reference, which this backfill heals, is one
    # an older release wrote: it stores its path (the shape CHECK needs it).
    Engram.Fixtures.keyed_writes!()

    user_id = Ecto.UUID.generate()
    on_exit(fn -> CheckpointInterleave.cleanup(user_id) end)

    user =
      insert(:user,
        id: user_id,
        email: "folder-lock-#{System.unique_integer([:positive])}@test.com"
      )

    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "FolderLock", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  defp ref(user, id) do
    {:ok, %{rows: [[ref]]}} =
      Repo.with_tenant(user.id, fn ->
        Repo.query!("SELECT folder_ref_id FROM notes WHERE id = $1", [Ecto.UUID.dump!(id)])
      end)

    ref
  end

  test "a note a writer holds keeps the pass open and is taken once released", %{
    user: user,
    vault: vault
  } do
    # The previous release's write: no reference, no folder row (the app's
    # own writers create the folder row).
    note = Engram.Fixtures.insert_note!(user, vault, %{path: "Dir/l.md", content: "x"})
    Engram.LegacyNullRefs.allow_committed!(:real)

    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        Repo.query!("UPDATE notes SET folder_ref_id = NULL WHERE id = $1", [
          Ecto.UUID.dump!(note.id)
        ])

        Repo.query!("DELETE FROM folders WHERE user_id = $1", [Ecto.UUID.dump!(user.id)])
      end)

    test = self()

    holder =
      Task.async(fn ->
        CheckpointInterleave.checkout_real!()

        Repo.with_tenant(user.id, fn ->
          Repo.query!("SELECT id FROM notes WHERE id = $1 FOR UPDATE", [Ecto.UUID.dump!(note.id)])
          send(test, :locked)

          receive do
            :release -> :ok
          after
            15_000 -> Repo.rollback(:test_timeout)
          end
        end)
      end)

    assert_receive :locked, 5_000

    # The folder row is created, the held note skipped: never `:done`.
    refute FolderTable.run_pass(user_ids: [user.id]) == :done
    refute FolderTable.run_pass(user_ids: [user.id]) == :done
    assert ref(user, note.id) == nil

    send(holder.pid, :release)
    Task.await(holder)

    assert {:more, _} = FolderTable.run_pass(user_ids: [user.id])
    assert ref(user, note.id) != nil
    assert :done = FolderTable.run_pass(user_ids: [user.id])
  end

  # Version 3: the "anything left?" look after a skip used only the NULL
  # test, so a held note whose reference names a DEAD row was not left over,
  # and a pass with nothing else to do reported `:done` over it (the drain
  # sees only NULLs, so nothing would ever heal it). Red before.
  test "a held note whose reference names a dead row keeps the pass open", %{
    user: user,
    vault: vault
  } do
    {:ok, note} =
      Engram.Notes.upsert_note(user, vault, %{"path" => "Dir/h.md", "content" => "x"},
        actor: "api"
      )

    live = ref(user, note.id)

    dead =
      Engram.FolderRows.insert!(user, vault, <<0::256>>, deleted_at: ~U[2026-11-01 00:00:00Z])

    # A reference written before `folder_ref_live_only` (20261107090000),
    # which now turns a new one to a dead row into NULL: replay it with the
    # triggers off (an operator restore's `replica` role) in one transaction
    # (this file runs on real connections: SET LOCAL needs one).
    {:ok, _} =
      Repo.transaction(fn ->
        Repo.query!("SET LOCAL session_replication_role = replica")

        Repo.query!("UPDATE notes SET folder_ref_id = $2 WHERE id = $1", [
          Ecto.UUID.dump!(note.id),
          Ecto.UUID.dump!(dead)
        ])
      end)

    test = self()

    holder =
      Task.async(fn ->
        CheckpointInterleave.checkout_real!()

        Repo.with_tenant(user.id, fn ->
          Repo.query!("SELECT id FROM notes WHERE id = $1 FOR UPDATE", [Ecto.UUID.dump!(note.id)])
          send(test, :locked)

          receive do
            :release -> :ok
          after
            15_000 -> Repo.rollback(:test_timeout)
          end
        end)
      end)

    assert_receive :locked, 5_000

    refute FolderTable.run_pass(user_ids: [user.id]) == :done
    assert ref(user, note.id) == Ecto.UUID.dump!(dead)

    send(holder.pid, :release)
    Task.await(holder)

    assert {:more, _} = FolderTable.run_pass(user_ids: [user.id])
    assert ref(user, note.id) == live
    assert :done = FolderTable.run_pass(user_ids: [user.id])
  end

  # #2339: `delete_account` deletes the user's vaults, then the user row.
  # FolderTable's chunk transaction held the user row FOR SHARE (the rotation
  # gate) and then wanted the vault row (the folders FK): opposite orders, and
  # Postgres killed the delete. The backfill now takes the vault rows first,
  # NOWAIT, so a user under deletion is deferred and the delete never waits.
  test "a pass never deadlocks with an account delete, and defers that user", %{
    user: user,
    vault: vault
  } do
    note = Engram.Fixtures.insert_note!(user, vault, %{path: "Dir/d.md", content: "x"})

    # Back to what the previous release left: no folder row, no ref.
    Engram.LegacyNullRefs.allow_committed!(:real)

    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        Repo.query!("UPDATE notes SET folder_ref_id = NULL WHERE user_id = $1", [
          Ecto.UUID.dump!(user.id)
        ])

        Repo.query!("DELETE FROM folders WHERE user_id = $1", [Ecto.UUID.dump!(user.id)])
      end)

    test = self()

    deleter =
      Task.async(fn ->
        CheckpointInterleave.checkout_real!()

        Repo.with_tenant(user.id, fn ->
          # The first half of Lifecycle.hard_delete's transaction.
          Repo.delete_all(from(v in Engram.Vaults.Vault, where: v.user_id == ^user.id))
          send(test, :vaults_deleted)

          receive do
            :continue -> :ok
          after
            15_000 -> Repo.rollback(:test_timeout)
          end

          # The second half: the user row.
          Repo.delete_all(from(u in Engram.Accounts.User, where: u.id == ^user.id),
            skip_tenant_check: true
          )
        end)
      end)

    assert_receive :vaults_deleted, 5_000

    pass =
      Task.async(fn ->
        CheckpointInterleave.checkout_real!()
        FolderTable.run_pass(user_ids: [user.id])
      end)

    # The pass must not wait on the delete's vault rows (an unfixed one holds
    # the user row and blocks there, which deadlocks once the delete goes on).
    assert {:ok, {:more, stats}} = Task.yield(pass, 3_000) || Task.shutdown(pass, :brutal_kill)
    assert stats[:blocked] >= 1

    send(deleter.pid, :continue)
    assert {:ok, _} = Task.await(deleter, 15_000)
    assert note.id
  end

  # A folder row's change takes its vault's seq (`folders_set_change_seq`), so
  # a pass that updated the folder first held it while it waited for the vault,
  # the reverse of a note create (vault, then the folder's row).
  test "a pass takes the vault before a folder it marks explicit", %{user: user, vault: vault} do
    :ok = Engram.Fixtures.marker_rows(%{})
    {:ok, _} = Engram.Notes.create_folder_marker(user, vault, "Kept")
    vault_id = Ecto.UUID.dump!(vault.id)

    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        Repo.query!("UPDATE folders SET explicit = false WHERE vault_id = $1 AND id <> $1", [
          vault_id
        ])
      end)

    test = self()

    writer =
      Task.async(fn ->
        CheckpointInterleave.checkout_real!()

        Repo.with_tenant(user.id, fn ->
          :ok = Engram.Vaults.lock_seq!(vault.id)
          send(test, :locked)

          receive do
            :continue -> :ok
          after
            15_000 -> Repo.rollback(:test_timeout)
          end

          # NOWAIT: a pass that holds the row fails this at once.
          Repo.query!(
            "SELECT id FROM folders WHERE vault_id = $1 AND id <> $1 FOR SHARE NOWAIT",
            [vault_id]
          ).num_rows
        end)
      end)

    assert_receive :locked, 5_000

    pass =
      Task.async(fn ->
        CheckpointInterleave.checkout_real!()
        FolderTable.run_pass(user_ids: [user.id])
      end)

    CheckpointInterleave.await_lock_wait()
    send(writer.pid, :continue)
    assert {:ok, 1} = Task.await(writer, 15_000)
    assert {:more, _} = Task.await(pass, 15_000)

    assert {:ok, %{rows: [[true]]}} =
             Repo.with_tenant(user.id, fn ->
               Repo.query!("SELECT explicit FROM folders WHERE vault_id = $1 AND id <> $1", [
                 vault_id
               ])
             end)
  end
end

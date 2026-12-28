defmodule Engram.Workers.BackfillCrdtStateLockTest do
  @moduledoc """
  The seed UPDATE's fence must hold across a row-lock wait.

  `BackfillCrdtState.write_seed/3` seeds a note only while it still has no
  CRDT state. A checkpoint that commits while the seed waits on the notes
  row lock gives the note state; the seed must then write nothing. In READ
  COMMITTED the waiting UPDATE re-checks its WHERE on the newest notes row
  (EvalPlanQual), but a subquery on `note_bodies` there still sees the body
  as the statement first read it: NULL. So a fence on the body would pass
  and overwrite the checkpoint. The fence reads the locked row's
  `crdt_state_nonce` instead (`Engram.Notes.NoteBody` moduledoc).

  Two real sessions: the sandbox shares one transaction across processes,
  so everything is created through `unboxed_run` and deleted afterwards
  (as `Engram.Notes.LockedReadBodyTest`).
  """
  use ExUnit.Case, async: false

  import Ecto.Query
  import Engram.Factory
  import Engram.RealConnections

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.{Notes, Repo, Vaults}
  alias Engram.Notes.NoteBody
  alias Engram.Workers.BackfillCrdtState

  setup do
    Sandbox.unboxed_run(Repo, fn ->
      user = insert(:user)
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)
      {:ok, vault, _} = Vaults.register_vault(user, "SeedLock", Ecto.UUID.generate())

      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "S.md", "content" => "# S\n"}, actor: "api")

      # A seedable note: no CRDT state in either copy, no tail.
      {:ok, _} =
        Repo.with_tenant(user.id, fn ->
          Engram.Fixtures.write_note_body!(note.id,
            crdt_state_ciphertext: nil,
            crdt_state_nonce: nil
          )

          Repo.delete_all(from(l in Engram.Notes.CrdtUpdateLog, where: l.note_id == ^note.id))

          NoteBody.put!({note.id, crdt_state_ciphertext: nil, crdt_state_nonce: nil})
        end)

      on_exit(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          id = Ecto.UUID.dump!(user.id)
          delete_jobs(user.id)

          for table <- ~w(note_revisions crdt_update_log notes vaults) do
            Repo.query!("DELETE FROM #{table} WHERE user_id = $1", [id])
          end

          Repo.query!("DELETE FROM users WHERE id = $1", [id])
        end)
      end)

      %{user: user, note: note}
    end)
  end

  test "a checkpoint committed during the seed's lock wait is not overwritten", ctx do
    nonce = <<1>> <> :crypto.strong_rand_bytes(12)
    ct = :crypto.strong_rand_bytes(40)
    parent = self()

    assert Sandbox.unboxed_run(Repo, fn ->
             {:ok, any} =
               Repo.with_tenant(ctx.user.id, fn ->
                 Repo.exists?(where(BackfillCrdtState.seedable(), [n], n.id == ^ctx.note.id))
               end)

             any
           end),
           "precondition: the note is seedable"

    # A checkpoint: the first snapshot, the nonce on `notes` and the body in
    # `note_bodies`, one transaction.
    holder =
      hold(fn ->
        Repo.query!("UPDATE notes SET crdt_state_nonce = $2 WHERE id = $1", [
          Ecto.UUID.dump!(ctx.note.id),
          nonce
        ])

        NoteBody.put!({ctx.note.id, crdt_state_ciphertext: ct, crdt_state_nonce: nonce})
      end)

    seeder =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          send(parent, {:seeder_pid, backend_pid()})

          Repo.with_tenant(ctx.user.id, fn ->
            BackfillCrdtState.write_seed(ctx.note.id, <<9, 9, 9>>, <<8, 8, 8>>)
          end)
        end)
      end)

    assert_receive {:seeder_pid, seeder_pid}, 5_000
    # That backend only: another session's wait must not release the holder.
    Sandbox.unboxed_run(Repo, fn -> await_backend_waiting(seeder_pid) end)
    release(holder)

    assert {:ok, 0} = Task.await(seeder, 10_000)

    %{rows: [[notes_nonce, body]]} =
      Sandbox.unboxed_run(Repo, fn ->
        Repo.query!(
          "SELECT n.crdt_state_nonce, b.crdt_ct FROM notes n JOIN note_bodies b ON b.note_id = n.id WHERE n.id = $1",
          [Ecto.UUID.dump!(ctx.note.id)]
        )
      end)

    assert notes_nonce == nonce
    assert body == nonce <> ct
  end
end

defmodule Engram.Notes.LockedReadBodyTest do
  @moduledoc """
  A row-locked read that WAITED must see the body the lock holder committed.

  In READ COMMITTED, a `SELECT ... FOR UPDATE OF n0` that waits on the notes
  row re-fetches only the locked relation at its newest version
  (EvalPlanQual); every joined relation (a LEFT JOINed `note_bodies`) comes
  back as the statement first read it. So a locked read that joins the body
  pairs a fresh notes row with a stale body, and the write behind it loses
  its snapshot fence every time it actually waited. Locked reads therefore
  lock in one statement and read the body from `note_bodies` in a fresh one
  (`Engram.Notes.NoteBody` moduledoc).

  Two real sessions: the sandbox shares one transaction across processes,
  so everything is created through `unboxed_run` and deleted afterwards.
  """
  use ExUnit.Case, async: false

  import Engram.Factory
  import Engram.RealConnections

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.{Notes, Repo, Vaults}

  setup do
    Sandbox.unboxed_run(Repo, fn ->
      user = insert(:user)
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)
      {:ok, vault, _} = Vaults.register_vault(user, "Locked", Ecto.UUID.generate())

      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "L.md", "content" => "# L\n"}, actor: "api")

      on_exit(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          id = Ecto.UUID.dump!(user.id)
          # The write committed for real, and so did its jobs: a later test
          # asserting nothing is enqueued would see them.
          delete_jobs(user.id)

          for table <- ~w(note_revisions crdt_update_log notes vaults) do
            Repo.query!("DELETE FROM #{table} WHERE user_id = $1", [id])
          end

          Repo.query!("DELETE FROM users WHERE id = $1", [id])
        end)
      end)

      %{user: user, vault: vault, note: note}
    end)
  end

  test "get_note_for_update after a wait returns the committed CRDT state", ctx do
    nonce = <<1>> <> :crypto.strong_rand_bytes(12)
    ct = :crypto.strong_rand_bytes(40)
    parent = self()

    # A checkpoint-shaped write: a new snapshot under a new nonce, the nonce on
    # `notes` and the body in `note_bodies`, as the app writes it
    # (`NoteBody.put!/2`), in one transaction.
    holder =
      hold(fn ->
        Repo.query!("UPDATE notes SET crdt_state_nonce = $2 WHERE id = $1", [
          Ecto.UUID.dump!(ctx.note.id),
          nonce
        ])

        Engram.Notes.NoteBody.put!(
          {ctx.note.id, crdt_state_ciphertext: ct, crdt_state_nonce: nonce}
        )
      end)

    reader =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          send(parent, {:reader_pid, backend_pid()})

          Repo.with_tenant(ctx.user.id, fn ->
            Notes.get_note_for_update(ctx.user, ctx.vault, "L.md")
          end)
        end)
      end)

    assert_receive {:reader_pid, reader_pid}, 5_000
    # That backend only: another session's wait must not release the holder.
    Sandbox.unboxed_run(Repo, fn -> await_backend_waiting(reader_pid) end)
    release(holder)

    assert {:ok, {:ok, note}} = Task.await(reader, 10_000)
    assert note.crdt_state_nonce == nonce
    assert note.crdt_state_ciphertext == ct
  end
end

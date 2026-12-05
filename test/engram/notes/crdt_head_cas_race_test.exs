defmodule Engram.Notes.CrdtHeadCasRaceTest do
  @moduledoc """
  The head self-heal (`CrdtTransport.store_head_if_unchanged/4`) must never
  store a head for a state the note has already left. A stored head is
  trusted by the stale-delete fast path (`Notes.check_delete_base`): a stale
  one accepts a delete from a device that never saw the newest edits.

    * an append still in flight (its tail row inserted, not committed) is
      invisible to the CAS subquery and, with the head already NULL, takes no
      row lock the CAS UPDATE waits on;
    * a checkpoint that prunes part of the tail between the watermark and the
      rebuild leaves the tail's max id unchanged, so a max-only watermark
      passes over a rebuild that missed the pruned rows.

  Two real sessions: everything is committed through `unboxed_run` and
  deleted afterwards (as `Engram.Workers.BackfillCrdtStateLockTest`).
  """
  use ExUnit.Case, async: false

  import Engram.Factory

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.{Notes, Repo, Vaults}
  alias Engram.Notes.{CrdtPersistence, CrdtTransport, CrdtUpdateLog}

  @stale String.duplicate("S", 43)

  setup do
    Sandbox.unboxed_run(Repo, fn ->
      user = insert(:user)

      on_exit(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          id = Ecto.UUID.dump!(user.id)
          Repo.query!("DELETE FROM oban_jobs WHERE args->>'user_id' = $1", [user.id])

          for table <- ~w(note_revisions crdt_update_log note_bodies notes vaults) do
            Repo.query!("DELETE FROM #{table} WHERE user_id = $1", [id])
          end

          Repo.query!("DELETE FROM users WHERE id = $1", [id])
        end)
      end)

      {:ok, user} = Engram.Crypto.ensure_user_dek(user)
      {:ok, vault, _} = Vaults.register_vault(user, "HeadCas", Ecto.UUID.generate())

      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "H.md", "content" => "# H\n"}, actor: "api")

      %{user: user, vault: vault, note: note}
    end)
  end

  defp tail_row!(user, vault, note_id) do
    %CrdtUpdateLog{}
    |> CrdtUpdateLog.changeset(%{
      note_id: note_id,
      user_id: user.id,
      vault_id: vault.id,
      update_ciphertext: <<0>>,
      update_nonce: <<0>>
    })
    |> Repo.insert!()
  end

  defp append!(user, vault, note_id) do
    Sandbox.unboxed_run(Repo, fn ->
      {:ok, row} = Repo.with_tenant(user.id, fn -> tail_row!(user, vault, note_id) end)
      row.id
    end)
  end

  defp head(note_id) do
    %{rows: [[head]]} =
      Sandbox.unboxed_run(Repo, fn ->
        Repo.query!("SELECT crdt_head FROM notes WHERE id = $1", [Ecto.UUID.dump!(note_id)])
      end)

    head
  end

  defp watermark(user, note_id),
    do: Sandbox.unboxed_run(Repo, fn -> CrdtTransport.tail_watermark(user, note_id) end)

  defp store(user, note_id, wm) do
    Sandbox.unboxed_run(Repo, fn ->
      CrdtTransport.store_head_if_unchanged(user, note_id, @stale, wm)
    end)
  end

  test "an append in flight during the CAS is not overwritten", ctx do
    %{user: user, vault: vault, note: note} = ctx
    append!(user, vault, note.id)
    assert head(note.id) == nil, "precondition: the head is NULL"

    # The self-heal took its watermark and rebuilt the doc before the edit.
    wm = watermark(user, note.id)
    parent = self()

    appender =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          Repo.with_tenant(user.id, fn ->
            # The append statement ran (row inserted, head already NULL so
            # nothing to reset) and its transaction has not committed yet.
            tail_row!(user, vault, note.id)
            send(parent, :appended)
            receive do: (:commit -> :ok)
          end)
        end)
      end)

    assert_receive :appended, 5_000
    storer = Task.async(fn -> store(user, note.id, wm) end)
    # Whether the CAS waits on the appender or refuses outright, it must not
    # have stored by the time the append commits.
    Process.sleep(200)
    send(appender.pid, :commit)
    Task.await(appender, 10_000)
    assert {:ok, {0, nil}} = Task.await(storer, 10_000)

    assert head(note.id) == nil,
           "a head computed before an in-flight append must not be stored"
  end

  test "a checkpoint that prunes part of the tail under the rebuild is caught", ctx do
    %{user: user, vault: vault, note: note} = ctx
    a = append!(user, vault, note.id)
    b = append!(user, vault, note.id)
    wm = watermark(user, note.id)
    pruned = Enum.min([a, b])

    # A checkpoint commits: a new snapshot (new nonce) folding in `pruned`,
    # which it deletes; the newer row was appended after the room's snapshot
    # call and stays, so the tail's max id is unchanged. The rebuild read the
    # OLD snapshot and the pruned tail.
    Sandbox.unboxed_run(Repo, fn ->
      Repo.query!("DELETE FROM crdt_update_log WHERE id = $1", [Ecto.UUID.dump!(pruned)])

      Repo.query!(
        "UPDATE notes SET crdt_state_nonce = $2 WHERE id = $1",
        [Ecto.UUID.dump!(note.id), <<1>> <> :crypto.strong_rand_bytes(12)]
      )
    end)

    assert {:ok, {0, nil}} = store(user, note.id, wm)
    assert head(note.id) == nil, "a head rebuilt over a pruned tail must not be stored"
  end

  # The append is one statement: its tail insert and its head reset read the
  # statement's snapshot, and the foreign-key lock on the note row is taken
  # only at the END of that statement. A CAS that locks the row in between
  # sees no lock to skip and no tail row (uncommitted), stores its head, and
  # the reset, having already read a NULL head, never clears it.
  test "an append whose statement began before the CAS lock still resets the head", ctx do
    %{user: user, vault: vault, note: note} = ctx
    append!(user, vault, note.id)
    assert head(note.id) == nil, "precondition: the head is NULL"
    parent = self()
    id = Ecto.UUID.dump!(note.id)

    # The CAS of `store_head_if_unchanged/4`, paused between its row lock and
    # its write. Its watermark check would pass: the append row is invisible.
    cas =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          Repo.with_tenant(user.id, fn ->
            Repo.query!("SELECT 1 FROM notes WHERE id = $1 FOR UPDATE", [id])
            send(parent, :locked)
            receive do: (:store -> :ok)

            Repo.query!(
              "UPDATE notes SET crdt_head = $2 WHERE id = $1 AND crdt_head IS NULL",
              [id, @stale]
            )
          end)
        end)
      end)

    assert_receive :locked, 5_000

    appender =
      Task.async(fn ->
        {:ok, %{state: upd}} = Engram.Notes.CrdtBridge.merge_plaintext(nil, "moved on")
        doc = Engram.Notes.CrdtBridge.new_doc()
        :ok = Yex.apply_update(doc, upd)
        st = %{user_id: user.id, vault_id: vault.id, note_id: note.id}
        Sandbox.unboxed_run(Repo, fn -> CrdtPersistence.update_v1(st, upd, note.id, doc) end)
      end)

    await_lock_waiter!()
    send(cas.pid, :store)
    Task.await(cas, 10_000)
    Task.await(appender, 10_000)

    assert tail_count(note.id) == 2, "precondition: the append committed"
    assert head(note.id) == nil, "a head stored under an in-flight append must be reset by it"
  end

  # Row ids are uuidv7 from each node's clock, so during a room handoff a
  # row can commit with an id below one already in the tail. A checkpoint
  # that prunes one row while such an append adds one leaves both the count
  # and the newest id unchanged; only the snapshot (its nonce) moved.
  test "a prune and a lower-id append together are still caught", ctx do
    %{user: user, vault: vault, note: note} = ctx
    old = append!(user, vault, note.id)
    ahead = "ffffffff-ffff-7fff-bfff-ffffffffffff"

    Sandbox.unboxed_run(Repo, fn ->
      Repo.with_tenant(user.id, fn ->
        %CrdtUpdateLog{id: ahead}
        |> CrdtUpdateLog.changeset(%{
          note_id: note.id,
          user_id: user.id,
          vault_id: vault.id,
          update_ciphertext: <<0>>,
          update_nonce: <<0>>
        })
        |> Repo.insert!()
      end)
    end)

    wm = watermark(user, note.id)

    Sandbox.unboxed_run(Repo, fn ->
      Repo.query!("DELETE FROM crdt_update_log WHERE id = $1", [Ecto.UUID.dump!(old)])

      Repo.query!(
        "UPDATE notes SET crdt_state_nonce = $2 WHERE id = $1",
        [Ecto.UUID.dump!(note.id), <<2>> <> :crypto.strong_rand_bytes(12)]
      )
    end)

    append!(user, vault, note.id)
    assert {:ok, {0, nil}} = store(user, note.id, wm)
    assert head(note.id) == nil, "a head rebuilt across a checkpoint must not be stored"
  end

  # A CAS that skips a note an append holds must not touch its body row: the
  # body sync re-checks a row the append changed against the notes row as of
  # its own snapshot, so it writes back the head the append just cleared.
  test "a skipped CAS does not restore a body head an append cleared", ctx do
    %{user: user, vault: vault, note: note} = ctx
    id = Ecto.UUID.dump!(note.id)

    Sandbox.unboxed_run(Repo, fn ->
      Repo.query!("UPDATE notes SET crdt_head = $2 WHERE id = $1", [id, @stale])
      Repo.query!("UPDATE note_bodies SET crdt_head = NULL WHERE note_id = $1", [id])
    end)

    wm = watermark(user, note.id)
    parent = self()

    # What the append statement and its body reset do, held open.
    appender =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          Repo.with_tenant(user.id, fn ->
            tail_row!(user, vault, note.id)
            Repo.query!("UPDATE notes SET crdt_head = NULL WHERE id = $1", [id])
            _ = Engram.Notes.NoteBody.put!({note.id, crdt_head: nil})
            send(parent, :appended)
            receive do: (:commit -> :ok)
          end)
        end)
      end)

    assert_receive :appended, 5_000
    storer = Task.async(fn -> store(user, note.id, wm) end)
    Process.sleep(300)
    send(appender.pid, :commit)
    Task.await(appender, 10_000)
    assert {:ok, {0, nil}} = Task.await(storer, 10_000)

    assert head(note.id) == nil
    assert body_head(note.id) == nil, "the body head the append cleared must stay cleared"
  end

  defp tail_count(note_id) do
    %{rows: [[n]]} =
      Sandbox.unboxed_run(Repo, fn ->
        Repo.query!("SELECT count(*) FROM crdt_update_log WHERE note_id = $1", [
          Ecto.UUID.dump!(note_id)
        ])
      end)

    n
  end

  defp body_head(note_id) do
    %{rows: [[head]]} =
      Sandbox.unboxed_run(Repo, fn ->
        Repo.query!("SELECT crdt_head FROM note_bodies WHERE note_id = $1", [
          Ecto.UUID.dump!(note_id)
        ])
      end)

    head
  end

  # Until another session waits on a row lock (the appender behind the CAS).
  defp await_lock_waiter!(tries \\ 100) do
    %{rows: [[n]]} =
      Sandbox.unboxed_run(Repo, fn ->
        Repo.query!(
          "SELECT count(*) FROM pg_stat_activity " <>
            "WHERE datname = current_database() AND wait_event_type = 'Lock'"
        )
      end)

    cond do
      n > 0 -> :ok
      tries == 0 -> flunk("the appender never waited on the CAS lock")
      true -> Process.sleep(50) && await_lock_waiter!(tries - 1)
    end
  end
end

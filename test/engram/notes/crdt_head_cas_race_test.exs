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
  alias Engram.Notes.{CrdtTransport, CrdtUpdateLog}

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
end

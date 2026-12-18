defmodule Engram.Notes.IndexStateDualWriteTest do
  # A9 step 1: every writer of an embed bookkeeping column writes
  # `note_index_state` itself. The `notes_sync_index_state` trigger is turned
  # off in each test (DDL rolls back with the sandbox), so only the explicit
  # write can fill the state row. E-F5: a restore rebuilds `note_attrs`.
  use Engram.DataCase, async: false

  import Ecto.Query

  alias Engram.{Folders, Notes, Repo}
  alias Engram.Notes.{IndexState, Note, NoteAttr, NoteIndexState}
  alias Engram.Workers.EmbedNote.CrashGuard

  setup do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)
    {:ok, note} = put(user, vault, "A.md", "# A\n\nbody")
    Repo.query!("ALTER TABLE notes DISABLE TRIGGER notes_sync_index_state")
    %{user: user, vault: vault, note: note}
  end

  defp put(user, vault, path, content),
    do: Notes.upsert_note(user, vault, %{"path" => path, "content" => content}, actor: "api")

  defp state(id), do: Repo.get(NoteIndexState, id, skip_tenant_check: true)

  defp assert_mirrors(id) do
    row = Engram.Fixtures.raw_note!(id)
    cols = IndexState.columns() -- [:note_live]
    assert Map.take(state(id), cols) == Map.take(row, cols)
  end

  test "update_all writes both tables", %{note: n} do
    at = ~U[2026-12-17 10:00:00.000000Z]

    {1, [id]} =
      Repo.with_tenant!(n.user_id, fn ->
        IndexState.update_all(from(x in Note, where: x.id == ^n.id),
          set: [embed_retry_after: at, index_tier: "floor", chunk_count: 3, payload_hash: <<9>>]
        )
      end)

    assert id == n.id
    assert %{embed_retry_after: ^at, index_tier: "floor", chunk_count: 3} = state(n.id)
    assert_mirrors(n.id)
  end

  test "a sync that finds the row equal writes no new row version", %{note: n} do
    Repo.with_tenant!(n.user_id, fn ->
      IndexState.update_all(from(x in Note, where: x.id == ^n.id), set: [embed_model: "m"])
    end)

    xmin = fn ->
      Repo.query!("SELECT xmin::text FROM note_index_state WHERE note_id = $1", [
        Ecto.UUID.dump!(n.id)
      ]).rows
    end

    before = xmin.()
    assert :ok == Repo.with_tenant!(n.user_id, fn -> IndexState.sync!([n.id]) end)
    assert before == xmin.()
  end

  # Review: the sync is the trigger's own upsert, so a note whose state row
  # is missing (a pre-backfill note) gets one, as the trigger would give it.
  test "sync! creates a missing state row", %{note: n} do
    Repo.delete_all(from(s in NoteIndexState, where: s.note_id == ^n.id), skip_tenant_check: true)
    assert is_nil(state(n.id))

    Repo.with_tenant!(n.user_id, fn ->
      IndexState.update_all(from(x in Note, where: x.id == ^n.id), set: [embed_model: "m"])
    end)

    assert %{embed_model: "m"} = state(n.id)
    assert_mirrors(n.id)
  end

  # Review: the maintenance-pool writers (`flag_notes_for_rebuild/2` from the
  # orphan sweep) run outside any transaction. The notes write and its state
  # copy must still commit together: a copy that fails leaves notes as it was.
  test "a failed state copy rolls back the notes write outside a transaction", %{note: n} do
    Repo.with_tenant!(n.user_id, fn ->
      IndexState.update_all(from(x in Note, where: x.id == ^n.id),
        set: [embed_hash: "h", dense_indexed_hash: "h"]
      )
    end)

    Repo.query!("""
    CREATE FUNCTION review_fail_state() RETURNS trigger LANGUAGE plpgsql AS
    $$ BEGIN RAISE EXCEPTION 'state copy failed'; END $$
    """)

    Repo.query!("""
    CREATE TRIGGER review_fail_state BEFORE UPDATE ON note_index_state
      FOR EACH ROW EXECUTE FUNCTION review_fail_state()
    """)

    assert_raise Postgrex.Error, ~r/state copy failed/, fn ->
      Engram.Indexing.flag_notes_for_rebuild([n.id], Repo)
    end

    assert %{embed_hash: "h"} = Engram.Fixtures.raw_note!(n.id)
    assert %{embed_hash: "h"} = state(n.id)
  end

  test "the crash guard's stamp, release and clear write both", %{note: n} do
    note = Repo.get!(Note, n.id, skip_tenant_check: true)
    assert {:ok, at} = CrashGuard.stamp(note)
    assert %{embed_started_at: %DateTime{}, embed_started_hash: hash} = state(n.id)
    assert hash == note.content_hash
    assert_mirrors(n.id)

    :ok = CrashGuard.release(note, at)
    assert %{embed_started_at: nil} = state(n.id)
    assert_mirrors(n.id)
  end

  test "a trash clears embed_hash and note_live on the state row", %{user: u, vault: v, note: n} do
    Repo.with_tenant!(u.id, fn ->
      IndexState.update_all(from(x in Note, where: x.id == ^n.id),
        set: [embed_hash: "h", dense_indexed_hash: "h"]
      )
    end)

    assert %{embed_hash: "h"} = state(n.id)
    assert :ok = Notes.delete_note(u, v, "A.md")
    assert %{embed_hash: nil, dense_indexed_hash: nil, note_live: false} = state(n.id)
    assert_mirrors(n.id)
  end

  test "restore rebuilds the note_attrs a trash dropped", %{user: u, vault: v} do
    {:ok, n} = put(u, v, "D/B.md", "---\nstatus: draft\nauthor: ann\n---\n# B\n\nbody")
    op = Ecto.UUID.generate()
    assert {:ok, _} = Folders.delete(u, v, "D", recursive: true, op_id: op)
    Repo.delete_all(from(a in NoteAttr, where: a.note_id == ^n.id), skip_tenant_check: true)

    {:ok, plan} = Notes.plan_restore(u, v, op, DateTime.add(DateTime.utc_now(), -1, :day))
    assert {:ok, %{restored: [_]}} = Notes.restore_notes(u, v, op, plan.notes)

    attrs = Repo.all(from(a in NoteAttr, where: a.note_id == ^n.id), skip_tenant_check: true)
    assert attrs != []
  end

  test "an upsert over a tombstone (resurrect-rename) rebuilds note_attrs", %{user: u, vault: v} do
    {:ok, n} = put(u, v, "B.md", "---\nstatus: draft\n---\n# B\n\nbody")
    assert :ok = Notes.delete_note(u, v, "B.md")
    Repo.delete_all(from(a in NoteAttr, where: a.note_id == ^n.id), skip_tenant_check: true)

    # Same client id re-pushed at a different path: revives the tombstone.
    {:ok, back} =
      Notes.upsert_note(
        u,
        v,
        %{"id" => n.id, "path" => "C.md", "content" => "---\nstatus: draft\n---\n# B\n\nbody"},
        actor: "api"
      )

    assert back.id == n.id
    attrs = Repo.all(from(a in NoteAttr, where: a.note_id == ^n.id), skip_tenant_check: true)
    assert attrs != []
  end
end

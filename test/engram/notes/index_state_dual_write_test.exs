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

  describe "rebuild_note_attrs batching" do
    defp revived(user, vault, count) do
      for i <- 1..count do
        content = "---\nstatus: draft\nteam: t#{i}\nkey#{i}: v#{i}\n---\n# N#{i}\n\nbody"
        {:ok, n} = put(user, vault, "Q/n#{i}.md", content)
        n.id |> Engram.Fixtures.raw_note!() |> Map.put(:content, content)
      end
    end

    defp rebuild_queries(user, notes) do
      {:ok, {_res, queries}} =
        Repo.with_tenant(user.id, fn ->
          Engram.QueryRecorder.record(fn -> Engram.Indexing.rebuild_note_attrs(user, notes) end)
        end)

      length(queries)
    end

    defp measure(u, notes, cold?) do
      Repo.delete_all(NoteAttr, skip_tenant_check: true)
      if cold?, do: Repo.delete_all(Engram.Notes.FrontmatterKey, skip_tenant_check: true)
      rebuild_queries(u, notes)
    end

    for cold? <- [false, true] do
      test "the query count does not grow with the notes (cold keys: #{cold?})", %{
        user: u,
        vault: v
      } do
        one = revived(u, v, 1)
        many = revived(u, v, 20)
        # Warm the dictionary so the warm case starts with every key present.
        rebuild_queries(u, many)

        q1 = measure(u, one, unquote(cold?))
        q20 = measure(u, many, unquote(cold?))

        assert q20 == q1
        assert Repo.aggregate(NoteAttr, :count, skip_tenant_check: true) > 20
      end
    end

    test "a key the reaper deleted drops that value, not the chunk", %{user: u} do
      gone = Engram.Notes.FrontmatterKeys.first_user_id() + 500
      rows = %{"n1" => [%{key_id: 1}, %{key_id: gone}], "n2" => [%{key_id: 1}]}

      {:ok, kept} = Repo.with_tenant(u.id, fn -> Engram.Indexing.held_attr_rows(u.id, rows) end)

      assert kept == %{"n1" => [%{key_id: 1}], "n2" => [%{key_id: 1}]}
    end
  end
end

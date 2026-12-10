defmodule Engram.Indexing.ChunksRetiredTest do
  @moduledoc """
  Step 3 of retiring `chunks` (the code removal): every reader reads
  `chunk_points`, whatever the copy's ledger says, and nothing writes
  `chunks` except `ChunkRows.retire!/1`, which deletes a note's rows only
  while the copy is open (a self-host that has not finished it).

  The fixtures make the two tables DISAGREE on purpose (a different point
  id or fingerprint), so each assertion shows which table answered.

  `async: false`: the ledger's done answer is a node-wide cache
  (`DataMigrations.done?/2`), dropped on exit.
  """
  use Engram.DataCase, async: false

  alias Engram.DataMigrations
  alias Engram.Indexing
  alias Engram.Indexing.ChunkRows
  alias Engram.Notes
  alias Engram.Notes.{Chunk, ChunkPoint}
  alias Engram.ServiceConfig.Overrides
  alias Engram.Vector.PointIds

  @ledger "chunk_points_backfill"
  @latch "chunks_write_stopped"

  setup do
    {:ok, user} = Engram.Crypto.ensure_user_dek(insert(:user))
    vault = insert(:vault, user: user)
    note = insert(:note, user: user, vault: vault)

    on_exit(fn ->
      DataMigrations.forget(@ledger, 1)
      DataMigrations.forget(@latch, 1)
    end)

    :ok = ChunkRows.forget_copied()
    %{user: user, vault: vault, note: note}
  end

  defp done!(name) do
    :ok = DataMigrations.mark_done(name, 1)
    :ok = ChunkRows.forget_copied()
  end

  defp chunk!(note, attrs) do
    Repo.insert!(
      struct(
        %Chunk{
          note_id: note.id,
          user_id: note.user_id,
          vault_id: note.vault_id,
          position: 0,
          char_start: 0,
          char_end: 10,
          qdrant_point_id: Ecto.UUID.generate(),
          context_hmac: "h"
        },
        attrs
      ),
      skip_tenant_check: true
    )
  end

  defp point!(note, attrs) do
    Repo.insert!(
      struct(
        %ChunkPoint{
          point_id: Ecto.UUID.generate(),
          note_id: note.id,
          user_id: note.user_id,
          position: 0,
          char_start: 0,
          char_end: 10,
          context_hmac: "h"
        },
        attrs
      ),
      skip_tenant_check: true
    )
  end

  defp chunk_rows(note),
    do: Repo.all(from(c in Chunk, where: c.note_id == ^note.id), skip_tenant_check: true)

  defp retire!(note), do: Repo.with_tenant!(note.user_id, fn -> ChunkRows.retire!([note.id]) end)

  describe "readers" do
    test "read chunk_points while the copy is still open", %{user: u, note: note} do
      chunk = chunk!(note, %{})
      p = point!(note, %{})
      refute ChunkRows.copied?()

      assert Indexing.point_ids_for_note(note) == [p.point_id]
      assert Notes.note_ids_by_qdrant_points(u, [p.point_id]) == %{p.point_id => note.id}
      assert Notes.note_ids_by_qdrant_points(u, [chunk.qdrant_point_id]) == %{}
      assert PointIds.known([p.point_id, chunk.qdrant_point_id]) == MapSet.new([p.point_id])
      assert Indexing.point_count(u.id, exact: true) == 1
      assert Repo.with_tenant!(u.id, fn -> Indexing.has_rows?(note.id) end)
    end

    test "the reuse read returns chunk_points rows with their member fingerprints",
         %{note: note} do
      chunk!(note, %{context_hmac: "from-chunks"})
      hexes = ["00112233445566aa", "ffeeddccbbaa9988"]
      fps = Enum.map_join(hexes, &Base.decode16!(&1, case: :lower))
      p = point!(note, %{context_hmac: "x", token_count: 7, member_fps: fps, slice_sum: 9})

      assert [row] = Repo.with_tenant!(note.user_id, fn -> ChunkRows.note_rows(note.id) end)
      assert row.point_id == p.point_id
      assert {row.context_hmac, row.token_count, row.member_hmacs} == {"x", 7, hexes}
      assert row.slice_sum == 9
    end

    test "the counters count chunk_points only", %{note: note} do
      chunk!(note, %{})
      point!(note, %{})
      point!(note, %{position: 1})

      Repo.query!("UPDATE note_index_state SET points = 0 WHERE note_id = $1", [
        Ecto.UUID.dump!(note.id)
      ])

      Repo.with_tenant!(note.user_id, fn -> ChunkRows.recount!([note.id]) end)

      assert %{rows: [[2]]} =
               Repo.query!("SELECT points FROM note_index_state WHERE note_id = $1", [
                 Ecto.UUID.dump!(note.id)
               ])
    end
  end

  describe "writes" do
    test "the fingerprint clear and the re-key leave chunks alone", %{note: note} do
      chunk!(note, %{context_hmac: "old"})
      point!(note, %{context_hmac: "old"})
      point!(note, %{position: 1, context_hmac: "gone"})

      Repo.with_tenant!(note.user_id, fn ->
        :ok = ChunkRows.rekey_fingerprints!(note.id, ["old"], ["new"])
        assert ChunkRows.clear_fingerprints!({:notes, [note.id]}) == 1
      end)

      assert [%{context_hmac: "old"}] = chunk_rows(note)

      assert Repo.all(
               from(p in ChunkPoint,
                 where: p.note_id == ^note.id,
                 select: p.context_hmac
               ),
               skip_tenant_check: true
             ) == [nil, nil]
    end

    test "retire! deletes a note's chunks rows while the copy is open",
         %{user: u, vault: v, note: note} do
      chunk!(note, %{})
      chunk!(note, %{position: 1})
      other = insert(:note, user: u, vault: v)
      chunk!(other, %{})

      retire!(note)

      assert chunk_rows(note) == []
      assert [_] = chunk_rows(other)
    end

    test "retire! writes nothing once the copy's ledger is done", %{note: note} do
      chunk!(note, %{})
      done!(@ledger)

      {_, queries} = Engram.QueryRecorder.record(fn -> retire!(note) end)

      assert [_] = chunk_rows(note)
      assert Enum.filter(queries, &(&1.sql =~ ~r/\bchunks\b/)) == []
    end

    test "release 0.107.0's write-stop latch counts as copied", %{note: note} do
      chunk!(note, %{})
      done!(@latch)

      assert ChunkRows.copied?()
      retire!(note)
      assert [_] = chunk_rows(note)
    end

    test "chunks_write_stop is no longer a flag key" do
      assert :error = Overrides.flag_key("chunks_write_stop")
    end
  end

  describe "copied? cache" do
    # Until the ledger closes (on a self-host whose copy is still running),
    # `copied?/0` must not cost a ledger query per index pass.
    test "a not-done answer is cached, and forget drops it" do
      refute ChunkRows.copied?()

      {_, queries} =
        Engram.QueryRecorder.record(fn -> for _ <- 1..5, do: refute(ChunkRows.copied?()) end)

      assert Enum.filter(queries, &(&1.sql =~ "data_migrations")) == []

      :ok = DataMigrations.mark_done(@ledger, 1)
      refute ChunkRows.copied?()

      :ok = DataMigrations.forget(@ledger, 1)
      assert ChunkRows.copied?()
    end
  end

  test "the reads release is release 0.107.0" do
    assert ChunkRows.reads_release() == "release-v0.107.0"
  end
end

defmodule Engram.Indexing.ChunkReadsSwitchTest do
  @moduledoc """
  Step 2 of retiring `chunks`: once the `chunk_points_backfill` ledger is
  done every reader reads `chunk_points`; before, `chunks` as in 0.105.
  `chunks` stops being written only when the rollback floor, the ledger and
  the `chunks_write_stop` kill switch all allow it. While both tables are
  written, the reuse read counts a twin that disagrees.

  The fixtures make the two tables DISAGREE on purpose (a different point
  id, span or fingerprint), so each assertion shows which table answered.

  `async: false`: the ledger's done answer is a node-wide cache
  (`DataMigrations.done?/2`), dropped on exit.
  """
  use Engram.DataCase, async: false

  import Engram.RlsCase, only: [as_prod_role: 1]
  import ExUnit.CaptureLog

  alias Engram.DataMigrations
  alias Engram.Indexing
  alias Engram.Indexing.ChunkRows
  alias Engram.Notes
  alias Engram.Notes.{Chunk, ChunkPoint}
  alias Engram.ServiceConfig
  alias Engram.ServiceConfig.Overrides
  alias Engram.Vector.PointIds

  @ledger "chunk_points_backfill"

  setup do
    {:ok, user} = Engram.Crypto.ensure_user_dek(insert(:user))
    vault = insert(:vault, user: user)
    note = insert(:note, user: user, vault: vault)
    on_exit(fn -> DataMigrations.forget(@ledger, 1) end)
    %{user: user, vault: vault, note: note}
  end

  # The ledger closes, and this node drops its cached "not done" (as the
  # runner's node would within the gate's TTL).
  defp done! do
    :ok = DataMigrations.mark_done(@ledger, 1)
    :ok = ChunkRows.forget_points()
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

  # The two tables name different points for the same note.
  defp diverged!(note) do
    c = chunk!(note, %{})
    p = point!(note, %{})
    {c.qdrant_point_id, p.point_id}
  end

  defp chunk_rows(note),
    do: Repo.all(from(c in Chunk, where: c.note_id == ^note.id), skip_tenant_check: true)

  defp row(note, position, point_id),
    do: %{
      note_id: note.id,
      user_id: note.user_id,
      vault_id: note.vault_id,
      position: position,
      char_start: 0,
      char_end: 5,
      token_count: 3,
      qdrant_point_id: point_id,
      context_hmac: "new",
      member_hmacs: nil
    }

  defp write!(note, rows),
    do: Repo.with_tenant!(note.user_id, fn -> ChunkRows.write!(note.id, rows, 100) end)

  describe "readers" do
    test "read chunk_points once the backfill ledger is done", %{user: u, note: note} do
      {_chunk_point, point} = diverged!(note)
      done!()

      assert Indexing.point_ids_for_note(note) == [point]
      assert Notes.note_ids_by_qdrant_points(u, [point]) == %{point => note.id}
      assert PointIds.known([point]) == MapSet.new([point])
      assert Indexing.point_count(u.id, exact: true) == 1
    end

    test "read chunks while the ledger is not done", %{user: u, note: note} do
      {chunk_point, point} = diverged!(note)

      assert Indexing.point_ids_for_note(note) == [chunk_point]
      assert Notes.note_ids_by_qdrant_points(u, [chunk_point]) == %{chunk_point => note.id}
      assert Notes.note_ids_by_qdrant_points(u, [point]) == %{}
      assert PointIds.known([point]) == MapSet.new()
    end

    test "the reuse read returns chunk_points rows with their member fingerprints",
         %{note: note} do
      done!()
      hexes = ["00112233445566aa", "ffeeddccbbaa9988"]
      fps = Enum.map_join(hexes, &Base.decode16!(&1, case: :lower))
      p = point!(note, %{context_hmac: "x", token_count: 7, member_fps: fps})

      assert [row] = Repo.with_tenant!(note.user_id, fn -> ChunkRows.note_rows(note.id) end)
      assert row.point_id == p.point_id
      assert {row.context_hmac, row.token_count, row.member_hmacs} == {"x", 7, hexes}
    end

    # `slice_sum` gates the legacy candidate (`Indexing.legacy_possible?/4`):
    # from the point row itself, or joined onto the `chunks` row by point id.
    test "the reuse read carries each point's slice_sum from either table", %{note: note} do
      sum = 123_456_789
      p = point!(note, %{slice_sum: sum})
      bare = point!(note, %{position: 1})
      chunk!(note, %{qdrant_point_id: p.point_id})
      chunk!(note, %{position: 1, qdrant_point_id: bare.point_id})
      chunk!(note, %{position: 2})

      sums = fn ->
        Repo.with_tenant!(note.user_id, fn -> ChunkRows.note_rows(note.id) end)
        |> Map.new(&{&1.position, &1.slice_sum})
      end

      assert sums.() == %{0 => sum, 1 => nil, 2 => nil}
      done!()
      assert sums.() == %{0 => sum, 1 => nil}
    end

    test "the counters count chunk_points once the ledger is done", %{note: note} do
      chunk!(note, %{})
      point!(note, %{})
      point!(note, %{position: 1})
      done!()

      Repo.with_tenant!(note.user_id, fn -> ChunkRows.recount!([note.id]) end)

      assert %{rows: [[2]]} =
               Repo.query!("SELECT points FROM note_index_state WHERE note_id = $1", [
                 Ecto.UUID.dump!(note.id)
               ])
    end
  end

  describe "write stop" do
    test "chunks stop being written once the floor and the ledger allow", %{note: note} do
      chunk!(note, %{position: 0})
      done!()

      write!(note, [row(note, 0, Ecto.UUID.generate())])

      # Not written, and the note's old row is gone: chunks never keeps a
      # row its chunk_points twin moved away from.
      assert chunk_rows(note) == []
    end

    # A `ChunkPoints.version/0` bump or an operator `reopen/2` clears the
    # ledger's `completed_at` (one row per name). Once a write has stopped,
    # `chunks` lacks rows, so readers must not go back to it.
    test "readers stay on chunk_points after a stop, even when the ledger reopens",
         %{user: u, note: note} do
      done!()
      id = Ecto.UUID.generate()
      write!(note, [row(note, 0, id)])

      Repo.insert!(%ChunkPoint{point_id: id, note_id: note.id, user_id: u.id, position: 0},
        skip_tenant_check: true
      )

      assert chunk_rows(note) == []

      _ = DataMigrations.note_open(@ledger, 2)
      :ok = DataMigrations.forget(@ledger, 1)

      assert ChunkRows.points?()
      refute ChunkRows.write_chunks?()
      assert Indexing.point_ids_for_note(note) == [id]
    end

    test "a reopen before any stop sends readers back to chunks" do
      done!()
      assert ChunkRows.points?()

      _ = DataMigrations.note_open(@ledger, 2)
      :ok = DataMigrations.forget(@ledger, 1)

      refute ChunkRows.points?()
    end

    test "chunks are written while the ledger is not done", %{note: note} do
      id = Ecto.UUID.generate()
      write!(note, [row(note, 0, id)])
      assert [%{qdrant_point_id: ^id}] = chunk_rows(note)
      assert ChunkRows.write_chunks?(:assume)
    end

    # The floor raise (#2821) put the rollback floor at release-v0.107.1,
    # above the reads release: the floor leg holds on the real floor.
    test "chunks stop once the rollback floor reaches the reads release" do
      done!()
      assert ChunkRows.floors?(:enforce)
      refute ChunkRows.write_chunks?(:enforce)
      refute ChunkRows.write_chunks?(:assume)
    end

    test "the chunks_write_stop kill switch keeps chunks written", %{note: note} do
      done!()
      :ok = ServiceConfig.put_override(:chunks_write_stop, false)
      id = Ecto.UUID.generate()

      write!(note, [row(note, 0, id)])

      assert [%{qdrant_point_id: ^id}] = chunk_rows(note)
    end

    test "chunks_write_stop is a flags-only flag key" do
      assert {:ok, :chunks_write_stop} = Overrides.flag_key("chunks_write_stop")
      assert :chunks_write_stop in Overrides.flags_only()
      assert :ok = Overrides.validate(:chunks_write_stop, false)
    end

    test "the rollback floor reaches the reads release" do
      assert ChunkRows.reads_release() =~ ~r/\Arelease-v\d+\.\d+\.\d+\z/
      assert Engram.Release.Floor.at_least?(ChunkRows.reads_release())
    end
  end

  describe "read gate cache" do
    # Until the ledger closes (permanently on a self-host whose backfill flag
    # is off), `points?/0` must not cost a ledger query per call.
    test "a not-done answer is cached, and forget drops it" do
      refute ChunkRows.points?()

      {_, queries} =
        Engram.QueryRecorder.record(fn -> for _ <- 1..5, do: refute(ChunkRows.points?()) end)

      assert Enum.filter(queries, &(&1.sql =~ "data_migrations")) == []

      :ok = DataMigrations.mark_done(@ledger, 1)
      # Stale for the TTL: the safe direction, both tables are still whole.
      refute ChunkRows.points?()

      :ok = DataMigrations.forget(@ledger, 1)
      assert ChunkRows.points?()
    end
  end

  describe "agreement check" do
    setup do
      ref = make_ref()
      me = self()

      :telemetry.attach(
        "twin-mismatch-#{inspect(ref)}",
        [:engram, :chunks, :twin_mismatch],
        fn _e, m, meta, _ -> send(me, {:mismatch, m, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach("twin-mismatch-#{inspect(ref)}") end)
      # Both tables still written: the window the check covers.
      :ok = ServiceConfig.put_override(:chunks_write_stop, false)
      done!()
    end

    defp read(note), do: Repo.with_tenant!(note.user_id, fn -> ChunkRows.note_rows(note.id) end)

    test "a twin that differs on span and fingerprint is counted, the answer unchanged",
         %{note: note} do
      c = chunk!(note, %{char_end: 10, context_hmac: "a"})
      point!(note, %{point_id: c.qdrant_point_id, char_end: 12, context_hmac: "b"})

      log = capture_log(fn -> assert [%{char_end: 12, context_hmac: "b"}] = read(note) end)

      assert_received {:mismatch, %{count: 1}, %{fields: "span,context_hmac"}}
      assert log =~ "chunks twin mismatch rows=1 fields=span,context_hmac"
    end

    test "a row in one table only is counted as missing", %{note: note} do
      diverged!(note)
      _ = read(note)
      assert_received {:mismatch, %{count: 2}, %{fields: "missing"}}
    end

    # The probe runs inside the reuse read's tenant transaction. A Postgres
    # error there (here: no SELECT on `chunks`; in prod a statement or lock
    # timeout) must not abort that transaction, or the index pass fails.
    test "a probe that fails in Postgres leaves the transaction usable", %{note: note} do
      c = chunk!(note, %{})
      point!(note, %{point_id: c.qdrant_point_id})
      Repo.query!("REVOKE SELECT ON chunks FROM engram_app")

      outcome =
        as_prod_role(fn ->
          Repo.with_tenant!(note.user_id, fn ->
            rows = ChunkRows.note_rows(note.id)
            {length(rows), Repo.query!("SELECT 1").rows}
          end)
        end)

      assert {:returned, {1, [[1]]}} = outcome
    end

    test "agreeing twins count nothing", %{note: note} do
      c = chunk!(note, %{})
      point!(note, %{point_id: c.qdrant_point_id})
      _ = read(note)
      refute_received {:mismatch, _, _}
    end

    test "no check once chunks writes stopped", %{note: note} do
      :ok = ServiceConfig.put_override(:chunks_write_stop, true)
      diverged!(note)
      _ = read(note)
      refute_received {:mismatch, _, _}
    end
  end
end

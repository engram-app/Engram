defmodule Engram.DataMigrations.ChunkPointsTest do
  # The `chunks` to `chunk_points` copy, as step 3 of retiring `chunks` runs it (missing
  # twins of live notes only, no fingerprint). The per-user
  # path runs here; the fleet maintenance-pool path of the same pass runs in
  # `MaintenancePoolRegistryTest`, which takes every registered migration.
  use Engram.DataCase, async: false

  alias Engram.Backfill.IdWindows
  alias Engram.DataMigrations.ChunkPoints
  alias Engram.Notes.{Chunk, ChunkPoint}
  alias Engram.ServiceConfig
  alias Engram.Workers.DataMigrationsRunner

  setup do
    IdWindows.reset_walk(ChunkPoints.name())
    {:ok, user} = Engram.Crypto.ensure_user_dek(insert(:user))
    vault = insert(:vault, user: user)
    note = insert(:note, user: user, vault: vault)
    %{user: user, vault: vault, note: note}
  end

  defp chunk!(note, position, attrs \\ []) do
    Repo.insert!(
      struct!(
        %Chunk{
          note_id: note.id,
          user_id: note.user_id,
          vault_id: note.vault_id,
          position: position,
          char_start: position * 10,
          char_end: position * 10 + 9,
          token_count: 7 + position,
          qdrant_point_id: Ecto.UUID.generate(),
          context_hmac: "hmac-#{position}"
        },
        attrs
      ),
      skip_tenant_check: true
    )
  end

  defp point!(chunk, attrs) do
    Repo.insert!(
      struct!(
        %ChunkPoint{
          point_id: chunk.qdrant_point_id,
          note_id: chunk.note_id,
          user_id: chunk.user_id,
          position: chunk.position,
          char_start: chunk.char_start,
          char_end: chunk.char_end,
          slice_sum: 42
        },
        attrs
      ),
      skip_tenant_check: true
    )
  end

  defp points(note) do
    from(p in ChunkPoint, where: p.note_id == ^note.id, order_by: p.position)
    |> Repo.all(skip_tenant_check: true)
  end

  defp snapshot(note), do: Enum.map(points(note), &Map.from_struct/1)

  test "inserts the missing rows from chunks, slice_sum, display_ct and context_hmac NULL",
       %{note: note} do
    c0 = chunk!(note, 0)
    c1 = chunk!(note, 1, member_hmacs: ["0123456789abcdef", "FEDCBA9876543210"])
    assert points(note) == []

    assert {:more, rows: 2} = ChunkPoints.run_pass()

    assert [p0, p1] = points(note)

    for {p, c} <- [{p0, c0}, {p1, c1}] do
      assert p.point_id == c.qdrant_point_id
      assert p.user_id == c.user_id
      assert {p.position, p.char_start, p.char_end} == {c.position, c.char_start, c.char_end}
      assert p.token_count == c.token_count
      # Never copied: a `chunks` fingerprint may be one a clear removed on
      # `chunk_points`, and a stale one would reuse a vector for changed text.
      assert is_nil(p.context_hmac)
      # Search reads a NULL checksum as "no derived text" and falls back to
      # the payload, exactly as for the missing row.
      assert is_nil(p.slice_sum)
      assert is_nil(p.display_ct)
    end

    assert is_nil(p0.member_fps)

    assert p1.member_fps ==
             Base.decode16!("0123456789abcdef", case: :mixed) <>
               Base.decode16!("FEDCBA9876543210")
  end

  test "never touches a twin that exists, even one that disagrees", %{note: note} do
    c0 = chunk!(note, 0)
    point!(c0, token_count: 1, context_hmac: nil, display_ct: <<1, 2>>)
    before = snapshot(note)

    assert :done = ChunkPoints.run_pass()
    assert snapshot(note) == before
  end

  test "skips the rows of a trashed note", %{note: note} do
    chunk!(note, 0)

    Repo.update_all(
      from(n in Engram.Notes.Note, where: n.id == ^note.id),
      [set: [deleted_at: DateTime.utc_now()]],
      skip_tenant_check: true
    )

    assert :done = ChunkPoints.run_pass()
    assert points(note) == []
  end

  test "recounts the notes it copies into", %{note: note} do
    chunk!(note, 0)
    chunk!(note, 1)

    Repo.query!("UPDATE note_index_state SET points = 0 WHERE note_id = $1", [
      Ecto.UUID.dump!(note.id)
    ])

    assert {:more, rows: 2} = ChunkPoints.run_pass()

    assert %{rows: [[2]]} =
             Repo.query!("SELECT points FROM note_index_state WHERE note_id = $1", [
               Ecto.UUID.dump!(note.id)
             ])
  end

  test "idempotent: a second pass finds nothing and changes nothing", %{note: note} do
    c0 = chunk!(note, 0)
    point!(c0, [])
    chunk!(note, 1)

    assert {:more, rows: 1} = ChunkPoints.run_pass()
    before = snapshot(note)

    assert :done = ChunkPoints.run_pass()
    assert snapshot(note) == before
  end

  # A stale `chunk_points` row (no `chunks` twin) at the same position would
  # collide on `(note_id, position)`. Not this migration's work: it is left
  # as is and does not hold the ledger open.
  test "a position held by a stale chunk_points row is not work", %{note: note} do
    c0 = chunk!(note, 0)

    stale =
      Repo.insert!(
        %ChunkPoint{
          point_id: Ecto.UUID.generate(),
          note_id: note.id,
          user_id: note.user_id,
          position: 0
        },
        skip_tenant_check: true
      )

    assert :done = ChunkPoints.run_pass()
    assert [p] = points(note)
    assert p.point_id == stale.point_id
    refute p.point_id == c0.qdrant_point_id
  end

  test "ships on; switched off the runner runs no pass", %{note: note} do
    chunk!(note, 0)
    assert ChunkPoints.enabled?()

    ServiceConfig.put_override(:chunk_points_backfill, false)
    refute ChunkPoints.enabled?()
    assert :skipped = DataMigrationsRunner.run(ChunkPoints)
    assert points(note) == []

    ServiceConfig.put_override(:chunk_points_backfill, true)
    assert :more = DataMigrationsRunner.run(ChunkPoints)
    assert [_] = points(note)
  end

  test "off by itself once 0.107.0's write-stop latch is set" do
    :ok = Engram.DataMigrations.mark_done("chunks_write_stopped", 1)
    on_exit(fn -> Engram.DataMigrations.forget("chunks_write_stopped", 1) end)

    refute ChunkPoints.enabled?()
  end
end

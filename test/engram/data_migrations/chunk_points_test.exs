defmodule Engram.DataMigrations.ChunkPointsTest do
  # Step 1 of retiring `chunks`: the `chunk_points` backfill. The per-user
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

  test "inserts the missing rows from chunks, slice_sum and display_ct NULL", %{note: note} do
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
      assert p.context_hmac == c.context_hmac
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

  test "fixes a twin's context_hmac and token_count, keeps its other columns", %{note: note} do
    c0 = chunk!(note, 0)
    point!(c0, token_count: 1, context_hmac: nil, display_ct: <<1, 2>>)
    c1 = chunk!(note, 1, context_hmac: nil)
    point!(c1, token_count: c1.token_count, context_hmac: "stale")

    assert {:more, rows: 2} = ChunkPoints.run_pass()

    assert [p0, p1] = points(note)
    assert {p0.context_hmac, p0.token_count} == {c0.context_hmac, c0.token_count}
    assert {p0.slice_sum, p0.display_ct} == {42, <<1, 2>>}
    assert {p1.context_hmac, p1.token_count} == {nil, c1.token_count}
  end

  test "idempotent: a second pass finds nothing and changes nothing", %{note: note} do
    c0 = chunk!(note, 0)
    point!(c0, token_count: c0.token_count, context_hmac: c0.context_hmac)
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

  test "ships off; switched off the runner runs no pass", %{note: note} do
    chunk!(note, 0)

    refute ChunkPoints.enabled?()
    assert :skipped = DataMigrationsRunner.run(ChunkPoints)
    assert points(note) == []

    ServiceConfig.put_override(:chunk_points_backfill, true)
    assert ChunkPoints.enabled?()
    assert :more = DataMigrationsRunner.run(ChunkPoints)
    assert [_] = points(note)
  end
end

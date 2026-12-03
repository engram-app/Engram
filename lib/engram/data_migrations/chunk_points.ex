defmodule Engram.DataMigrations.ChunkPoints do
  @moduledoc """
  Step 1 of retiring `chunks` (workspace prod-db-storage-audit-2026-11-29,
  Item 3): every `chunks` row gets a `chunk_points` twin (same point id and
  note) that agrees with it on `context_hmac` and `token_count`, so a later
  release can switch the readers to `chunk_points` alone.

    * Missing twin (a note not re-indexed since `chunk_points` shipped,
      2026-10-21): inserted from the `chunks` row, `slice_sum` and
      `display_ct` NULL, `member_fps` from `member_hmacs`.
    * Twin that disagrees (every row written before
      `chunk_points.context_hmac` existed, or by the previous release during
      a rolling deploy): `context_hmac` and `token_count` copied.

  Walk: `IdWindows.heal_pass/4` over `chunks` by primary key, 200-id
  windows, one fleet walk on the maintenance pool on SaaS, per tenant on
  self-host; at most `@max_fixed` rows a pass (hourly). A window first
  reads which of its rows need work (no lock), then locks only their notes
  (`ChunkRows.lock_notes!/2`, `SKIP LOCKED`: an index pass holds its note
  across its `chunks` and `chunk_points` writes, so an insert here can never
  collide with its wholesale rewrite) and their `chunks` rows (`FOR NO KEY
  UPDATE SKIP LOCKED`: the fingerprint clears lock no note, so without this
  a copy could land after a clear and resurrect a cleared marker). The
  writes read the locked rows' committed values. A row it skipped keeps the
  walk dirty (`left`), so `:done` is one clean walk. Idempotent: a fixed row
  no longer matches the work predicate.

  Not work: a `chunks` row whose position is already held on `chunk_points`
  by another point (a stale row, see below), or whose point id is held by
  another note. Inserting would violate a unique index; both stay for the
  reader switch to settle.

  ## Readers that count rows or read presence (checked before inserting)

    * Search (`Notes.search_hits_by_qdrant_points/2`): `chunks` is the
      existence check and `chunk_points` is LEFT JOINed. An inserted row has
      `slice_sum` and `display_ct` NULL, which `slices?/2` and `hits_dek/2`
      read exactly as the missing row: no derived text, payload fallback.
    * `Notes.derived_chunks/3` and the DEK rotation's `derived_display/3`
      count a note's `chunk_points` rows to pick its merge
      (`Indexing.display_chunks/3`). Both run only for notes with a row
      that has a `slice_sum`. A note with NO rows gains only NULL-checksum
      rows, so it never reaches either. A note with SOME rows (possible only
      if `chunk_points` writes were switched off and on again around a
      reuse pass; every pass since the v5 switch removal rewrites a note's
      rows wholesale) moves its count up to its `chunks` count, which is the
      count `Indexing.resparse_note/2` matches its points with: the merge
      then agrees with the points'. Stale extra rows (no `chunks` twin) are
      not touched and still count.
    * The rotation's `sweep_slice_sums/3` reads only rows with a
      `slice_sum`, `sweep_chunk_texts/3` (`IdWindows`) only rows with a
      `display_ct`: inserted rows are invisible to both.
    * Resparse (`stored_rows/1`) LEFT JOINs `chunk_points` for `slice_sum`:
      NULL either way.
    * `note_index_state` counters are triggers on `chunks`, not here.

  ## Rolling deploy

  The previous release's `ChunkPoint` schema does not list `context_hmac`
  and reads none of these rows differently (above), so it keeps working.
  Its writers do not dual-write: its index pass leaves `context_hmac` NULL
  and its clears leave a stale copy. Hence the switch ships OFF
  (`chunk_points_backfill`) and is turned on once no node of that release
  is left; a rollback to it after the ledger closed needs a `version/0` bump
  before the reader switch trusts the copy.
  """
  @behaviour Engram.DataMigration

  import Ecto.Query

  alias Engram.Backfill.IdWindows
  alias Engram.Indexing.ChunkRows
  alias Engram.Notes.{Chunk, ChunkPoint}

  @batch 200
  # ponytail: ~1.7M prod twins need their fingerprint copied, so ~34 hourly
  # passes. Each is one non-HOT update (fillfactor 100), a few KB of WAL;
  # projected ~0.2 GB/h, measure on staging (docs/context/backfill-wal-projection.md)
  # and add a `_max_fixed` override if it needs tuning.
  @max_fixed 50_000

  @impl true
  def name, do: "chunk_points_backfill"

  @impl true
  def version, do: 1

  @doc "Kill switch: the `chunk_points_backfill` service override (default OFF)."
  @impl true
  def enabled?, do: Engram.ServiceConfig.get(:chunk_points_backfill, false) == true

  @impl true
  def run_pass, do: run_pass([])

  @doc false
  def run_pass(opts) do
    IdWindows.heal_pass(name(), Chunk, &heal_window/2,
      batch_size: Keyword.get(opts, :batch, @batch),
      max_fixed: Keyword.get(opts, :max_fixed, @max_fixed)
    )
  end

  @doc false
  # In the window's transaction (tenant or maintenance pool). `{fixed, left?}`.
  def heal_window(ids, %{repo: repo}) do
    case repo.all(from([c] in work(ids), select: {c.id, c.note_id})) do
      [] ->
        {0, false}

      rows ->
        notes =
          ChunkRows.lock_notes!(rows |> Enum.map(&elem(&1, 1)) |> Enum.uniq(),
            skip_locked: true,
            repo: repo
          )

        locked =
          repo.all(
            from(c in Chunk,
              where: c.id in ^Enum.map(rows, &elem(&1, 0)) and c.note_id in ^notes,
              order_by: c.id,
              lock: "FOR NO KEY UPDATE SKIP LOCKED",
              select: c.id
            )
          )

        fixed = insert_missing(repo, locked) + copy_twins(repo, locked)
        {fixed, repo.exists?(work(ids))}
    end
  end

  # The window's `chunks` rows whose twin is missing or disagrees.
  defp work(ids) do
    from(c in Chunk,
      as: :c,
      left_join: p in ChunkPoint,
      on: p.point_id == c.qdrant_point_id,
      where: c.id in ^ids and not is_nil(c.qdrant_point_id),
      where:
        (is_nil(p.point_id) and
           not exists(
             from(q in ChunkPoint,
               where: q.note_id == parent_as(:c).note_id and q.position == parent_as(:c).position
             )
           )) or
          (p.note_id == c.note_id and
             fragment(
               "(?, ?) IS DISTINCT FROM (?, ?)",
               p.context_hmac,
               p.token_count,
               c.context_hmac,
               c.token_count
             ))
    )
  end

  defp insert_missing(_repo, []), do: 0

  defp insert_missing(repo, ids) do
    source =
      from(c in Chunk,
        as: :c,
        where:
          c.id in ^ids and
            not exists(from(q in ChunkPoint, where: q.point_id == parent_as(:c).qdrant_point_id)),
        select: %{
          point_id: c.qdrant_point_id,
          note_id: c.note_id,
          user_id: c.user_id,
          char_start: c.char_start,
          char_end: c.char_end,
          token_count: c.token_count,
          position: c.position,
          member_fps: fragment("decode(array_to_string(?, ''), 'hex')", c.member_hmacs),
          context_hmac: c.context_hmac
        }
      )

    {n, _} = repo.insert_all(ChunkPoint, source, on_conflict: :nothing)
    n
  end

  defp copy_twins(_repo, []), do: 0

  defp copy_twins(repo, ids) do
    {n, _} =
      from(p in ChunkPoint,
        join: c in Chunk,
        on: c.qdrant_point_id == p.point_id and c.note_id == p.note_id,
        where:
          c.id in ^ids and
            fragment(
              "(?, ?) IS DISTINCT FROM (?, ?)",
              p.context_hmac,
              p.token_count,
              c.context_hmac,
              c.token_count
            ),
        update: [set: [context_hmac: c.context_hmac, token_count: c.token_count]]
      )
      |> repo.update_all([])

    n
  end
end

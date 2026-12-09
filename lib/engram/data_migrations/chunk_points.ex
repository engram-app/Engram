defmodule Engram.DataMigrations.ChunkPoints do
  @moduledoc """
  The `chunks` to `chunk_points` copy (workspace
  prod-db-storage-audit-2026-11-29, Item 3), as step 3 of retiring `chunks` runs it:
  every live note's `chunks` row with no `chunk_points` twin gets one, so
  `chunk_points` (the only table any reader reads since step 3) holds
  every point. SaaS closed this ledger in release 0.107.0; it is left for
  an install that ran the copy switch off (a self-host).

    * Inserted from the `chunks` row: `slice_sum` and `display_ct` NULL,
      `member_fps` from `member_hmacs`, and `context_hmac` NULL. The
      fingerprint is NOT copied: step 3 clears and re-keys fingerprints on
      `chunk_points` only, so a `chunks` value may be one a clear removed,
      and a stale fingerprint would let an index pass reuse a vector for
      changed text. A NULL reads as "changed": the next edit re-embeds.
    * A twin that exists is never touched (0.107.0 also copied fingerprints
      onto disagreeing twins, which is unsafe once `chunks` is not written).

  Walk: `IdWindows.heal_pass/4` over `chunks` by primary key, 200-id
  windows, one fleet walk on the maintenance pool on SaaS, per tenant on
  self-host; at most `@max_fixed` rows a pass (hourly). A window first
  reads which of its rows need work (no lock), then locks only their notes
  (`ChunkRows.lock_notes!/2`, `SKIP LOCKED`: an index pass holds its note
  across its `chunk_points` write and `ChunkRows.retire!/1`, which deletes
  the note's `chunks` rows while this copy is open, so a copy never lands
  for a note whose rows were just rewritten). A row it skipped keeps the
  walk dirty (`left`), so `:done` is one clean walk. Idempotent: a copied
  row no longer matches the work predicate.

  Not work: a row of a trashed note or a non-note row (its points are gone,
  and a strip no longer deletes its `chunks` rows), a row whose position is
  already held on `chunk_points` (a stale row), or whose point id is held
  by another note (a unique index).

  ## Readers of inserted rows

    * Search: the row is the existence check; `slice_sum` and `display_ct`
      NULL read as no derived text, the payload fallback.
    * `Notes.derived_chunks/3` and the DEK rotation's `derived_display/3`
      run only for notes with a row that has a `slice_sum`: never these.
    * `note_index_state` counters: `ChunkRows.recount!/2` runs for the
      window's notes after the insert.

  ## Switch

  `chunk_points_backfill`, default ON from step 3 (it was OFF while
  a release that did not dual-write could still be running; the rollback
  floor is past it now). Off by itself once `ChunkRows.copied?/0` is true
  (SaaS, or 0.107.0's write-stop latch).
  """
  @behaviour Engram.DataMigration

  import Ecto.Query

  alias Engram.Backfill.IdWindows
  alias Engram.Indexing.ChunkRows
  alias Engram.Notes.{Chunk, ChunkPoint, Note}

  @batch 200
  @max_fixed 50_000

  @impl true
  def name, do: "chunk_points_backfill"

  @impl true
  def version, do: 1

  @doc """
  Kill switch: the `chunk_points_backfill` service override (default ON),
  and never once every row is on `chunk_points` (`ChunkRows.copied?/0`).
  """
  @impl true
  def enabled?,
    do: Engram.ServiceConfig.get(:chunk_points_backfill, true) == true and not ChunkRows.copied?()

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

        locked = for {id, note} <- rows, note in notes, do: id
        fixed = insert_missing(repo, locked)
        _ = ChunkRows.recount!(notes, repo)
        {fixed, repo.exists?(work(ids))}
    end
  end

  # The window's `chunks` rows of live notes with no `chunk_points` twin by
  # point id or by position.
  defp work(ids) do
    from(c in Chunk,
      as: :c,
      join: n in Note,
      on: n.id == c.note_id and n.kind == "note" and is_nil(n.deleted_at),
      where: c.id in ^ids and not is_nil(c.qdrant_point_id),
      where:
        not exists(from(q in ChunkPoint, where: q.point_id == parent_as(:c).qdrant_point_id)),
      where:
        not exists(
          from(q in ChunkPoint,
            where: q.note_id == parent_as(:c).note_id and q.position == parent_as(:c).position
          )
        )
    )
  end

  defp insert_missing(_repo, []), do: 0

  defp insert_missing(repo, ids) do
    source =
      from([c] in work(ids),
        select: %{
          point_id: c.qdrant_point_id,
          note_id: c.note_id,
          user_id: c.user_id,
          char_start: c.char_start,
          char_end: c.char_end,
          token_count: c.token_count,
          position: c.position,
          # No `context_hmac`: NULL (see the moduledoc).
          member_fps: fragment("decode(array_to_string(?, ''), 'hex')", c.member_hmacs)
        }
      )

    {n, _} = repo.insert_all(ChunkPoint, source, on_conflict: :nothing)
    n
  end
end

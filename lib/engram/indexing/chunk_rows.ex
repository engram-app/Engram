defmodule Engram.Indexing.ChunkRows do
  @moduledoc """
  The note's chunk rows, on `chunk_points` (one row per vector point):
  reads (`note_rows/1`), the fingerprint clears and re-key, the counters
  (`recount!/2`) and the lock order every writer shares.

  ## Lock order

  Every writer of a note's chunk rows or counters locks the note's `notes`
  row first. `commit_index` locks it (`content_current!`), writes the
  `chunk_points` rows, recounts, and only then stamps (the stamps reach
  `note_index_state` through the notes trigger); `delete_note_index`, the
  resparse write and each `CleanupVault` batch lock it with `lock_notes!/2`;
  a note delete's FK cascade starts at the note; the `NoteIndexState`
  ledger locks notes (`skip_locked`), then reads rows and writes state; a
  plain notes UPDATE (the DEK rotation's reuse clear included) holds the
  note before the trigger takes state. After the note, rows and state may
  come in either order: the note lock already queues every other writer of
  that note, so no cycle exists.

  Its own module so its raw statement (the recount, a shape `update_all`
  cannot express) is the only raw SQL here, as `Notes.BulkRename` does for
  notes.

  ## Retiring `chunks` (step 3, the code removal)

  `chunks` is neither read nor written by any request path: `chunk_points`
  is the only table of chunk rows. Release 0.107.0 (step 2) switched the
  readers once the `chunk_points_backfill` copy was done or the write-stop
  latch was set, and coded the `chunks` write stop behind the rollback
  floor; 0.108.0, built with the floor at 0.107.1, stopped the writes on
  SaaS and set the latch. This release needs the floor at
  `reads_release/0` (`floor_test.exs`), so no rollback lands on a release
  that still reads a `chunks` table nobody writes.

  One install-only path remains, for an install whose copy has not
  finished (a self-host mid-copy, or one with the copy switched off; SaaS
  has it done): `copied?/0` is false there, and `retire!/1` deletes a
  re-indexed, de-indexed or stripped note's `chunks` rows, so the copy
  (`Engram.DataMigrations.ChunkPoints`) never brings back a row the note no
  longer has. The table itself is dropped by a later release, once the
  floor is at this one (`docs/superpowers/plans/2026-12-05-drop-chunks-table.md`).
  """

  import Ecto.Query

  alias Engram.DataMigrations
  alias Engram.Notes.{Chunk, ChunkPoint, Note}
  alias Engram.Repo

  # The first release that never reads `chunks` and never needs it written
  # (release 0.107.0 once the latch below is set): the rollback floor this
  # release needs.
  @reads_release "release-v0.107.0"

  # The copy's ledger at version 1, and release 0.107.0's latch (set by the
  # first `chunks` write stop, never reopened). Either done means every
  # chunk row lives on `chunk_points`.
  @ledger "chunk_points_backfill"
  @ledger_version 1
  @stopped "chunks_write_stopped"

  @doc "The release the rollback floor must reach before this one ships (see the moduledoc)."
  @spec reads_release() :: String.t()
  def reads_release, do: @reads_release

  @doc """
  Whether every chunk row already lives on `chunk_points`: the copy's
  ledger is done, or release 0.107.0 latched its `chunks` write stop. True
  on SaaS. `true` is cached per node for good (`DataMigrations.done?/2`);
  `false` for the `:chunk_reads_gate` TTL (a minute), so an install whose
  copy is open pays no ledger query per index pass.
  """
  @spec copied?() :: boolean()
  def copied? do
    DataMigrations.cached_done?(@ledger, @ledger_version) or
      DataMigrations.cached_done?(@stopped, 1) or
      Engram.Cache.fetch(:chunk_reads_gate, :points, &load_copied/0)
  end

  # Only `false` is stored: `true` lives in `done?/2`'s persistent_term.
  defp load_copied do
    if DataMigrations.done?(@ledger, @ledger_version) or DataMigrations.done?(@stopped, 1),
      do: Engram.Cache.no_store(true),
      else: false
  end

  @doc "Drops this node's cached `copied?/0` answer (`DataMigrations.forget/2`, a reopen)."
  @spec forget_copied() :: :ok
  def forget_copied, do: Engram.Cache.evict_local(:chunk_reads_gate, :points)

  @doc """
  Deletes the notes' `chunks` rows while the copy is open (`copied?/0`
  false), else nothing: the notes were just re-indexed, de-indexed or
  stripped, so their `chunks` rows no longer describe them. In the
  caller's tenant transaction, after its `lock_notes!/2` (or
  `commit_index`'s note lock).
  """
  @spec retire!([Ecto.UUID.t()]) :: :ok
  def retire!([]), do: :ok

  def retire!(note_ids) when is_list(note_ids) do
    if copied?() do
      :ok
    else
      {_, _} = Repo.delete_all(from(c in Chunk, where: c.note_id in ^note_ids))
      :ok
    end
  end

  @doc """
  `note_id`'s `chunk_points` rows, as maps of `point_id`, `position`,
  `char_start`, `char_end`, `token_count`, `context_hmac`, `member_hmacs`
  (`member_fps` read back as 16-hex prefixes) and `slice_sum` (nil when
  the point has no checksum). In the caller's tenant.
  """
  @spec note_rows(Ecto.UUID.t()) :: [map()]
  def note_rows(note_id) do
    from(p in ChunkPoint,
      where: p.note_id == ^note_id,
      select: %{
        point_id: p.point_id,
        position: p.position,
        char_start: p.char_start,
        char_end: p.char_end,
        token_count: p.token_count,
        context_hmac: p.context_hmac,
        member_hmacs: p.member_fps,
        slice_sum: p.slice_sum
      }
    )
    |> Repo.all()
    |> Enum.map(&%{&1 | member_hmacs: member_hexes(&1.member_hmacs)})
  end

  # `chunk_points.member_fps`: 8-byte prefixes concatenated, read back as
  # 16 lowercase hex chars each (`Engram.Native.hmac_hex_many/3`'s form).
  defp member_hexes(nil), do: nil
  defp member_hexes(fps), do: for(<<fp::binary-8 <- fps>>, do: Base.encode16(fp, case: :lower))

  @doc """
  The outer note's `chunk_points` rows, counted by `(note_id, position)`:
  one `%{n: count}` row per note bound as `binding` (`parent_as/1`), for a
  LATERAL join. The one per-note row count over a query's notes.
  """
  @spec note_count(atom()) :: Ecto.Query.t()
  def note_count(binding),
    do: from(p in ChunkPoint, where: p.note_id == parent_as(^binding).id, select: %{n: count()})

  @doc """
  Clears the chunk-reuse fingerprints (`context_hmac`) of `{:notes, ids}` or
  of every note of `{:user, user_id}` on `chunk_points`, in the caller's
  transaction and tenant (or the maintenance pool via `repo`). The one
  clear every caller shares. Returns the rows cleared.
  """
  @spec clear_fingerprints!({:notes, [Ecto.UUID.t()]} | {:user, Ecto.UUID.t()}, module()) ::
          non_neg_integer()
  def clear_fingerprints!(scope, repo \\ Repo) do
    {n, _} =
      from(p in ChunkPoint, where: not is_nil(p.context_hmac))
      |> scoped(scope)
      |> repo.update_all(set: [context_hmac: nil])

    n
  end

  defp scoped(q, {:notes, ids}), do: where(q, [r], r.note_id in ^ids)

  # `chunk_points` has no `user_id` index: reach a user's rows through
  # their notes (`notes` is indexed on `user_id`, `chunk_points` on
  # `(note_id, position)`), not by a scan of every point.
  defp scoped(q, {:user, id}),
    do:
      where(
        q,
        [p],
        p.note_id in subquery(
          from(n in Note, where: n.user_id == ^id and n.kind == "note", select: n.id)
        )
      )

  @doc """
  Re-keys a note's fingerprints after a DEK rotation (`olds` -> `news`, in
  order): clears those under neither key (text edited since the last
  index), then maps each old one to its new twin. On `chunk_points`, in the
  caller's tenant transaction, after its `lock_notes!/2`.
  """
  @spec rekey_fingerprints!(Ecto.UUID.t(), [String.t()], [String.t()]) :: :ok
  def rekey_fingerprints!(note_id, olds, news) do
    {_, _} =
      from(r in ChunkPoint,
        where:
          r.note_id == ^note_id and not is_nil(r.context_hmac) and
            r.context_hmac not in ^olds and r.context_hmac not in ^news
      )
      |> Repo.update_all(set: [context_hmac: nil])

    {_, _} =
      from(r in ChunkPoint,
        join:
          m in fragment(
            "SELECT * FROM unnest(?::text[], ?::text[]) AS m(old, new)",
            ^olds,
            ^news
          ),
        on: r.context_hmac == m.old,
        where: r.note_id == ^note_id,
        update: [set: [context_hmac: m.new]]
      )
      |> Repo.update_all([])

    :ok
  end

  @doc """
  Sets each note's `points`, `len_rows`, `len_sum` on `note_index_state` to
  what its `chunk_points` rows hold now (run it after the write): one
  statement, the note's own rows by `(note_id, position)`, and a row that
  already agrees is not rewritten. Inside a chunk writer's transaction (the
  caller's tenant, or the maintenance pool via `repo`). Counted, not
  adjusted, so it is exact whatever wrote the rows before; under
  `commit_index`'s note lock no other pass writes the note's rows between
  the write and the count.
  """
  @spec recount!([Ecto.UUID.t()], module()) :: non_neg_integer()
  def recount!(note_ids, repo \\ Repo)
  def recount!([], _repo), do: 0

  def recount!(note_ids, repo) do
    %{num_rows: n} =
      repo.query!(
        """
        UPDATE note_index_state s SET points = c.p, len_rows = c.lr, len_sum = c.ls
        FROM (SELECT x.id, count(ch.note_id)::int AS p, count(ch.token_count)::int AS lr,
                     coalesce(sum(ch.token_count), 0)::bigint AS ls
              FROM unnest($1::uuid[]) AS x(id)
              LEFT JOIN chunk_points ch ON ch.note_id = x.id
              GROUP BY x.id) c
        WHERE s.note_id = c.id AND (s.points, s.len_rows, s.len_sum) IS DISTINCT FROM (c.p, c.lr, c.ls)
        """,
        [Enum.map(note_ids, &Ecto.UUID.dump!/1)]
      )

    n
  end

  @doc """
  Locks the notes' `notes` rows (`FOR UPDATE`, in id order) before a chunk
  row write, the first lock of the order above. `skip_locked: true` (the
  ledger) returns only the ids it got and passes over any a writer holds.
  Inside the caller's transaction.
  """
  @spec lock_notes!([Ecto.UUID.t()], keyword()) :: :ok | [Ecto.UUID.t()]
  def lock_notes!(note_ids, opts \\ [])

  # Nothing to lock: no statement (the ledger asks once per id window).
  def lock_notes!([], opts), do: if(Keyword.get(opts, :skip_locked, false), do: [], else: :ok)

  def lock_notes!(note_ids, opts) do
    repo = Keyword.get(opts, :repo, Repo)
    skip = if Keyword.get(opts, :skip_locked, false), do: " SKIP LOCKED", else: ""

    %{rows: rows} =
      repo.query!(
        "SELECT id::text FROM notes WHERE id = ANY($1::uuid[]) ORDER BY id FOR UPDATE" <> skip,
        [Enum.map(note_ids, &Ecto.UUID.dump!/1)]
      )

    if skip == "", do: :ok, else: Enum.map(rows, &hd/1)
  end
end

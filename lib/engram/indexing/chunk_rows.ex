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

  ## Retiring `chunks`

  `chunk_points` is the only table of chunk rows. Release R4 (0.111.0)
  moved every reader and writer off the legacy `chunks` table; release R5
  drops it (`Engram.Release.ChunksContract`, which also finishes the copy
  on an install that never ran it).
  """

  import Ecto.Query

  alias Engram.Notes.{ChunkPoint, Note}
  alias Engram.Repo

  # `slice_sum` of a row whose keyword doc a bulk load made up from the note's
  # unmatched text (`mark_covered!/3`). Not NULL: search shows no text for a
  # row without a checksum, while one that differs from its chunk's still shows
  # the note's current chunk at that position. A real checksum is 0 once in
  # 2^32 rows; such a note only feeds its kept rows again on each pass.
  @covered_sum 0

  @doc "The `slice_sum` of a row marked by `mark_covered!/3`."
  @spec covered_sum() :: 0
  def covered_sum, do: @covered_sum

  @doc """
  Marks the rows of `note` (decrypted, as the bulk load read it) that got
  covering text, given as `{point_id, slice_sum}` as read, so the note's next
  index pass feeds the points it keeps again (`Indexing.keyword_docs/3`).

  Compare-and-set on the note's content and on each row's own checksum: a row
  an index pass wrote since the read keeps its new one, and the answer is then
  `:changed`: the covering text must not be fed, because that pass did not see
  the mark. A row already without a usable checksum is not written. One
  statement under the note's lock, by its `(note_id, position)` rows.
  """
  @spec mark_covered!(Ecto.UUID.t(), Note.t(), [{Ecto.UUID.t(), integer() | nil}]) ::
          :ok | :changed
  def mark_covered!(user_id, note, rows) do
    case Enum.reject(rows, fn {_id, sum} -> sum in [nil, @covered_sum] end) do
      [] ->
        :ok

      rows ->
        {ids, sums} = Enum.unzip(rows)
        ids = Enum.map(ids, &Ecto.UUID.dump!/1)

        Repo.with_tenant!(user_id, fn ->
          :ok = lock_notes!([note.id])

          {n, _} =
            from(p in ChunkPoint,
              join:
                v in fragment(
                  "SELECT * FROM unnest(?::uuid[], ?::int[]) AS v(id, sum)",
                  ^ids,
                  ^sums
                ),
              on: v.id == p.point_id and v.sum == p.slice_sum,
              join: n in Note,
              on: n.id == p.note_id,
              where:
                p.note_id == ^note.id and p.user_id == ^user_id and n.kind == "note" and
                  n.content_hash == ^note.content_hash and n.embed_hash == ^note.embed_hash
            )
            |> Repo.update_all(set: [slice_sum: @covered_sum])

          if n == length(rows), do: :ok, else: :changed
        end)
    end
  end

  @doc """
  Marks every row of `note_ids` as having no keyword doc of its own, with
  `mark_covered!/3`'s mark, so the next index pass feeds the points it keeps
  again. For a trashed note whose docs are deleted while its rows stay. In the
  caller's tenant transaction, which holds the notes' locks.
  """
  @spec mark_unfed!([Ecto.UUID.t()]) :: :ok
  def mark_unfed!(note_ids) do
    {_, _} =
      from(p in ChunkPoint, where: p.note_id in ^note_ids and p.slice_sum != @covered_sum)
      |> Repo.update_all(set: [slice_sum: @covered_sum])

    :ok
  end

  @doc """
  Marks the rows of `point_ids` as having no point (`no_point`) and returns the
  ids now marked, those marked before included. It leaves out a row whose note
  another writer holds, and one with no text checksum: search may still show
  that one's text from the point's payload.

  Commit it before the points are deleted: a marked row whose point is still
  there is harmless, a point deleted before its row says so reads as lost.
  Across tenants, on the maintenance pool.
  """
  @spec mark_no_point!([Ecto.UUID.t()]) :: [Ecto.UUID.t()]
  def mark_no_point!(point_ids) do
    repo = Repo.maintenance()
    rows = from(p in ChunkPoint, where: p.point_id in ^point_ids)

    {:ok, marked} =
      Repo.cross_tenant(fn ->
        repo.transaction(fn ->
          held =
            from(p in rows, distinct: true, select: p.note_id)
            |> repo.all()
            |> lock_notes!(skip_locked: true, repo: repo)

          {_, _} =
            from(p in rows,
              where: p.note_id in ^held and not is_nil(p.slice_sum) and is_nil(p.no_point)
            )
            |> repo.update_all(set: [no_point: true])

          repo.all(from(p in rows, where: p.no_point, select: p.point_id))
        end)
      end)

    marked
  end

  @doc "Takes `mark_no_point!/1` back, for points that turned out to hold a vector."
  @spec clear_no_point!([Ecto.UUID.t()]) :: :ok
  def clear_no_point!([]), do: :ok

  def clear_no_point!(point_ids) do
    repo = Repo.maintenance()

    {_, _} =
      Repo.cross_tenant(fn ->
        from(p in ChunkPoint, where: p.point_id in ^point_ids and p.no_point)
        |> repo.update_all(set: [no_point: nil])
      end)

    :ok
  end

  @doc """
  `note_id`'s `chunk_points` rows, as maps of `point_id`, `position`,
  `char_start`, `char_end`, `token_count`, `context_hmac`, `member_hmacs`
  (`member_fps` read back as 16-hex prefixes), `slice_sum` (nil when
  the point has no checksum, or was marked by `mark_covered!/3`: neither
  says what text the point's keyword doc holds) and `no_point`. In the
  caller's tenant.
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
        slice_sum: p.slice_sum,
        no_point: p.no_point
      }
    )
    |> Repo.all()
    |> Enum.map(
      &%{&1 | member_hmacs: member_hexes(&1.member_hmacs), slice_sum: known_sum(&1.slice_sum)}
    )
  end

  defp known_sum(@covered_sum), do: nil
  defp known_sum(sum), do: sum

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
  Clears the chunk-reuse fingerprints (`context_hmac`) of `{:notes, ids}`, of
  the rows naming `{:points, ids}`, or of every note of `{:user, user_id}` on
  `chunk_points`, in the caller's
  transaction and tenant (or the maintenance pool via `repo`). The one
  clear every caller shares. Returns the rows cleared.
  """
  @spec clear_fingerprints!(
          {:notes | :points, [Ecto.UUID.t()]} | {:user, Ecto.UUID.t()},
          module()
        ) :: non_neg_integer()
  def clear_fingerprints!(scope, repo \\ Repo) do
    {n, _} =
      from(p in ChunkPoint, where: not is_nil(p.context_hmac))
      |> scoped(scope)
      |> repo.update_all(set: [context_hmac: nil])

    n
  end

  defp scoped(q, {:notes, ids}), do: where(q, [r], r.note_id in ^ids)
  defp scoped(q, {:points, ids}), do: where(q, [r], r.point_id in ^ids)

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

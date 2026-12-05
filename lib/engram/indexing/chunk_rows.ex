defmodule Engram.Indexing.ChunkRows do
  @moduledoc """
  Writes a note's `chunks` rows by position, touching only what changed
  (`Engram.Indexing.commit_index/2` calls it inside its tenant transaction).

  A position the new rows no longer have is deleted, a new one inserted,
  and one whose content differs is updated in place, one statement per
  batch. It used to delete every row and reinsert them: a one-chunk edit of
  a 17-chunk note (the prod average) cost 17 deletes, 17 inserts and 85
  index entries (5 indexes); now it is one UPDATE. A row never changes its
  position, so `chunks_note_id_position_index` cannot collide mid-statement.
  An offset-only update (an edit shifts every later section) touches no
  indexed column, so it is HOT where the page has room (fillfactor 90,
  migration 20261026000100).

  Also keeps each note's chunk counters on `note_index_state`
  (`recount!/1`): every chunk writer of this release calls it in the same
  transaction as its chunk statements. The `chunks_sync_note_counts_*`
  statement triggers (migration 20261028000000) now keep the same absolute
  counters on every chunk write, any writer; `recount!` agrees with them
  and stays until a later release removes it.

  ## Lock order

  Every writer of a note's chunks or counters locks the note's `notes` row
  first. `commit_index` locks it (`content_current!`), writes the chunks,
  recounts, and only then stamps (the stamps reach `note_index_state`
  through the notes trigger); `delete_note_index`, the resparse write and
  each `CleanupVault` chunk batch lock it with `lock_notes!/2`; a note
  delete's FK cascade starts at the note; the `NoteIndexState` ledger locks
  notes (`skip_locked`), then reads chunks and writes state; a plain notes
  UPDATE (the DEK rotation's reuse clear included) holds the note before the
  trigger takes state. After the note, chunks and state may come in either
  order (the rotation's clear takes state, then chunks): the note lock
  already queues every other writer of that note, so no cycle exists.

  Its own module so its raw statements (the per-row-values UPDATE and the
  recount, shapes `update_all` cannot express) are the only raw SQL here,
  as `Notes.BulkRename` does for notes.
  """

  import Ecto.Query

  alias Engram.Notes.{Chunk, ChunkPoint, Note}
  alias Engram.Repo

  # The columns a row is compared and rewritten on. `note_id`, `user_id`
  # and `vault_id` are the note's, so they never differ.
  @fields [
    :char_start,
    :char_end,
    :token_count,
    :qdrant_point_id,
    :context_hmac,
    :member_hmacs,
    :dense_hmac
  ]

  @doc """
  Makes `note_id`'s rows equal `rows` (chunk row maps, one per position),
  `batch` rows a statement. Must run inside the owner's `Repo.with_tenant/2`.
  """
  @spec write!(Ecto.UUID.t(), [map()], pos_integer()) :: :ok
  def write!(note_id, rows, batch) do
    old =
      from(c in Chunk, where: c.note_id == ^note_id, select: map(c, [:position | @fields]))
      |> Repo.all()
      |> Map.new(&{&1.position, Map.delete(&1, :position)})

    new = MapSet.new(rows, & &1.position)
    gone = for p <- Map.keys(old), not MapSet.member?(new, p), do: p

    {added, changed} =
      Enum.split_with(rows, &(not Map.has_key?(old, &1.position)))

    changed = Enum.reject(changed, &(old[&1.position] == Map.take(&1, @fields)))

    if gone != [] do
      Repo.delete_all(
        from(c in Chunk,
          where:
            c.note_id == ^note_id and
              fragment("? = ANY(?)", c.position, type(^gone, {:array, :integer}))
        )
      )
    end

    changed |> Enum.chunk_every(batch) |> Enum.each(&update!(note_id, &1))

    # Batched: one statement for a big note overflows the protocol's bind
    # cap and kills the connection.
    added |> Enum.chunk_every(batch) |> Enum.each(&Repo.insert_all(Chunk, &1))
  end

  # The new values as arrays, one bind each. A merged row's `member_hmacs`
  # (ragged, so not a 2-D array) rides as JSON text.
  defp update!(note_id, rows) do
    col = fn key -> Enum.map(rows, &Map.get(&1, key)) end

    %{num_rows: _} =
      Repo.query!(
        """
        UPDATE chunks c SET char_start = u.cs, char_end = u.ce, token_count = u.tc,
          qdrant_point_id = u.pid, context_hmac = u.h,
          member_hmacs = CASE WHEN u.mh IS NULL THEN NULL
            ELSE ARRAY(SELECT jsonb_array_elements_text(u.mh::jsonb)) END,
          dense_hmac = u.dh
        FROM unnest($2::int4[], $3::int4[], $4::int4[], $5::int8[], $6::uuid[], $7::text[],
                    $8::text[], $9::text[]) AS u(pos, cs, ce, tc, pid, h, mh, dh)
        WHERE c.note_id = $1 AND c.position = u.pos
        """,
        [
          Ecto.UUID.dump!(note_id),
          col.(:position),
          col.(:char_start),
          col.(:char_end),
          col.(:token_count),
          Enum.map(col.(:qdrant_point_id), &Ecto.UUID.dump!/1),
          col.(:context_hmac),
          Enum.map(col.(:member_hmacs), &(&1 && Jason.encode!(&1))),
          col.(:dense_hmac)
        ]
      )

    :ok
  end

  @doc """
  Clears the chunk-reuse fingerprints (`context_hmac`, and the dense body
  key `dense_hmac`, which reuses a vector as surely) of `{:notes, ids}` or
  of every note of `{:user, user_id}`: on `chunks` and on their
  `chunk_points` twins, in that order (the lock order above), in the
  caller's transaction and tenant (or the maintenance pool via `repo`).
  The one clear every caller shares, so the copy on `chunk_points` (step 1
  of retiring `chunks`) can never keep a marker the `chunks` row lost.
  Returns the `chunks` rows cleared.
  """
  @spec clear_fingerprints!({:notes, [Ecto.UUID.t()]} | {:user, Ecto.UUID.t()}, module()) ::
          non_neg_integer()
  def clear_fingerprints!(scope, repo \\ Repo) do
    {n, _} =
      from(c in Chunk, where: not is_nil(c.context_hmac) or not is_nil(c.dense_hmac))
      |> scoped(scope)
      |> repo.update_all(set: [context_hmac: nil, dense_hmac: nil])

    {_, _} =
      from(p in ChunkPoint, where: not is_nil(p.context_hmac) or not is_nil(p.dense_hmac))
      |> scoped(scope)
      |> repo.update_all(set: [context_hmac: nil, dense_hmac: nil])

    n
  end

  defp scoped(q, {:notes, ids}), do: where(q, [r], r.note_id in ^ids)

  # `chunk_points` has no `user_id` index: reach a user's rows through
  # their notes (`notes` is indexed on `user_id`, `chunk_points` on
  # `(note_id, position)`), not by a scan of every point.
  defp scoped(%{from: %{source: {_, ChunkPoint}}} = q, {:user, id}),
    do:
      where(
        q,
        [p],
        p.note_id in subquery(
          from(n in Note, where: n.user_id == ^id and n.kind == "note", select: n.id)
        )
      )

  defp scoped(q, {:user, id}), do: where(q, [c], c.user_id == ^id)

  @doc """
  Clears the dense body key (`dense_hmac`) of `note`'s rows for these points,
  on `chunks` and their `chunk_points` twins: a pass found no dense vector
  behind them (`Engram.Indexing`), so the retry must not plan to keep one.
  Their own transaction, in the owner's tenant, after the note lock.
  """
  @spec forget_dense_keys!(map(), [Ecto.UUID.t()]) :: :ok
  def forget_dense_keys!(note, point_ids) do
    {:ok, :ok} =
      Repo.with_tenant(note.user_id, fn ->
        :ok = lock_notes!([note.id])

        for {schema, point} <- [{Chunk, :qdrant_point_id}, {ChunkPoint, :point_id}] do
          {_, _} =
            from(r in schema,
              where: r.note_id == ^note.id and field(r, ^point) in ^point_ids
            )
            |> Repo.update_all(set: [dense_hmac: nil])
        end

        :ok
      end)

    :ok
  end

  @doc """
  Re-keys a note's fingerprints after a DEK rotation (`olds` -> `news`, in
  order): clears those under neither key (text edited since the last
  index), then maps each old one to its new twin. On `chunks`, then on the
  `chunk_points` twins, in the caller's tenant transaction, after its
  `lock_notes!/2`.

  The dense body keys (`dense_hmac`, #2655) are cleared, not re-keyed: a
  full reuse carries a row's key forward unchanged, so an old-key one would
  never match again. The note's next pass writes them under the new key; a
  rename before that pays one re-embed, as before the column.
  """
  @spec rekey_fingerprints!(Ecto.UUID.t(), [String.t()], [String.t()]) :: :ok
  def rekey_fingerprints!(note_id, olds, news) do
    for schema <- [Chunk, ChunkPoint] do
      {_, _} =
        from(r in schema,
          where:
            r.note_id == ^note_id and not is_nil(r.context_hmac) and
              r.context_hmac not in ^olds and r.context_hmac not in ^news
        )
        |> Repo.update_all(set: [context_hmac: nil])

      {_, _} =
        from(r in schema,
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

      {_, _} =
        from(r in schema, where: r.note_id == ^note_id and not is_nil(r.dense_hmac))
        |> Repo.update_all(set: [dense_hmac: nil])
    end

    :ok
  end

  @doc """
  Sets each note's `points`, `len_rows`, `len_sum` on `note_index_state` to
  what its `chunks` rows hold now: one statement, the note's own rows by
  `(note_id, position)`, and a row that already agrees is not rewritten.
  Inside a chunk writer's transaction (the caller's tenant, or the
  maintenance pool via `repo`). Counted, not adjusted, so it is exact
  whatever wrote the rows before; under `commit_index`'s note lock no other
  pass writes the note's chunks between the write and the count.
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
              LEFT JOIN chunks ch ON ch.note_id = x.id
              GROUP BY x.id) c
        WHERE s.note_id = c.id AND (s.points, s.len_rows, s.len_sum) IS DISTINCT FROM (c.p, c.lr, c.ls)
        """,
        [Enum.map(note_ids, &Ecto.UUID.dump!/1)]
      )

    n
  end

  @doc """
  Locks the notes' `notes` rows (`FOR UPDATE`, in id order) before a chunk
  write, the first lock of the order above. `skip_locked: true` (the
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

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

  ## Retiring `chunks` (step 2): which table is read, and whether `chunks` is written

  `chunk_points` is the twin of `chunks`, row for row (step 1 added its
  `context_hmac` and `Engram.DataMigrations.ChunkPoints` backfilled it).

    * Reads (`points?/0`): every reader of chunk rows asks `source/0` (or
      `table/0` for raw SQL), which is `chunk_points` once the
      `chunk_points_backfill` ledger is done, else `chunks` as before. So a
      self-host or a lagging prod that has not finished the backfill keeps
      reading `chunks`, and one that has reads `chunk_points` only.
    * Agreement (`check_twins/2`): while `chunks` is still written, the
      reuse read compares the note's twins (position, span, fingerprint)
      and counts a mismatch, `[:engram, :chunks, :twin_mismatch]` plus one
      Loki line, without changing its answer.
    * Writes (`write_chunks?/1`): `chunks` stops being written only when the
      rollback floor is at or above `@reads_release` (the first release that
      reads `chunk_points` only), the ledger is done, and the
      `chunks_write_stop` kill switch (flags-only, default on) is not
      false. Stopped, `write!/3` deletes the note's `chunks` rows instead of
      writing them, so `chunks` only ever holds faithful twins (the
      fingerprint clears, the re-key and the resparse length write keep
      writing both tables): a backfill re-run or a kill-switch flip-back
      then copies or rewrites nothing stale. Deletes of both tables stay as
      they were; `chunk_points` also cascades from `notes`.
    * Counters: `recount!/2` counts `table/0`, and every caller runs it
      after its `chunk_points` write. The `chunks_sync_note_counts_*`
      triggers still count `chunks` on a `chunks` write; once writes stop
      they no longer fire.
  """

  import Ecto.Query

  alias Engram.DataMigrations
  alias Engram.Logger.Metadata
  alias Engram.Notes.{Chunk, ChunkPoint, Note}
  alias Engram.Release.Floor
  alias Engram.Repo

  require Logger

  # The first release whose every reader reads `chunk_points` only once the
  # backfill ledger is done (step 2 of retiring `chunks`). The rollback
  # floor reaching it is what lets `chunks` writes stop: no rollback can then
  # land on a release that reads a `chunks` table nobody writes. One
  # constant: set it to the release that actually ships this change.
  @reads_release "release-v0.107.0"

  # The ledger whose done answer switches the readers, at version 1. Its
  # row is one per name: a `ChunkPoints.version/0` bump or an operator
  # `reopen/2` clears `completed_at`, which alone would send readers back to
  # `chunks`. That is right before any write stopped (both tables are whole,
  # and step 1's rollback remedy relies on it), wrong after.
  @ledger "chunk_points_backfill"
  @ledger_version 1

  # Latched in the transaction of the first `chunks` write stop and never
  # reopened: from then on `chunks` lacks rows, so readers stay on
  # `chunk_points` whatever the ledger does.
  @stopped "chunks_write_stopped"

  @doc "The first release that reads `chunk_points` only: the floor `write_chunks?/1` needs."
  @spec reads_release() :: String.t()
  def reads_release, do: @reads_release

  @doc """
  Whether readers read `chunk_points` (the `chunk_points_backfill` ledger is
  done, or a `chunks` write has ever stopped), else `chunks`. `true` is
  cached per node for good (`DataMigrations.done?/2`); `false` for the
  `:chunk_reads_gate` TTL (a minute), so a node whose ledger is open (a
  self-host with the backfill off, for good) pays no ledger query per read.
  A stale `false` keeps reading `chunks`, which is whole until the first
  stop, and that stop evicts it cluster-wide (`drop_chunks!/1`).
  """
  @spec points?() :: boolean()
  def points? do
    DataMigrations.cached_done?(@ledger, @ledger_version) or
      DataMigrations.cached_done?(@stopped, 1) or
      Engram.Cache.fetch(:chunk_reads_gate, :points, &load_points/0)
  end

  # Only `false` is stored: `true` lives in `done?/2`'s persistent_term.
  defp load_points do
    if DataMigrations.done?(@ledger, @ledger_version) or DataMigrations.done?(@stopped, 1),
      do: Engram.Cache.no_store(true),
      else: false
  end

  @doc "Drops this node's cached `points?/0` answer (`DataMigrations.forget/2`, a reopen)."
  @spec forget_points() :: :ok
  def forget_points, do: Engram.Cache.evict_local(:chunk_reads_gate, :points)

  @doc """
  The schema readers query and its point-id field: `{ChunkPoint, :point_id}`
  or `{Chunk, :qdrant_point_id}` (`points?/0`).
  """
  @spec source() :: {Chunk, :qdrant_point_id} | {ChunkPoint, :point_id}
  def source, do: if(points?(), do: {ChunkPoint, :point_id}, else: {Chunk, :qdrant_point_id})

  @doc "`source/0` for raw SQL: the table name and its point-id column."
  @spec table() :: {String.t(), String.t()}
  def table,
    do: if(points?(), do: {"chunk_points", "point_id"}, else: {"chunks", "qdrant_point_id"})

  @doc """
  Whether `chunks` is still written (see the moduledoc): false only when the
  `chunks_write_stop` kill switch is not false, the rollback floor reaches
  `@reads_release` and readers are on `chunk_points`.
  """
  @spec write_chunks?(:assume | :enforce) :: boolean()
  def write_chunks?(mode \\ Application.get_env(:engram, :write_stop_floors, :enforce)) do
    not (Engram.ServiceConfig.get(:chunks_write_stop, true) != false and floors?(mode) and
           points?())
  end

  @doc "Whether the rollback floor covers `@reads_release`. `:assume` (test config) skips it."
  @spec floors?(:assume | :enforce) :: boolean()
  def floors?(mode \\ Application.get_env(:engram, :write_stop_floors, :enforce)),
    do: mode == :assume or Floor.at_least?(@reads_release)

  @doc """
  `note_id`'s rows from `source/0`, as maps of `point_id`, `position`,
  `char_start`, `char_end`, `token_count`, `context_hmac`,
  `member_hmacs` (`chunk_points.member_fps` read back as the 16-hex
  prefixes `chunks.member_hmacs` holds) and `slice_sum` (the point's
  `chunk_points` checksum, nil when it has none; on `chunks`, a LEFT JOIN
  on the point's primary key in the same read). While both tables are
  written the read also runs `check_twins/2`. In the caller's tenant.
  """
  @spec note_rows(Ecto.UUID.t()) :: [map()]
  def note_rows(note_id) do
    if points?() do
      rows =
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

      if write_chunks?(), do: check_twins(note_id, rows)
      rows
    else
      from(c in Chunk,
        left_join: p in ChunkPoint,
        on: p.point_id == c.qdrant_point_id,
        where: c.note_id == ^note_id,
        select: %{
          point_id: c.qdrant_point_id,
          position: c.position,
          char_start: c.char_start,
          char_end: c.char_end,
          token_count: c.token_count,
          context_hmac: c.context_hmac,
          member_hmacs: c.member_hmacs,
          slice_sum: p.slice_sum
        }
      )
      |> Repo.all()
    end
  end

  # `chunk_points.member_fps`: 8-byte prefixes concatenated; `chunks`
  # stores each as 16 lowercase hex chars (`Engram.Native.hmac_hex_many/3`).
  defp member_hexes(nil), do: nil
  defp member_hexes(fps), do: for(<<fp::binary-8 <- fps>>, do: Base.encode16(fp, case: :lower))

  @twin_fields [:position, :span, :context_hmac, :missing]

  # The first stop: the latch row, and every node's cached `points?/0`
  # `false` dropped once it commits (`Engram.Cache.evict/2`), so no node
  # keeps reading the `chunks` rows this stop deletes.
  defp latch_stop! do
    :ok = DataMigrations.mark_done(@stopped, 1)
    Engram.Cache.evict(:chunk_reads_gate, :points)
  end

  @doc """
  The agreement check: compares `rows` (`note_id`'s `chunk_points` rows, as
  `note_rows/1` reads them) with the note's `chunks` rows by point id. When
  any differs on position, span (`char_start`/`char_end`) or
  `context_hmac`, or exists in one table only, it emits
  `[:engram, :chunks, :twin_mismatch]` (`count`: rows that differ; `fields`
  in metadata) and ONE warning line shipped to Loki: counts and field
  names, no ids. Never changes the caller's answer. Costs one `(note_id)`
  probe of `chunks` per read, and only while `chunks` is still written.

  The probe runs in a savepoint (`mode: :savepoint`): it rides the reuse
  read's tenant transaction, and a Postgres error there (a statement or
  lock timeout) would otherwise abort that transaction and fail the index
  pass. Such an error skips the check (`[:engram, :chunks, :twin_check_failed]`).
  Step 3 removes this check before it drops `chunks`.
  """
  @spec check_twins(Ecto.UUID.t(), [map()]) :: :ok
  def check_twins(note_id, rows) do
    twins =
      from(c in Chunk,
        where: c.note_id == ^note_id and not is_nil(c.qdrant_point_id),
        select: {c.qdrant_point_id, {c.position, c.char_start, c.char_end, c.context_hmac}}
      )
      |> Repo.all(mode: :savepoint)
      |> Map.new()

    mine =
      Map.new(rows, &{&1.point_id, {&1.position, &1.char_start, &1.char_end, &1.context_hmac}})

    diffs =
      twins
      |> Map.merge(mine)
      |> Map.keys()
      |> Enum.map(&twin_diff(Map.get(mine, &1), Map.get(twins, &1)))
      |> Enum.reject(&(&1 == []))

    if diffs != [], do: report_mismatch(length(diffs), List.flatten(diffs))
    :ok
  rescue
    # Only a Postgres error, rolled back to the savepoint above: the
    # transaction is intact, and a missed check must not fail the read it
    # rides on. Counted, so a probe that always fails is visible.
    e in Postgrex.Error ->
      :telemetry.execute([:engram, :chunks, :twin_check_failed], %{count: 1}, %{
        code: e.postgres && e.postgres.code
      })

      :ok
  end

  defp twin_diff(same, same), do: []
  defp twin_diff(nil, _twin), do: [:missing]
  defp twin_diff(_mine, nil), do: [:missing]

  defp twin_diff({p1, s1, e1, h1}, {p2, s2, e2, h2}) do
    for {name, true} <- [position: p1 != p2, span: {s1, e1} != {s2, e2}, context_hmac: h1 != h2],
        do: name
  end

  defp report_mismatch(count, found) do
    fields = @twin_fields |> Enum.filter(&(&1 in found)) |> Enum.join(",")
    :telemetry.execute([:engram, :chunks, :twin_mismatch], %{count: count}, %{fields: fields})

    Logger.warning(
      "chunks twin mismatch rows=#{count} fields=#{fields}",
      :warning |> Metadata.with_category(:data, fields: fields) |> Metadata.ship_to_loki()
    )
  end

  @doc """
  Scopes a `chunks` or `chunk_points` query to `{:notes, ids}` or to every
  note of `{:user, user_id}`. `chunk_points` has no `user_id` index, so a
  user's rows are reached through their notes.
  """
  @spec scope(Ecto.Queryable.t(), {:notes, [Ecto.UUID.t()]} | {:user, Ecto.UUID.t()}) ::
          Ecto.Query.t()
  def scope(q, scope), do: q |> Ecto.Queryable.to_query() |> scoped(scope)

  # The columns a row is compared and rewritten on. `note_id`, `user_id`
  # and `vault_id` are the note's, so they never differ.
  @fields [:char_start, :char_end, :token_count, :qdrant_point_id, :context_hmac, :member_hmacs]

  @doc """
  Makes `note_id`'s rows equal `rows` (chunk row maps, one per position),
  `batch` rows a statement. Must run inside the owner's `Repo.with_tenant/2`.
  """
  @spec write!(Ecto.UUID.t(), [map()], pos_integer()) :: :ok
  def write!(note_id, rows, batch) do
    if write_chunks?(), do: diff_write!(note_id, rows, batch), else: drop_chunks!(note_id)
  end

  # Writes stopped: the note's rows go (one indexed delete, nothing when it
  # has none), so `chunks` never keeps a row its `chunk_points` twin moved
  # away from.
  defp drop_chunks!(note_id) do
    :ok = if DataMigrations.done?(@stopped, 1), do: :ok, else: latch_stop!()

    {_, _} = Repo.delete_all(from(c in Chunk, where: c.note_id == ^note_id))
    :ok
  end

  defp diff_write!(note_id, rows, batch) do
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
            ELSE ARRAY(SELECT jsonb_array_elements_text(u.mh::jsonb)) END
        FROM unnest($2::int4[], $3::int4[], $4::int4[], $5::int8[], $6::uuid[], $7::text[],
                    $8::text[]) AS u(pos, cs, ce, tc, pid, h, mh)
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
          Enum.map(col.(:member_hmacs), &(&1 && Jason.encode!(&1)))
        ]
      )

    :ok
  end

  @doc """
  Clears the chunk-reuse fingerprints (`context_hmac`) of `{:notes, ids}` or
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
      from(c in Chunk, where: not is_nil(c.context_hmac))
      |> scoped(scope)
      |> repo.update_all(set: [context_hmac: nil])

    {_, _} =
      from(p in ChunkPoint, where: not is_nil(p.context_hmac))
      |> scoped(scope)
      |> repo.update_all(set: [context_hmac: nil])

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
  Re-keys a note's fingerprints after a DEK rotation (`olds` -> `news`, in
  order): clears those under neither key (text edited since the last
  index), then maps each old one to its new twin. On `chunks`, then on the
  `chunk_points` twins, in the caller's tenant transaction, after its
  `lock_notes!/2`.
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
    end

    :ok
  end

  @doc """
  Sets each note's `points`, `len_rows`, `len_sum` on `note_index_state` to
  what its rows in `table/0` hold now (run it after the `chunk_points`
  write): one statement, the note's own rows by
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
              LEFT JOIN #{elem(table(), 0)} ch ON ch.note_id = x.id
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

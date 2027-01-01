defmodule Engram.Workers.OrphanSweep do
  @moduledoc """
  Daily cross-store orphan reaper.

  Event-driven deletes (`Qdrant.delete_by_user/2`, `Storage.delete_prefix/1`)
  are the primary cleanup path on user/vault/note delete. They are
  best-effort: a network blip or Qdrant timeout leaves orphans behind,
  logged but never retried. This worker is the safety net.

  Sweeps in sequence:

    1. Build authoritative user_id set from `users` (alive + soft-deleted).
    2. Qdrant: facet the indexed tenant key `u` (plus legacy points that
       carry only `user_id`); for each user_id NOT in the live set, call
       `Qdrant.delete_by_user/2`.
    3. S3: list every user id with a blob under any root (attachments,
       `exports/`, `revisions/`); for each one NOT in the live set, call
       `Storage.delete_user_blobs/2`. A listing that fails part way deletes
       nothing.
    4. Qdrant points — scroll every point id; delete the ones no
       `chunks.qdrant_point_id` names. Catches a LIVE user's stranded points,
       which step 2 is blind to (it only reaps whole departed user_ids).

  Soft-deleted users are kept in the live set on purpose: we don't want
  this worker racing the inactivity-cleanup ladder. Hard-delete clears
  the row; from then on the orphan-sweep will catch any leftover blobs
  or points on the next daily tick.

  Telemetry: emits `[:engram, :orphan_sweep, :result]` with counts per
  store. Failures inside a store are logged + counted but do not raise —
  partial cleanup is fine, the next tick catches the rest.

  Kill switch: `:orphan_sweep` (`enabled?/0`, a runtime ServiceConfig
  override, default on). Off, a run logs and returns before any pass; a run
  already going re-reads it before each pass and each delete batch (a cached
  read), so it stops at the next one. The app env `:orphan_sweep_trashed_page`
  set to 0 (config or a remote console, not a runtime override) turns off only
  the trashed-note step.
  """

  use Oban.Worker, queue: :maintenance, max_attempts: 1

  import Ecto.Query

  alias Engram.Accounts.User
  alias Engram.Indexing
  alias Engram.Indexing.TrashedVectors
  alias Engram.Logger.Metadata
  alias Engram.Maintenance.Cursor
  alias Engram.Notes.Note
  alias Engram.Repo
  alias Engram.Storage
  alias Engram.Vaults.Vault
  alias Engram.Vector.FilterId
  alias Engram.Vector.PayloadKeys
  alias Engram.Vector.PointIds
  alias Engram.Vector.Qdrant
  alias Engram.Workers.DeleteNoteIndex
  alias Engram.Workers.PurgeTrashedVectors

  require Logger

  # Page of the legacy-only (`is_empty(u)`) tenant scroll.
  @qdrant_scroll_limit 500
  # The point pass fetches ids only — no payload, no vectors — so a page is
  # ~36 bytes an id and can be far larger than the payload-carrying scroll
  # above. Round trips, not bytes, are what bound a full-collection walk:
  # at 500/page a 10M-point collection is 20k sequential requests and blows
  # the 15-minute timeout; at 4096 it is ~2.4k. `Qdrant.max_page/0` (4096) is
  # what the Cloud strict `max_query_limit` is sized against.
  @point_scroll_limit Qdrant.max_page()
  @point_delete_batch 256
  # Chunk rows probed against Qdrant per round trip (#1576). Smaller than the
  # id-only scroll above because `has_id` carries every id in the REQUEST body,
  # not just the response. Validated against prod at this size; it is
  # `Qdrant.max_ids/0`, which the Cloud `condition_max_size` is sized against.
  @chunk_probe_batch Qdrant.max_ids()
  # Ceiling on candidates carried in memory for the confirm pass.
  @max_candidates 50_000
  @points_cursor "orphan_sweep:points"
  @chunks_cursor "orphan_sweep:chunks"
  @trashed_cursor "orphan_sweep:trashed"
  # Trashed notes examined per run: one `notes_path_tomb` page.
  @trashed_page 1000
  # Above this share of the scanned collection, the diff is telling us the
  # authority is wrong, not that the points are strays. See `runaway?/2`.
  @max_candidate_ratio 0.10
  # ...but only once enough points are in play for a share to mean anything. A
  # near-empty collection legitimately sits far above the ratio (one stray out
  # of five points is 20%), and refusing to clean small vaults would make the
  # guard the bug.
  @runaway_floor 100

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(15)

  @doc "False while the `:orphan_sweep` kill switch (a runtime ServiceConfig override) is off."
  @spec enabled?() :: boolean()
  def enabled?, do: Engram.ServiceConfig.get(:orphan_sweep, true) == true

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    if enabled?() do
      sweep(args)
    else
      Logger.info("orphan_sweep skipped: kill switch off", Metadata.with_category(:info, :oban))
      :ok
    end
  end

  defp sweep(args) do
    # REFUSE rather than sweep blind. This worker diffs Qdrant against
    # `chunks`, and `chunks` carries FORCE ROW LEVEL SECURITY — so where RLS
    # is enforced and no maintenance pool is configured, `chunk_point_ids/1`
    # returns an EMPTY set and every scanned point looks orphaned.
    #
    # `runaway?/2` is not sufficient protection: it requires
    # `n >= @runaway_floor` (100), so a collection under 100 points falls
    # through the ratio guard entirely and is deleted in full. The grace
    # re-check in `confirm_and_delete/2` calls the same blinded function and
    # concurs. That is irreversible without a paid re-embed.
    #
    # `max_attempts: 1`, so this discards and is visible in the Oban
    # dashboard and the discard telemetry rather than retrying forever.
    Repo.maintenance_only(
      "orphan_sweep",
      "RLS is enforced and no maintenance pool is " <>
        "configured, so the chunk reads this diffs against would return zero rows and " <>
        "every Qdrant point would look orphaned",
      fn -> do_perform(args) end
    )
  end

  # One query per daily run. Deliberately not cached: the answer depends on
  # the credential this node connected with, and a node that gets a new pool
  # gets a new boot.

  defp do_perform(args) do
    live_ids = live_user_ids()

    Process.delete(:orphan_sweep_stopped)
    qdrant_deleted = pass(:qdrant_tenants, fn -> sweep_qdrant(live_ids) end)
    s3_deleted = pass(:s3_prefixes, fn -> sweep_s3(live_ids) end)
    points_deleted = pass(:qdrant_points, &sweep_point_orphans/0)

    notes_flagged =
      pass(:missing_points, fn -> sweep_missing_points(force: Map.get(args, "force", false)) end)

    # A wait turned down or off: its jobs still sit at their old times.
    _moved = pass(:trashed_vectors, &PurgeTrashedVectors.pull_forward/0)
    index_requeued = pass(:trashed_index, &requeue_trashed_index/0)
    # Frontmatter keys no note uses any more: frees per-user cap space (ids
    # are never reused, see `FrontmatterKeys.reap_unused/1`).
    keys_reaped = pass(:frontmatter_keys, &Engram.Notes.FrontmatterKeys.reap_unused/0)

    :telemetry.execute(
      [:engram, :orphan_sweep, :result],
      %{
        qdrant_users_swept: qdrant_deleted,
        s3_prefixes_swept: s3_deleted,
        qdrant_points_swept: points_deleted,
        notes_flagged_for_reindex: notes_flagged,
        trashed_index_requeued: index_requeued,
        frontmatter_keys_reaped: keys_reaped
      },
      %{}
    )

    Logger.info(
      "orphan_sweep complete",
      Metadata.with_category(:info, :oban,
        total_count: qdrant_deleted + s3_deleted + points_deleted + notes_flagged,
        result: %{
          qdrant_users_swept: qdrant_deleted,
          s3_prefixes_swept: s3_deleted,
          qdrant_points_swept: points_deleted,
          notes_flagged_for_reindex: notes_flagged,
          trashed_index_requeued: index_requeued,
          frontmatter_keys_reaped: keys_reaped
        }
      )
    )

    :ok
  end

  # A pass's count, or 0 without running it once the kill switch is off.
  defp pass(name, fun) do
    if enabled?() do
      fun.()
    else
      stopped(name)
      0
    end
  end

  # One info line per run, naming the pass the kill switch stopped it in, so
  # an operator who flipped it can see it took effect.
  defp stopped(name) do
    unless Process.get(:orphan_sweep_stopped) do
      Process.put(:orphan_sweep_stopped, true)

      Logger.info(
        "orphan_sweep stopped: kill switch off",
        Metadata.with_category(:info, :oban, result: %{pass: name})
      )
    end
  end

  # -- Point-level orphans -------------------------------------------------

  # The user-level sweep above only fires when a whole user_id has left the
  # DB. It cannot see a LIVE user's stranded points, which is the common case:
  # a rename retags `notes.path_hmac` while the points keep the old hmac, and a
  # delete landing inside the debounce window filters on the new one, matches
  # nothing, then drops the chunk rows that named the points.
  #
  # Authority is `chunks.qdrant_point_id`: a point no row names is unreachable
  # by every other cleanup path and can never be returned to a user.
  #
  # Diffed a page at a time, never corpus-against-corpus. Holding both id sets
  # measured 106 bytes per uuid — at 1M points that is ~212 MB of MapSet on a
  # 1 GB task, and it grows with the collection. Per page, memory is flat in
  # the collection size and only the (near-empty) candidate set accumulates.
  defp sweep_point_orphans do
    # Scroll BEFORE probing the DB, never after. Indexing inserts chunk rows
    # and THEN upserts points, so probing after the scroll gives the rows the
    # longer window to appear. The other order races outright.
    #
    # This narrows the race, it does not close it: when `commit_index/1` runs
    # inside a `Repo.with_tenant/2` transaction the rows stay invisible to this
    # connection while the points are already public. The grace re-check in
    # `confirm_and_delete/2` is what actually makes that safe.
    from = Cursor.get(@points_cursor)

    case scan_pages(from && from["offset"], %{}, 0, 0) do
      {:ok, candidates, scanned} ->
        Logger.info(
          "orphan_sweep scanned Qdrant points",
          Metadata.with_category(:info, :oban,
            total_count: scanned,
            result: %{candidates: map_size(candidates)}
          )
        )

        confirm_and_delete(candidates, scanned)

      {:error, reason} ->
        Logger.error(
          "orphan_sweep point discovery failed",
          Metadata.with_category(:error, :oban, reason: Metadata.safe_reason(reason))
        )

        0
    end
  end

  # Walks the collection one scroll page at a time, probing each page against
  # `chunks` and keeping only the ids no row named.
  # At most `max_pages/0` pages per run, resuming where the last run stopped
  # (`Engram.Maintenance.Cursor`, wrapping at the end): one run's reads stay
  # bounded however large the collection grows (#2412). A truncated run stores
  # its offset, so the next one continues instead of starting over.
  defp scan_pages(offset, candidates, scanned, pages) when offset != nil do
    if pages >= max_pages() do
      :ok = Cursor.put(@points_cursor, %{"offset" => offset})
      {:ok, candidates, scanned}
    else
      scan_pages_capped(offset, candidates, scanned, pages)
    end
  end

  defp scan_pages(offset, candidates, scanned, pages),
    do: scan_pages_capped(offset, candidates, scanned, pages)

  defp scan_pages_capped(offset, candidates, scanned, pages) do
    if map_size(candidates) >= @max_candidates do
      if offset, do: :ok = Cursor.put(@points_cursor, %{"offset" => offset})

      # Not silent: a sweep that stops early must say so, or a truncated run
      # reads as a clean one. The next tick resumes at the stored offset and the
      # remainder gets collected then.
      Logger.warning(
        "orphan_sweep candidate cap reached; deferring the rest to the next tick",
        Metadata.with_category(:warning, :oban, total_count: @max_candidates)
      )

      {:ok, candidates, scanned}
    else
      do_scan_page(offset, candidates, scanned, pages)
    end
  end

  defp do_scan_page(offset, candidates, scanned, pages) do
    opts = [filter: %{}, limit: @point_scroll_limit, with_payload: false, with_vector: false]
    opts = if offset, do: Keyword.put(opts, :offset, offset), else: opts

    case Qdrant.scroll(opts) do
      {:ok, %{points: points, next_page_offset: next}} ->
        page = points |> Enum.map(& &1["id"]) |> Enum.filter(&is_binary/1) |> MapSet.new()

        # `candidates` is a plain `%{id => true}` map: Dialyzer on OTP 29 cannot
        # follow a MapSet through this recursion (a MapSet constructor's result
        # is not opaque to it, a union's is).
        present = chunk_point_ids(MapSet.to_list(page))

        candidates =
          page
          |> Enum.reject(&MapSet.member?(present, &1))
          |> Enum.reduce(candidates, &Map.put(&2, &1, true))

        scanned = scanned + MapSet.size(page)

        if next do
          scan_pages(next, candidates, scanned, pages + 1)
        else
          :ok = Cursor.reset(@points_cursor)
          {:ok, candidates, scanned}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp confirm_and_delete(candidates, scanned) do
    cond do
      map_size(candidates) == 0 ->
        0

      runaway?(map_size(candidates), scanned) ->
        # Every delete here is irreversible without a paid re-embed, and the
        # authority we diff against is a database that can be restored, moved,
        # or repointed. A restore from a backup older than the last embed wave
        # makes EVERY recent point look orphaned; without this guard the next
        # tick quietly deletes them all. A real stray population is a handful
        # of points, never a large fraction of the collection, so a ratio this
        # high means the premise is broken rather than the data.
        Logger.error(
          "orphan_sweep aborting: candidate ratio implies a bad authority, not strays",
          Metadata.with_category(:error, :oban,
            total_count: map_size(candidates),
            result: %{scanned: scanned, max_ratio: @max_candidate_ratio}
          )
        )

        0

      true ->
        # Second look after a grace window, for two reasons.
        #
        # One: `Indexing.commit_index/1` inserts chunk rows and upserts points
        # in the same breath, and a tenant-scoped caller wraps that in
        # `Repo.with_tenant/2`, which opens a transaction. Inside it the rows
        # are invisible to this worker's connection while the points are
        # already globally visible — so a page scrolled mid-write yields
        # candidates whose rows land moments later.
        #
        # Two (#1592): a re-index no longer mints a fresh uuid per chunk. A
        # chunk whose text did not change KEEPS its point id, so a candidate id
        # genuinely can come back — `commit_index/1` deletes the note's rows and
        # re-inserts them naming the same points. That rewrite is wrapped in one
        # transaction precisely so this pass never sees the gap, but the grace
        # re-check is the backstop if it ever does.
        #
        # Do not delete this as ceremony. It now guards live data, not a race
        # that was already impossible.
        grace()

        ids = Map.keys(candidates)
        present = chunk_point_ids(ids)
        delete_points(Enum.reject(ids, &MapSet.member?(present, &1)))
    end
  end

  # `n` is a count of distinct candidates, never the collection itself: the
  # spec lets Dialyzer reject a set or map passed by mistake.
  @spec runaway?(non_neg_integer(), non_neg_integer()) :: boolean()
  defp runaway?(n, scanned) do
    n >= @runaway_floor and scanned > 0 and n / scanned > @max_candidate_ratio
  end

  defp delete_points([]), do: 0

  defp delete_points(ids) do
    ids
    |> Enum.chunk_every(@point_delete_batch)
    |> Enum.reduce_while(0, fn batch, acc ->
      if enabled?(),
        do: {:cont, delete_batch(batch, acc)},
        else: {:halt, tap(acc, fn _ -> stopped(:qdrant_points) end)}
    end)
  end

  defp delete_batch(batch, acc) do
    case Indexing.delete_points(nil, batch) do
      :ok ->
        Logger.info(
          "orphan_sweep deleted stranded Qdrant points",
          Metadata.with_category(:info, :oban, total_count: length(batch))
        )

        acc + length(batch)

      other ->
        Logger.error(
          "orphan_sweep point delete failed",
          Metadata.with_category(:error, :oban, reason: Metadata.safe_reason(other))
        )

        acc
    end
  end

  # Which of these ids a chunk row names (`PointIds.known/1`, on the
  # maintenance pool).
  defp chunk_point_ids(ids), do: PointIds.known(ids)

  # -- Missing points (the Postgres->Qdrant direction) ----------------------

  # #1576. `sweep_point_orphans/0` above answers "does a chunk row still name
  # this point?". This answers the opposite, and nothing else in the system
  # does: "does Qdrant still hold the point this chunk row names?".
  #
  # It has to be asked because `ReconcileEmbeddings` decides a note is indexed
  # by comparing `embed_hash` to `content_hash` — two Postgres columns. A
  # Postgres restore rolls the data and that bookkeeping back together, so they
  # stay mutually consistent while Qdrant does not: every note re-indexed after
  # the restore point has vectors under ids that were minted later and deleted
  # when the rows were, and it still reads as freshly indexed. Silently
  # unsearchable, forever, with no self-heal.
  #
  # Nulling the index hashes is the whole repair. `ReconcileEmbeddings` rebuilds
  # from there on its next tick, with its own entitlement and poison-cooldown
  # checks intact — this worker deliberately owns no rebuild path of its own.
  defp sweep_missing_points(opts) do
    from = Cursor.get(@chunks_cursor)

    case scan_chunk_pages(from && from["after"], [], 0, 0) do
      {:ok, [], scanned} ->
        Logger.info(
          "orphan_sweep probed chunk points",
          Metadata.with_category(:info, :oban, total_count: scanned, result: %{missing: 0})
        )

        0

      {:ok, candidates, scanned} ->
        Logger.info(
          "orphan_sweep probed chunk points",
          Metadata.with_category(:info, :oban,
            total_count: scanned,
            result: %{missing: length(candidates)}
          )
        )

        confirm_and_flag(candidates, scanned, opts)

      {:error, reason} ->
        # A Qdrant failure must never read as "every point is gone". Bailing
        # keeps the ratio guard below from being the only thing between a
        # transient outage and a corpus-wide re-embed.
        Logger.error(
          "orphan_sweep chunk-point probe failed",
          Metadata.with_category(:error, :oban, reason: Metadata.safe_reason(reason))
        )

        0
    end
  end

  # Keyset paging on `chunks.id`, probing Qdrant once per page. Memory is flat
  # in the table size: one page of ids plus the (near-empty) candidate list.
  #
  # Order matters and is the mirror of the forward pass. Read Postgres FIRST,
  # probe Qdrant second: `Indexing.commit_index/1` inserts chunk rows and THEN
  # upserts points, so probing after the read gives the points the longer
  # window to appear. The other order races outright.
  defp scan_chunk_pages(after_id, candidates, scanned, pages)
       when after_id != nil and pages >= 0 do
    if pages >= max_pages() do
      :ok = Cursor.put(@chunks_cursor, %{"after" => after_id})
      {:ok, candidates, scanned}
    else
      scan_chunk_pages_capped(after_id, candidates, scanned, pages)
    end
  end

  defp scan_chunk_pages(after_id, candidates, scanned, pages),
    do: scan_chunk_pages_capped(after_id, candidates, scanned, pages)

  defp scan_chunk_pages_capped(after_id, candidates, scanned, pages) do
    if length(candidates) >= max_missing_candidates() do
      if after_id, do: :ok = Cursor.put(@chunks_cursor, %{"after" => after_id})

      # Same bound the forward pass keeps, for the same reason: the runaway
      # check can only run once the walk is done, so without a cap an empty or
      # repointed collection makes the worker hold a tuple per chunk row for
      # the entire table before it decides to abort. Not silent — a truncated
      # run that reads as a clean one is worse than a loud partial one.
      Logger.warning(
        "orphan_sweep missing-point candidate cap reached; deferring the rest to the next tick",
        Metadata.with_category(:warning, :oban, total_count: length(candidates))
      )

      {:ok, candidates, scanned}
    else
      do_scan_chunk_page(after_id, candidates, scanned, pages)
    end
  end

  defp do_scan_chunk_page(after_id, candidates, scanned, pages) do
    case chunk_page(after_id) do
      [] ->
        :ok = Cursor.reset(@chunks_cursor)
        {:ok, candidates, scanned}

      rows ->
        case qdrant_points_present(Enum.map(rows, fn {_id, _note_id, pid, _uid} -> pid end)) do
          {:ok, present} ->
            missing =
              for {_id, note_id, pid, _uid} <- rows,
                  not MapSet.member?(present, pid),
                  do: {note_id, pid}

            missing = reject_left_out(missing)
            {last_id, _note_id, _pid, _uid} = List.last(rows)

            # Prepended, not appended: `candidates ++ missing` re-copies the
            # accumulator once per page, which is O(n^2) over a walk that only
            # gets long in the runaway case this is trying to survive. Order
            # carries no meaning here.
            scan_chunk_pages(last_id, missing ++ candidates, scanned + length(rows), pages + 1)

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp confirm_and_flag(candidates, scanned, opts) do
    forced = Keyword.get(opts, :force, false)

    if not forced and runaway?(candidates |> Enum.uniq() |> length(), scanned) do
      # Same reasoning as the forward pass, pointed the other way and with a
      # bigger bill attached: if Qdrant is unreachable, empty, or repointed at
      # the wrong collection, EVERY chunk looks stranded. Acting on that nulls
      # the whole corpus and re-bills Voyage to rebuild it. A ratio this high
      # means the premise is broken, not the data.
      Logger.error(
        "orphan_sweep aborting: missing-point ratio implies a bad authority, not drift. " <>
          "If Qdrant is healthy and this follows a Postgres restore, the divergence is real — " <>
          "re-enqueue with %{\"force\" => true}",
        Metadata.with_category(:error, :oban,
          total_count: length(candidates),
          result: %{scanned: scanned, max_ratio: @max_candidate_ratio}
        )
      )

      0
    else
      # Second look after a grace window, for the write-order race described on
      # `scan_chunk_pages/3`: a note indexing right now legitimately has rows
      # naming points that land moments later.
      grace()

      still_missing =
        case qdrant_points_present(Enum.map(candidates, fn {_note_id, pid} -> pid end)) do
          {:ok, present} ->
            # Re-read Postgres too, not just Qdrant. `commit_index/1` deletes
            # the old points BEFORE the old chunk rows, so a note re-indexed
            # between the scan and here leaves a scanned row whose point is
            # genuinely gone AND whose row is gone — re-asking Qdrant alone
            # confirms "missing" and bills a full re-embed of a note that is
            # correctly indexed. A row that no longer exists proves nothing.
            live_rows = chunk_point_ids(Enum.map(candidates, fn {_note_id, pid} -> pid end))

            Enum.reject(candidates, fn {_note_id, pid} ->
              MapSet.member?(present, pid) or not MapSet.member?(live_rows, pid)
            end)
            # Marked since the scan: its point was deleted on purpose.
            |> reject_left_out()

          {:error, reason} ->
            # Same rule as the first probe: a failed question is not a "yes".
            # Logged rather than swallowed, or a Qdrant that fails only on the
            # confirm pass looks exactly like a clean sweep.
            Logger.error(
              "orphan_sweep confirm probe failed; flagging nothing this tick",
              Metadata.with_category(:error, :oban, reason: Metadata.safe_reason(reason))
            )

            []
        end

      flag_notes_for_reindex(Enum.map(still_missing, fn {note_id, _pid} -> note_id end))
    end
  end

  # Rows that say they have no point (`Engram.Indexing.EmptyPoints`).
  defp reject_left_out(missing) do
    left_out = PointIds.left_out(Enum.map(missing, fn {_note_id, pid} -> pid end))
    Enum.reject(missing, fn {_note_id, pid} -> MapSet.member?(left_out, pid) end)
  end

  defp flag_notes_for_reindex([]), do: 0

  defp flag_notes_for_reindex(note_ids) do
    # The two UPDATEs, their ordering and their chunking live in
    # `Indexing.flag_notes_for_rebuild/2` (#1477). This worker and
    # a removed sibling worker carried drifted copies of the same code — same intent,
    # different batch sizes, and neither filtered out rows whose `context_hmac`
    # was already NULL. The reuse marker must be cleared BEFORE the note hashes
    # or a re-index "reuses" the very points Qdrant lost and stamps the note
    # indexed again (#1607); that rule is now stated once, next to the reuse
    # logic it protects.
    # Maintenance pool: `note_ids` span every tenant by construction, so no
    # `with_tenant` is possible and both of that function's `update_all`s would
    # be FILTERED to zero rows on the app pool — clearing nothing while this
    # logs a count of 0 and reads as a successful repair. #1746.
    count = Indexing.flag_notes_for_rebuild(note_ids, maintenance_repo())
    # Re-indexing starts now, not on reconcile's next tick.
    _ = Engram.Workers.ReconcileEmbeddings.kick()

    Logger.warning(
      "orphan_sweep flagged notes for re-index: Qdrant is missing their points",
      Metadata.with_category(:warning, :oban, total_count: count)
    )

    count
  end

  # Live chunk rows after `after_id` (`PointIds.chunk_page/3`).
  defp chunk_page(after_id), do: PointIds.chunk_page(after_id, chunk_probe_batch())

  # The pool the sweep's AUTHORITY reads must use.
  #
  # `tenancy_unsafe?/0` clears the moment a maintenance repo is configured, so
  # the gate and these reads have to agree about which pool they mean. They did
  # not: the gate looked at `Repo.maintenance()` while `chunk_point_ids/1` and
  # `chunk_page/1` ran on `Repo` under `cross_tenant/1`, which sets only a
  # process flag suppressing the app-level tripwire and NO Postgres session
  # state. Setting `MAINTENANCE_DATABASE_URL` therefore opened the gate while
  # leaving these reads filtered by RLS. See engram-app/Engram#1746.
  #
  # Be precise about what that would have cost, because someone will later use
  # this comment to reason about whether prod lost data. With the reads blinded,
  # `candidates == scanned`, so the ratio is 1.0 and `runaway?/2` ABORTS any
  # collection at or above `@runaway_floor`. Prod's collection is well past it,
  # so prod would have logged a loud daily abort and deleted nothing. Mass
  # deletion needs a collection UNDER the floor — a fresh self-host, a small
  # staging, a repointed collection. The quieter half is the one that would have
  # gone unnoticed: `chunk_page/1` returns `[]`, so `sweep_missing_points/1`
  # reports `missing: 0` forever and the #1576 repair silently never runs.
  #
  # The `Repo.cross_tenant/1` wrapper stays on `Engram.Repo` rather than moving
  # to this pool, and that is deliberate. The flag it sets is process-local and
  # `Engram.Repo.Maintenance` carries no `prepare_query/3` override at all, so
  # the wrapper is a no-op for the maintenance pool and load-bearing for the
  # fallback below.
  #
  # Falls back to `Repo` when no maintenance pool is configured. That is only
  # reachable when the gate let the job run because RLS is NOT enforced, which
  # is the one case where reading on `Repo` is correct.
  defp maintenance_repo, do: Repo.maintenance()

  defp qdrant_points_present(point_ids),
    do: PointIds.present(point_ids, chunk_probe_batch())

  defp grace do
    case Application.get_env(:engram, :orphan_sweep_point_grace_fun) do
      fun when is_function(fun, 0) -> fun.()
      _ -> Process.sleep(grace_seconds() * 1000)
    end
  end

  defp grace_seconds,
    do: Application.get_env(:engram, :orphan_sweep_point_grace_seconds, 60)

  # Overridable for the same reason `grace_seconds/0` is: the paging behaviour
  # is only observable across more than one page, and seeding 2,048 chunk rows
  # to prove a cursor advances is a worse test, not a better one.
  # Pages per pass per run (#2412): 250 x 4,096 ids is ~1M points a run.
  defp max_pages, do: Application.get_env(:engram, :orphan_sweep_max_pages, 250)

  defp chunk_probe_batch,
    do: Application.get_env(:engram, :orphan_sweep_chunk_probe_batch, @chunk_probe_batch)

  defp max_missing_candidates,
    do: Application.get_env(:engram, :orphan_sweep_max_missing_candidates, @max_candidates)

  defp live_user_ids(ids \\ nil) do
    # Includes soft-deleted users (deleted_at IS NOT NULL but row exists) —
    # they are the InactivityCleanup ladder's responsibility, not ours.
    #
    # On the maintenance pool even though `users` carries no RLS today, because
    # this is the most destructive authority read in the file and the safety of
    # reading it on the app pool is a fact stored in another module. Its two
    # consumers diff against it and then delete: `sweep_qdrant/1` drops a whole
    # user's vectors, `sweep_s3/1` a whole user's attachment prefix, both
    # behind `delete_departed/4`. An empty result would make every user look
    # departed.
    # Adding `users` to `@tenant_tables` would make that real and no test here
    # would catch it, so the pool choice does not depend on that staying true.
    #
    # `ids` re-reads only those users (`sweep_qdrant/1`'s candidates, one
    # bounded `IN` query), so a signup that committed after the full read is
    # still live. Ids that are not UUIDs cannot name a user.
    query = from(u in User, select: u.id)

    query =
      if ids,
        do: where(query, [u], u.id in ^Enum.filter(ids, &match?({:ok, _}, Ecto.UUID.cast(&1)))),
        else: query

    query |> maintenance_repo().all() |> MapSet.new(&user_key/1)
  end

  # -- Trashed notes still indexed ------------------------------------------

  # `DeleteNoteIndex` gives up after `max_attempts`. A trashed note whose job
  # was discarded keeps its chunk rows and points, and the point pass keeps
  # any point a chunk row names, so nothing else ever cleans them. Re-enqueue
  # the job (unique per note) for trashed notes that still have chunk rows.
  #
  # Constant per run: one page along the partial index `notes_path_tomb`
  # (`(vault_id, path_id, seq) WHERE deleted_at IS NOT NULL`) from a
  # persisted cursor, then `idx_chunks_note` and vault primary-key lookups
  # for that page only. A short page wraps. Notes in a soft-deleted vault
  # are `CleanupVault`'s (the trash window), so they are skipped. So are notes
  # that keep their index on purpose for now (`TrashedVectors.overdue?/1`).
  #
  # A re-queued delete of an old trashed note never reaches a newer note at
  # the same path: per-note deletes match by note id `n` only (R3b).
  defp requeue_trashed_index do
    if trashed_page_size() == 0 do
      Logger.info(
        "orphan_sweep trashed index step skipped: page size 0",
        Metadata.with_category(:info, :oban)
      )

      0
    else
      requeue_trashed_page()
    end
  end

  defp requeue_trashed_page do
    page = trashed_page(Cursor.get(@trashed_cursor))

    if length(page) < trashed_page_size() do
      :ok = Cursor.reset(@trashed_cursor)
    else
      last = List.last(page)

      :ok =
        Cursor.put(@trashed_cursor, %{
          "vault_id" => last.vault_id,
          "path_id" => last.path_id,
          "seq" => last.seq
        })
    end

    page
    |> stranded_index()
    |> Enum.count(fn note ->
      match?(
        {:ok, %Oban.Job{conflict?: false}},
        Oban.insert(DeleteNoteIndex.job(note, dedupe: true))
      )
    end)
  end

  # ponytail: a row whose path_id or seq is NULL never compares greater than
  # the cursor, so it is skipped. path_id is derived from path_hmac by
  # trigger and seq is NOT NULL, so only a note with no path_hmac (which
  # `DeleteNoteIndex` cannot clean anyway) falls there.
  #
  # Pinned to `notes_path_tomb` with a planner switch. The WHERE, the keyset
  # comparison and the ORDER BY already match that index exactly (its key
  # order and its partial predicate), so a mis-pick is costing alone: on a
  # small table (tests, a small self-host) a scan plus a Sort of a few rows
  # costs less than an ordered walk, and the planner took `notes_folder_ref`
  # plus an incremental sort (CI, PR 2621) or a bitmap scan of this index plus
  # a full Sort. At prod scale this index wins on cost (29.2k vs 53.6k for a
  # full walk, 2026-11-17), but nothing guaranteed it, and a mis-pick there
  # reads every trashed note after the cursor, or the table. No index shape
  # changes that, since the Sort plans can use the same index. So sorts are
  # off for the transaction: the only plan with no Sort node is this index.
  #
  # Depends on Postgres 18 (prod RDS and CI both run 18), which ranks plans by
  # their count of disabled nodes before cost, so no statistics can flip it.
  # On 16/17 a disabled Sort is only a large cost penalty and still loses to
  # this index on any table where the choice matters. If the index is missing
  # (a failed CONCURRENTLY build) the plan falls back to a Sort, as before.
  #
  # Unnamed, sorts off for this read only: `Repo.index_order_only/2`.
  defp trashed_page(cursor) do
    repo = maintenance_repo()

    Repo.cross_tenant(fn ->
      Repo.index_order_only(repo, fn ->
        Note
        |> where([n], not is_nil(n.deleted_at) and n.kind == "note")
        |> after_trashed(cursor)
        |> order_by([n], asc: n.vault_id, asc: n.path_id, asc: n.seq)
        |> limit(^trashed_page_size())
        |> select(
          [n],
          map(n, [:id, :user_id, :vault_id, :path_id, :seq, :path_hmac, :deleted_at])
        )
        |> repo.all(prepare: :unnamed)
      end)
    end)
  end

  defp after_trashed(query, nil), do: query

  defp after_trashed(query, %{"vault_id" => v, "path_id" => p, "seq" => s}) do
    where(
      query,
      [n],
      fragment(
        "(?, ?, ?) > (?, ?, ?)",
        n.vault_id,
        n.path_id,
        n.seq,
        type(^v, :binary_id),
        type(^p, :binary_id),
        ^s
      )
    )
  end

  defp stranded_index(page) do
    notes =
      Enum.filter(page, &(is_binary(&1.path_hmac) and TrashedVectors.overdue?(&1.deleted_at)))

    case notes do
      [] ->
        []

      notes ->
        repo = maintenance_repo()
        note_ids = Enum.map(notes, & &1.id)
        vault_ids = notes |> Enum.map(& &1.vault_id) |> Enum.uniq()

        {indexed, dead_vaults} =
          Repo.cross_tenant(fn ->
            {from(c in Engram.Notes.ChunkPoint,
               where: c.note_id in ^note_ids,
               distinct: true,
               select: c.note_id
             )
             |> repo.all()
             |> MapSet.new(),
             from(v in Vault,
               where: v.id in ^vault_ids and not is_nil(v.deleted_at),
               select: v.id
             )
             |> repo.all()
             |> MapSet.new()}
          end)

        Enum.filter(notes, &(&1.id in indexed and &1.vault_id not in dead_vaults))
    end
  end

  defp trashed_page_size,
    do: Application.get_env(:engram, :orphan_sweep_trashed_page, @trashed_page)

  # -- Qdrant --------------------------------------------------------------

  defp sweep_qdrant(live_ids) do
    case discover_qdrant_user_ids() do
      {:ok, qdrant_ids} ->
        delete_departed(:qdrant, qdrant_ids, live_ids, &delete_tenant/1)

      {:error, reason} ->
        Logger.error(
          "orphan_sweep Qdrant discovery failed",
          Metadata.with_category(:error, :oban, reason: Metadata.safe_reason(reason))
        )

        0
    end
  end

  # The one gate for whole-user deletes (a tenant's vectors, an attachment
  # prefix), which diff a store's ids against `users`. `found` maps each
  # `user_key/1` to every spelling the store holds it under, which is what
  # `delete_fun` is handed: a legacy `user_id` keyword match is exact, so an
  # uppercase legacy spelling needs its own delete. Returns how many ids
  # `delete_fun` removed (it answers 1 or 0 per id). The candidates are
  # re-read from `users` right before deleting, so a signup that committed
  # after the full read stays live.
  defp delete_departed(store, found, live_ids, delete_fun) do
    departed = found |> Map.keys() |> MapSet.new() |> MapSet.difference(live_ids)
    total = map_size(found)

    cond do
      MapSet.size(departed) == 0 ->
        0

      implausible_departures?(departed, total) ->
        Logger.error(
          "orphan_sweep aborting #{store}: departed share implies a bad authority",
          Metadata.with_category(:error, :oban,
            total_count: MapSet.size(departed),
            result: %{store: store, scanned: total, max_ratio: @max_candidate_ratio}
          )
        )

        0

      true ->
        departed
        |> MapSet.difference(live_user_ids(MapSet.to_list(departed)))
        |> Enum.reduce_while(0, fn id, acc ->
          if enabled?(),
            do: {:cont, acc + delete_fun.(Map.fetch!(found, id))},
            else: {:halt, tap(acc, fn _ -> stopped(store) end)}
        end)
    end
  end

  # Real departures are a few users. Over `runaway?/2`'s share, or (below
  # its floor of 100, which leaves every small deployment open) two or more
  # departed that are over half of all found, the `users` read is wrong: a
  # restore, a repointed database. Deleting would drop live users' data.
  defp implausible_departures?(departed, total) do
    n = MapSet.size(departed)
    runaway?(n, total) or (n >= 2 and n * 2 > total)
  end

  # The one spelling every side of the diff is compared in (`FilterId.canonical/1`).
  defp user_key(id), do: FilterId.canonical(id)

  defp add_spelling(ids, uid),
    do: Map.update(ids, user_key(uid), [uid], &Enum.uniq(&1 ++ [uid]))

  # 1 when every spelling's delete succeeded.
  defp delete_tenant(spellings) do
    if Enum.all?(spellings, &(delete_spelling(&1) == :ok)), do: 1, else: 0
  end

  defp delete_spelling(user_id) do
    case Indexing.delete_user_points(user_id) do
      :ok ->
        Logger.debug(
          "orphan_sweep deleted Qdrant points",
          Metadata.with_category(:debug, :oban, user_id: user_id)
        )

        :ok

      other ->
        Logger.error(
          "orphan_sweep Qdrant delete failed",
          Metadata.with_category(:error, :oban,
            user_id: user_id,
            reason: Metadata.safe_reason(other)
          )
        )

        :error
    end
  end

  # Tenants come from the `u` index (one facet request), not from a scroll
  # of every point's payload: in prod (2026-11-16, 1.35M points) that scroll
  # was ~2.7k requests and ~550 MB of payload reads a run. Every point
  # carries the indexed `u` since the n backfill; one written before `u`
  # existed (a self-hoster skipping releases) has only `user_id`, which the
  # facet cannot see. `scroll_legacy_ids/2` finds those: `is_empty(u)` reads
  # only them, so with none it is one empty page.
  defp discover_qdrant_user_ids do
    with {:ok, tenants} <- Qdrant.facet_values(PayloadKeys.short(:user_id)) do
      # A uuid index matches any spelling, so the canonical one is its own.
      ids = Map.new(tenants, &{user_key(&1), [user_key(&1)]})

      scroll_legacy_ids(nil, ids)
    end
  end

  defp scroll_legacy_ids(offset, acc) do
    opts = [
      filter: %{must: [%{is_empty: %{key: PayloadKeys.short(:user_id)}}]},
      limit: @qdrant_scroll_limit,
      with_payload: ["user_id"],
      with_vector: false
    ]

    opts = if offset, do: Keyword.put(opts, :offset, offset), else: opts

    case Qdrant.scroll(opts) do
      {:ok, %{points: points, next_page_offset: next}} ->
        acc =
          Enum.reduce(points, acc, fn point, ids ->
            case point["payload"] do
              %{"user_id" => uid} when is_binary(uid) -> add_spelling(ids, uid)
              _ -> ids
            end
          end)

        if next, do: scroll_legacy_ids(next, acc), else: {:ok, acc}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # -- S3 ------------------------------------------------------------------

  defp sweep_s3(live_ids) do
    case discover_s3_user_prefixes() do
      {:ok, s3_ids} ->
        delete_departed(:s3, s3_ids, live_ids, &delete_prefix/1)

      {:error, reason} ->
        Logger.error(
          "orphan_sweep S3 discovery failed",
          Metadata.with_category(:error, :oban, reason: Metadata.safe_reason(reason))
        )

        0
    end
  end

  # Every prefix of a departed user goes, whichever one they were found by.
  defp delete_prefix([user_id]) do
    case Storage.delete_user_blobs(user_id) do
      {:ok, _count} ->
        Logger.debug(
          "orphan_sweep deleted S3 prefix",
          Metadata.with_category(:debug, :oban, user_id: user_id)
        )

        1

      other ->
        Logger.error(
          "orphan_sweep S3 delete failed",
          Metadata.with_category(:error, :oban,
            user_id: user_id,
            reason: Metadata.safe_reason(other)
          )
        )

        0
    end
  end

  defp discover_s3_user_prefixes do
    case Storage.adapter().list_user_prefixes() do
      # Already canonical: the adapters cast each prefix through
      # `Ecto.UUID.cast/1`, so S3 is one spelling per user.
      {:ok, ids} -> {:ok, Map.new(ids, &{user_key(&1), [&1]})}
      {:error, _} = err -> err
    end
  end
end

defmodule Engram.Workers.CronScanBoundTest do
  @moduledoc """
  Job Load Audit 2026-11-03, rule 1: no maintenance job may scan a table
  without an index-bounded predicate AND a per-run row cap.

  A scheduled worker is a recurring read on a 4 GB database whose working set
  is its page cache, so an O(table) read evicts the hot set and swaps. This is
  the ratchet: every worker in the crontab must be classified here, with the
  bound that keeps it small. A new cron fails this test until someone writes
  down what bounds it, which is the whole mechanism (it judges nothing about
  whether the bound is true; the reviewer does).

  `@known_unbounded` is the audit's open list: shipped, measured, with an
  owner. It must only shrink.
  """
  use ExUnit.Case, async: true

  @bounded %{
    Engram.Workers.ReleaseRebuildHeld =>
      "oban_jobs rows held by the rebuild (state/queue index), a no-op while the rebuild is on; users with an unfinished key rotation: partial index users_dek_pending, 100 per run",
    Engram.Workers.BookkeepingCanary =>
      "primary-key range reads: 20 random positions x 10 notes, checks on those ids only",
    Engram.Workers.BookkeepingDrain =>
      "partial indexes *_envelope_legacy (note_bodies: trigger-kept flag), note_index_state_unstamped, notes_unresolved_folder, *_link_keys_stale; 100 users per probe",
    Engram.Workers.WarmCrdtHeads =>
      "sync change feed (notes vault_id/seq index) since the last run, plus a 5,000-row note_bodies primary-key window; the jobs re-read only the cold ids by primary key (daily: a cursor walk per vault with a cold candidate)",
    Engram.Workers.CrdtBloatSweep =>
      "reads note_index_state (narrow) once NoteSizes is done, a 50,000-row key window per hour from a persisted cursor; size refresh for the change feed plus a 20,000-row key window",
    Engram.Workers.DataMigrationsRunner =>
      "id windows (IdWindows.heal_pass) with a 240 s budget; daily re-verify only for reopening ledgers",
    Engram.Workers.ReconcileEmbeddings =>
      "partial index notes_reconcile_due_v3, 1,000-row pages; daily budget sweep reads note_index_state",
    Engram.Workers.OrphanSweep =>
      "250 scroll pages and 250 chunk pages per run, plus one 1,000-row notes_path_tomb page of trashed notes (partial index, pinned: sorts off so no other plan serves the order), each resuming at a persisted cursor; tenants from one facet request",
    Engram.Workers.DailySnapshot =>
      "copies vaults whose change_seq is unchanged; note counts and bytes from note_index_state; one read of the opted-out users, then deletes by user_id index",
    Engram.Workers.PostHogPersonSync =>
      "account facts; note counts and bytes from note_index_state (narrow), small tables otherwise",
    Engram.Workers.ClientLogsPruner => "batched deletes, 20 batches per run",
    Engram.Workers.TrimKeywordFeed =>
      "10,000-row deletes on the (xid, seq) and inserted_at indexes, 20 batches per kind per run; one EXISTS and one min(inserted_at) (index)",
    Engram.Workers.ReconcileKeywordIndex =>
      "25 users per run by primary key after a persisted cursor (maintenance_cursors); per user its live notes (user_id index) with chunk counts (note_id index), and notes read 200 at a time by primary key",
    Engram.Workers.IdempotencyPrune => "batched deletes by expiry",
    Engram.Workers.VectorCachePrune => "batched deletes by age",
    Engram.Workers.AnalyticsEventsPrune => "batched deletes by age",
    Engram.Workers.AnalyticsPartitions =>
      "catalog only: the parent's pg_inherits rows (pg_inherits_parent_index, about 30 at steady state), at most 12 months created per run; no table rows read",
    Engram.Workers.TrashPurge =>
      "notes_trashed_user_deleted_at (partial): a loose index scan of every owner with trash, 1,000 a page, one row each whatever the owner's backlog, plus each page's windows in 3 queries; one job upsert per owner due within 26 h; daily; off unless the trash_purge flag is on",
    Engram.Workers.BodyDriftAuditRun =>
      "notes by primary key, 100-row keyset pages from a persisted cursor (maintenance_cursors), 20 s per hop behind the backfill pressure gate; one full walk per flag flip, one cursor row read otherwise; off unless the body_drift_audit flag is on",
    Engram.Workers.DropKeywordVectors =>
      "one maintenance_cursors row by name; off unless both keyword_vector_drop flags are set",
    Engram.Workers.DropDenseVectors =>
      "two maintenance_cursors rows by name and one read of the collection's settings; the drop is off unless both dense_vector_drop flags are set",
    Engram.Workers.FillDense4 =>
      "one maintenance_cursors row by name, no table walk (points are read from the vector store, 64 a page behind the rebuild's disk and optimizer gate); off unless dense4_add or dense4_fill is on; one more cursor row for CheckDense4, which sums note_index_state per account once per flip of dense4_check",
    Engram.Workers.PurgeEmptyPoints =>
      "one maintenance_cursors row by name; per page of 256 points read from the vector store, their chunk_points rows by primary key and their notes locked by primary key (skip locked); off unless empty_point_purge is on",
    Engram.Workers.RebuildReport =>
      "one count over live notes and one over rebuild_manifest per hour, 60 s timeout; off unless the rebuild_report flag is on, for the days of a rebuild",
    Engram.Workers.BodyKeepRun =>
      "notes by primary key, 100-row keyset pages from a persisted cursor (maintenance_cursors), 20 s per hop behind the backfill pressure gate; one full walk per flag flip, one cursor row read otherwise; off unless the body_keep flag is dry_run or on",
    Engram.Workers.BodyStampBackfillRun =>
      "as BodyKeepRun, plus one note_bodies row written by primary key per note whose text its state gives back, never waiting for a lock; off unless the body_stamp_backfill flag is dry_run or on",
    Engram.Workers.ToolFolderCleanup =>
      "vaults by primary key in pages of 50, one probe of folders_explicit_vault_live each, then for a vault that has an explicit one a folder count that stops at its limit + 1 and its folders, deleted 1,000 ids a transaction; up to three walks per flag flip while a vault failed, plus one per tick while a vault waits for its owner's plugin minimum to settle (about a minute), resumed from its maintenance_cursors row, one read of that row read otherwise; off unless the tool_folder_cleanup flag is dry_run or on",
    Engram.Workers.CrdtCompact =>
      "note_index_state (narrow) once NoteSizes is done, 100-row LIMIT, 25 compacted per run, daily; archive purge by expires_at (index); off unless the crdt_compaction flag is on",
    Engram.Workers.InstallPingsPruner => "11-row table, delete by age",
    Engram.Billing.Workers.OverrideExpirySweep => "expired overrides only, by expiry",
    Engram.Workers.CleanupDeviceAuthWorker =>
      "expired codes by expiry; registration IPs by the partial index oauth_clients_first_ip_inserted_at, 1,000 a batch",
    Engram.Workers.AttachmentUploadExpiry => "idle upload sessions by age (tiny table)",
    Engram.Workers.AttachmentBlobGC => "soft-deleted attachments by deleted_at, batched",
    Engram.Workers.VerifyAttachmentSweep =>
      "pending attachment verifies, attachments_verify_pending_requested (partial on verified IS NULL), 100-row keyset pages, 50 s budget per run",
    Engram.Workers.ExportExpirySweep => "export rows by expiry (tiny table)",
    Engram.Workers.FinalizeRevisionSweep => "stranded outbox rows by age",
    Engram.Workers.DrainStrandedTails => "crdt_update_log tails (91 rows)"
  }

  # Not bounded by an index and a row cap, measured (Job Load Audit 2026-11-03,
  # rows 6-9, 11). Each is daily and off-peak; the audit lists the fix.
  @known_unbounded %{
    Engram.Workers.ReconcileAttachmentBlobs => "per-vault fan-out over 60k attachments, daily",
    Engram.Workers.OriginAbuseSweep => "daily question over a 3-day window",
    Engram.Workers.InactivityCleanup => "daily, per-user steps with early exit",
    Engram.Workers.LegalNoticeDispatch => "small tables, hourly",
    Engram.Workers.TelemetryHeartbeat => "no table scan",
    Engram.Workers.CimdRefresh => "small tables",
    Engram.Workers.CimdJwksSchedule => "small tables",
    Engram.Billing.Workers.PaddleReconcile => "subscriptions by status (small)"
  }

  test "every cron worker declares what bounds its scan" do
    cron =
      Engram.Test.ObanWorkers.crontab()
      |> Enum.map(fn {_expr, worker} -> worker end)
      |> Enum.uniq()

    unclassified =
      Enum.reject(cron, &(Map.has_key?(@bounded, &1) or Map.has_key?(@known_unbounded, &1)))

    assert unclassified == [],
           "cron workers with no declared scan bound (add to @bounded with the index and the " <>
             "per-run cap, never to @known_unbounded): #{inspect(unclassified)}"
  end

  # The open list only shrinks: pinned at its size when it was written.
  test "the known-unbounded list does not grow" do
    assert map_size(@known_unbounded) <= 8
  end

  test "the classification lists no worker that left the crontab" do
    cron = Engram.Test.ObanWorkers.crontab() |> Enum.map(&elem(&1, 1)) |> MapSet.new()
    listed = Map.keys(@bounded) ++ Map.keys(@known_unbounded)
    assert Enum.reject(listed, &MapSet.member?(cron, &1)) == []
  end
end

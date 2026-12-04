# Per-pair checks for .github/workflows/rollback-compat.yml: release 0.106.0
# (the partial index notes_trashed_deleted_at; Engram.Workers.TrashPurge,
# which strips notes trashed past their window, behind the flags-only
# trash_purge key, default off; the new Engram.Workers.EmbedNoteDense)
# rolled back to 0.105.0.
#
# Asserts, both shapes: 0.105 lists explicit folders from the flag and writes
# no markers (FolderTable closed first); 0.106's boot DDL is exactly the one
# CREATE INDEX of notes_trashed_deleted_at plus the boot's GRANT baseline
# (nothing dropped); the index is valid and partial after 0.106's boot and
# again after 0.105's phase 3. One note 0.106 trashes through REST, backdated
# past every restore window, is stripped on 0.106 with HardDelete's strip
# (new-strip.exs); 0.105 must keep that tombstone (snapshot), never serve it
# as live (tree read-back, 404 by path) and serve it in its cursor-0
# catch-up feed as one deleted row with no content and its path, without
# raising (catchup-probe.exs, run on 0.106 first as the control). Every 0.105
# data migration gets a verdict. One due TrashPurge job and one due
# EmbedNoteDense job (0.106's workers, unknown to 0.105) are left at the
# halt: 0.105 must fail each only as an unknown worker, insert no row of
# either, and keep every other queue draining.
# Not covered: the strip's index delete against a vector store (this stack
# has none), and TrashPurge's own discovery and pacing (its flag cannot be
# set here; see new-strip.exs). No pair-specific fault.
#
# Sourced after rbc-lib.sh, ddl-log.sh and folder-checks.sh.

new_workers=(TrashPurge EmbedNoteDense)

# The 0.106 index 0.105 must find and keep. $1 names the moment.
trashed_index() {
  local st
  st=$(sql "SELECT coalesce((SELECT (i.indisvalid AND i.indisready)::text || ' partial=' || (i.indpred IS NOT NULL)::text FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid WHERE c.relname = 'notes_trashed_deleted_at' AND i.indrelid = 'public.notes'::regclass), 'absent')")
  echo "$1: notes_trashed_deleted_at valid=$st"
  [ "$st" = "true partial=true" ] || fail "$1: notes_trashed_deleted_at is '$st', want a valid partial index on notes"
}

# The stripped note's row: still a tombstone, content gone. Revisions and
# CRDT log alone prove nothing (a note created and deleted over REST may have
# none before any strip), so this also needs the body row kept and empty, the
# note_index_state row kept, and no derived row (chunks, chunk_points, links
# out, attrs, name terms) left or re-created. $1 names the moment.
stripped_row() {
  local id st
  id=$(cat "$RUNNER_TEMP/stripped-id.txt")
  st=$(sql "SELECT coalesce((SELECT 'deleted=' || (deleted_at IS NOT NULL) || ' hash_empty=' || (content_hash = '')
    || ' body_empty=' || (SELECT count(*) FROM note_bodies b WHERE b.note_id = n.id AND b.content_ct IS NULL AND b.crdt_ct IS NULL AND b.crdt_head IS NULL)
    || ' index_state=' || (SELECT count(*) FROM note_index_state s WHERE s.note_id = n.id)
    || ' revisions=' || (SELECT count(*) FROM note_revisions r WHERE r.note_id = n.id)
    || ' crdt_log=' || (SELECT count(*) FROM crdt_update_log l WHERE l.note_id = n.id)
    || ' derived=' || ((SELECT count(*) FROM chunks c WHERE c.note_id = n.id) + (SELECT count(*) FROM chunk_points p WHERE p.note_id = n.id)
      + (SELECT count(*) FROM note_links k WHERE k.source_note_id = n.id) + (SELECT count(*) FROM note_attrs a WHERE a.note_id = n.id)
      + (SELECT count(*) FROM name_terms t WHERE t.ref_kind = 0 AND t.ref_id = n.id))
    FROM notes n WHERE n.id = '$id'), 'absent')")
  echo "$1: stripped note $id: $st"
  [ "$st" = "deleted=true hash_empty=true body_empty=1 index_state=1 revisions=0 crdt_log=0 derived=0" ] \
    || fail "$1: stripped note $id is '$st', want a tombstone with an empty body row, its index state row, and no content, revisions, CRDT log or derived rows"
}

# The stripped tombstone in the node's catch-up feed. $1 names the node.
feed_tombstone() {
  local out
  out=$(rpc catchup-probe.exs)
  echo "$out"
  [ "$(val FEED_STRIPPED_ROWS "$out")" = 1 ] \
    || fail "$1: want exactly one note trashed more than 30 days ago (the stripped one), found '$(val FEED_STRIPPED_ROWS "$out")'"
  [ "$(val FEED_TOMBSTONE "$out")" = "deleted=true content_empty=true path=true" ] \
    || fail "$1's catch-up feed serves the stripped tombstone as '$(val FEED_TOMBSTONE "$out")', want one deleted row with no content and its path"
}

# Phase 1, OLD (0.105) running: close FolderTable, then seed through its writers.
hook_seed_old() { seed_old_flag_era 0.105; }

hook_before_new() { ddl_log_arm; }

# Phase 2, NEW (0.106) booted: its DDL, its writers, then one stripped note.
hook_after_new_boot() {
  local id n out
  ddl_log_read
  ddl_log_expect "the trashed-notes index create" 'CREATE INDEX public.notes_trashed_deleted_at'
  trashed_index "after 0.106's boot"
  python3 e2e/scripts/rollback_compat.py seed-new --api-url "$API" --state "$STATE" --fault none
  check_merges
  # A user trash on 0.106, then past every restore window (TrashPurge's
  # cutoff is the longer of 30 days and the plan's; new-strip.exs prints it).
  python3 e2e/scripts/rollback_compat.py trash-note --api-url "$API" --state "$STATE"
  id=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['trashed']['id'])" "$STATE")
  echo "$id" > "$RUNNER_TEMP/stripped-id.txt"
  # Only a trashed note that still has content (a body row with ciphertext),
  # so the empty body after the strip is the strip's doing.
  n=$(sql "WITH u AS (UPDATE notes SET deleted_at = now() - interval '400 days' WHERE id = '$id' AND kind = 'note' AND deleted_at IS NOT NULL AND content_hash <> '' AND EXISTS (SELECT 1 FROM note_bodies b WHERE b.note_id = notes.id AND b.content_ct IS NOT NULL) RETURNING id) SELECT count(*) FROM u")
  [ "$n" -eq 1 ] || fail "could not backdate the trashed note $id with its content (matched $n rows)"
  out=$(rpc new-strip.exs)
  echo "$out"
  [ "$(val STRIP_CANDIDATES "$out")" = 1 ] || fail "0.106's strip found '$(val STRIP_CANDIDATES "$out")' candidates, want the one trashed note"
  [ "$(val STRIP_RESULT "$out")" = stripped ] || fail "0.106's strip of $id ended '$(val STRIP_RESULT "$out")', want stripped"
  [ "$(val STRIPPED_ID "$out")" = "$id" ] || fail "0.106 stripped '$(val STRIPPED_ID "$out")', want $id"
  stripped_row "after 0.106's strip"
  feed_tombstone 0.106
}

# Phase 2, NEW (0.106) halted: one due job of each worker 0.105 does not
# know, as 0.106's cron (TrashPurge at :22) or a typed edit (EmbedNoteDense)
# leaves one in prod. Inserted after the halt, so 0.105 is the first node to
# fetch them; max_attempts are 0.106's.
hook_after_new_halt() {
  local note user w id
  read -r note user < <(sql "SELECT id || ' ' || user_id FROM notes WHERE kind = 'note' AND deleted_at IS NULL ORDER BY id LIMIT 1") || true
  [ -n "$user" ] || fail "no live note for the EmbedNoteDense job"
  for w in "${new_workers[@]}"; do
    case $w in
      TrashPurge) id=$(sql "WITH i AS (INSERT INTO oban_jobs (state, queue, worker, args, max_attempts, scheduled_at) VALUES ('available', 'maintenance', 'Engram.Workers.TrashPurge', '{}', 3, now()) RETURNING id) SELECT id FROM i") ;;
      EmbedNoteDense) id=$(sql "WITH i AS (INSERT INTO oban_jobs (state, queue, worker, args, max_attempts, scheduled_at) VALUES ('available', 'embed', 'Engram.Workers.EmbedNoteDense', jsonb_build_object('note_id', '$note', 'user_id', '$user'), 5, now()) RETURNING id) SELECT id FROM i") ;;
    esac
    echo "due $w job left for 0.105: $id"
    [ -n "$id" ] || fail "could not insert the $w job"
    echo "$id" > "$RUNNER_TEMP/job-$w.txt"
  done
}

# What 0.105's data migrations and boot must not change: the folder and live
# note snapshot, plus the stripped tombstone (kept, deleted, still stripped).
hook_snapshot() {
  { folder_note_snapshot
    sql "SELECT 'stripped ' || id || ' deleted=' || (deleted_at IS NOT NULL) || ' hash_empty=' || (content_hash = '') || ' seq=' || coalesce(seq::text, '-') FROM notes WHERE kind = 'note' AND deleted_at < now() - interval '30 days'"
  } | sort
}

# Phase 3, OLD (0.105) running, after every 0.105 data migration ran once.
hook_old_checks() {
  trashed_index "after 0.105's rollback passes"
  stripped_row "after 0.105's rollback passes"
  feed_tombstone 0.105
}

# Phase 3: 0.105's REST listings and writes; every note 0.106 served read back
# by path, and the stripped one not served (verify-old reads it from STATE).
hook_verify_old() { verify_old_rest --read-notes --fault "$FAULT"; }

# Phase 3, after OLD (0.105) halted: the jobs 0.106 left. PASS only if each
# failed on 0.105 only as an unknown worker (every attempt; retried or
# discarded), 0.105 inserted no row of either worker, and no other queue has
# due work stuck.
hook_old_jobs() {
  local since w id rows st stalled
  since=$(cat "$RUNNER_TEMP/phase3-since.txt")
  for w in "${new_workers[@]}"; do
    id=$(cat "$RUNNER_TEMP/job-$w.txt")
    rows=$(sql "SELECT count(*) FROM oban_jobs WHERE worker = 'Engram.Workers.$w' AND inserted_at > '$since'")
    st=$(sql "SELECT state || ' attempted=' || (attempt >= 1) || ' errors_per_attempt=' || (coalesce(array_length(errors, 1), 0) = attempt) || ' all_unknown_worker=' || coalesce((SELECT bool_and(e->>'error' LIKE '%unknown worker%') FROM unnest(errors) e), false) FROM oban_jobs WHERE id = ${id:-0}")
    echo "$w: rows 0.105 inserted: $rows; job $id: ${st:-absent}"
    [ "$rows" -eq 0 ] || fail "0.105 inserted $rows $w rows, want none (it does not know the worker)"
    case "$st" in
      # available: a retry the stager made due just before the halt.
      "retryable attempted=true errors_per_attempt=true all_unknown_worker=true" | \
        "available attempted=true errors_per_attempt=true all_unknown_worker=true" | \
        "discarded attempted=true errors_per_attempt=true all_unknown_worker=true") ;;
      *) fail "$w job $id on 0.105 is '${st:-absent}', want retried or discarded with only unknown-worker errors" ;;
    esac
  done
  stalled=$(stuck_jobs "${new_workers[@]}")
  echo "other queues' stuck jobs: ${stalled:-none}"
  [ -z "$stalled" ] || fail "other queues have stuck jobs after 0.105 met 0.106's workers: $stalled"
}

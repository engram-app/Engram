# Folder, note and job checks shared by the pairs whose OLD is release J or later
# (folder-hash-drop, notes-path-expand, trash-purge). Sourced after rbc-lib.sh
# (sql, rpc, val, fail, API, STATE).

# Phase 1, OLD running: close FolderTable and NoteName
# (folder-table-ledgers.exs), so OLD's writers take the marker stop path and
# names are on as in prod (NEW's folder moves need names on, else REST 503),
# then seed explicit folders and notes (root, nested, deep) through them. $1
# names OLD in the messages.
seed_old_flag_era() {
  local who=$1 out markers
  out=$(rpc ../folder-table-ledgers.exs)
  echo "$out"
  [ "$(val LEDGERS_DONE "$out")" = true ] || fail "$who's folder_table ledger did not close in phase 1"
  [ "$(val NOTE_NAME_DONE "$out")" = true ] || fail "$who's note_name ledger did not close in phase 1"
  [ "$(val EXPLICIT_READS "$out")" = true ] || fail "$who does not read explicit folders from the flag after phase 1"
  [ "$(val MARKER_STOP "$out")" = true ] || fail "$who's writers are not on the marker stop path"
  [ "$(val NAMES_ON "$out")" = true ] || fail "$who does not read names after phase 1 (Location.on?/0), so folder moves with notes are refused"
  python3 e2e/scripts/rollback_compat.py seed-old --api-url "$API" --state "$STATE" --with-notes
  markers=$(sql "SELECT count(*) FROM notes WHERE kind = 'folder' AND deleted_at IS NULL")
  echo "live folder markers after $who's seed: $markers"
  [ "$markers" -eq 0 ] || fail "$who wrote $markers folder markers (marker stop off?)"
}

# After NEW's seed-new: each merge NEW's writers made leaves its survivor live
# and explicit and the other row retired.
check_merges() {
  local kind live retired kinds
  kinds=$(python3 -c "import json,sys; print(' '.join(json.load(open(sys.argv[1]))['merges']))" "$STATE")
  [ "$kinds" = "merge_restore rename_merge" ] || fail "seed-new recorded merges '$kinds', want merge_restore rename_merge"
  for kind in $kinds; do
    read -r live retired < <(python3 -c "import json,sys; m=json.load(open(sys.argv[1]))['merges'][sys.argv[2]]; print(m['live'], m['retired'])" "$STATE" "$kind")
    [ "$(sql "SELECT count(*) FROM folders WHERE id = '$live' AND explicit AND deleted_at IS NULL")" -eq 1 ] \
      || fail "$kind: survivor $live is not a live explicit row"
    [ "$(sql "SELECT count(*) FROM folders WHERE id = '$retired' AND deleted_at IS NOT NULL")" -eq 1 ] \
      || fail "$kind: $retired was not retired, so nothing merged"
  done
}

# What OLD's data migrations and boot must not change: every live folder's
# parent and explicit flag, every live note's folder and whether it has a
# path hash and a name_key.
folder_note_snapshot() {
  sql "SELECT 'folder ' || id || ' parent=' || coalesce(parent_id::text, '-') || ' explicit=' || explicit FROM folders WHERE deleted_at IS NULL
       UNION ALL
       SELECT 'note ' || id || ' folder=' || coalesce(folder_ref_id::text, '-') || ' path_hmac=' || (path_hmac IS NOT NULL) || ' name_key=' || (name_key IS NOT NULL) FROM notes WHERE deleted_at IS NULL" | sort
}

# Phase 3: OLD lists from the flag, then its REST listings, a rename and a
# delete, its write smoke, and every listed note read back by path. Extra
# args go to verify-old.
verify_old_rest() {
  local out
  out=$(rpc ../explicit-reads-probe.exs)
  echo "$out"
  [ "$(val EXPLICIT_READS "$out")" = true ] || fail "OLD lists explicit folders from markers, not the flag"
  python3 e2e/scripts/rollback_compat.py verify-old --api-url "$API" --state "$STATE" --writes "$@" \
    || fail "OLD's listings or REST smoke after the rollback do not match what NEW served"
}

# Due work no queue picked up: jobs executing for over 5 minutes or available
# for over 60 s past their schedule, as "queue:worker:state" words, leaving
# out the workers named (short names, e.g. TrimKeywordFeed). Empty when none.
stuck_jobs() {
  local skip="''" w
  for w in "$@"; do skip="$skip, 'Engram.Workers.$w'"; done
  sql "SELECT coalesce(string_agg(queue || ':' || worker || ':' || state, ' '), '') FROM oban_jobs WHERE worker NOT IN ($skip) AND (state = 'executing' AND attempted_at < now() - interval '5 minutes' OR state = 'available' AND scheduled_at < now() - interval '60 seconds')"
}

# A NEW index OLD must find and keep: "valid=<valid and ready>
# partial=<has a WHERE>", or "absent". $1 is the index name.
index_state() {
  sql "SELECT coalesce((SELECT 'valid=' || (i.indisvalid AND i.indisready) || ' partial=' || (i.indpred IS NOT NULL) FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid WHERE c.relname = '$1'), 'absent')"
}

# A due job of a NEW-only worker, as OLD left it: "<state> attempt=<n>
# errors_per_attempt=<one error per attempt> all_unknown_worker=<every error
# is OLD's unknown worker>". Empty when the row is gone. $1 is the job id.
unknown_worker_job() {
  sql "SELECT state || ' attempt=' || attempt || ' errors_per_attempt=' || (coalesce(array_length(errors, 1), 0) = attempt) || ' all_unknown_worker=' || coalesce((SELECT bool_and(e->>'error' LIKE '%unknown worker%') FROM unnest(errors) e), false) FROM oban_jobs WHERE id = ${1:-0}"
}

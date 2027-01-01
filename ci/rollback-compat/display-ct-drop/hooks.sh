# Per-pair checks for .github/workflows/rollback-compat.yml: the release that
# drops chunk_points.display_ct (Engram.Release.DisplayContract) and
# notes_folder_live (Engram.Release.IndexContract version 2), rolled back to
# each release in old-refs.txt (Engram#3054). NOT yet run.
#
# Asserts:
# - phase 1, OLD: FolderTable and NoteName closed, notes seeded
#   (seed_old_flag_era); one chunk_points row with a sealed copy and a
#   checksum, as indexing wrote them before 2026-12-03 (this stack has no
#   vector store, so OLD indexes none itself).
# - phase 2, NEW: its boot ran exactly the migrations it has and OLD lacks,
#   and its DDL is exactly theirs (migration-ddl.txt); the column and both
#   indexes are gone; both ledgers are done; NEW's writers work. In prod
#   shape the migrator is no superuser, so this also proves the check before
#   the drop reads through the maintenance credential.
# - phase 3, OLD: reads the chunk row as a struct and as a search hit
#   (old-probe.exs); no row lost (snapshot); no error lines; REST read-back
#   of every note (verify_old_rest).
# Not covered: vector search.
#
# Sourced after rbc-lib.sh, ddl-log.sh and folder-checks.sh.

hook_seed_old() {
  seed_old_flag_era "$OLD_REF"
  sql "INSERT INTO chunk_points (point_id, note_id, user_id, position, display_ct, slice_sum)
    SELECT gen_random_uuid(), id, user_id, 0, 'sealed', 1 FROM notes
    WHERE kind = 'note' AND deleted_at IS NULL LIMIT 1" >/dev/null
  [ "$(sql "SELECT count(*) FROM chunk_points WHERE display_ct IS NOT NULL")" -eq 1 ] \
    || fail "could not seed a chunk row with a sealed copy"
}

hook_before_new() {
  ddl_migrations_arm
  ddl_log_arm
}

hook_after_new_boot() {
  ddl_log_read
  ddl_log_expect_migrations
  [ "$(sql "SELECT count(*) FROM pg_attribute WHERE attrelid = 'public.chunk_points'::regclass AND attname = 'display_ct' AND NOT attisdropped")" -eq 0 ] \
    || fail "chunk_points.display_ct still exists after NEW's boot"
  [ "$(sql "SELECT to_regclass('public.chunk_points_with_display_index') IS NULL AND to_regclass('public.notes_folder_live') IS NULL")" = t ] \
    || fail "a dropped index still exists after NEW's boot"
  [ "$(sql "SELECT count(*) FROM data_migrations WHERE completed_at IS NOT NULL AND (name, version) IN (('display_contract', 1), ('index_contract', 2))")" -eq 2 ] \
    || fail "NEW's display_contract or index_contract ledger is not done"
  python3 e2e/scripts/rollback_compat.py seed-new --api-url "$API" --state "$STATE" --fault none
  check_merges
}

# What OLD's boot, data migrations and jobs must not change.
hook_snapshot() {
  { folder_note_snapshot
    sql "SELECT 'point ' || point_id || ' note=' || note_id || ' sum=' || slice_sum FROM chunk_points"
  } | sort
}

hook_old_checks() {
  local out
  out=$(rpc old-probe.exs) || { fail "$OLD_REF's probe raised on NEW's schema"; return; }
  echo "$out"
  [ "$(val ROWS "$out")" -ge 1 ] || fail "$OLD_REF reads no chunk row on NEW's schema"
  [ "$(val HITS "$out")" -eq 1 ] || fail "$OLD_REF finds no search hit for the chunk row on NEW's schema"
}

hook_verify_old() { verify_old_rest --read-notes --fault "$FAULT"; }

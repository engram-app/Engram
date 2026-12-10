# Per-pair checks for .github/workflows/rollback-compat.yml: R5 (drops the
# `chunks` table and chunks_sync_note_counts() through
# Engram.Release.ChunksContract after the migrations) rolled back to R4
# (0.111.0, Engram#2824, the rollback floor R5 needs: the first release that
# neither reads nor writes `chunks` on SaaS). NOT yet run: the first
# dispatch needs the release-v0.111.0 tag.
#
# prod shape only (SaaS: copy ledger done, latch set). The self-host copy
# inside the step is ChunksContractTest's.
#
# Asserts:
# - phase 1, OLD (R4): FolderTable closed and seeded (seed_old_flag_era); the
#   copy ledger done and the latch set (old-ledger.exs), so R4's copied? is
#   true; two notes written over R4's REST.
# - phase 2, R5: its boot ran exactly the migrations it has and OLD lacks,
#   and its DDL is exactly theirs (migration-ddl.txt lists the drop under
#   20261210120000); `chunks` and its function are gone; no index, policy,
#   trigger or statistics object of `chunks` is left; the chunks_contract
#   ledger is done; R5's writers work (seed-new).
# - phase 3, OLD (R4) on R5's schema (old-probe.exs): copied? still true;
#   ChunkRows.retire!/1 runs no query (it would raise on the missing table);
#   the copy is skipped; RLS still reads as enforced (R4 lists `chunks` as a
#   tenant table: its TenancyGuard probe logs a divergence warning, not an
#   error); every chunk_points row kept (snapshot); no error lines; REST
#   read-back of every note (verify_old_rest).
# Not covered: vector search (no vector store here).
#
# Sourced after rbc-lib.sh, ddl-log.sh and folder-checks.sh.

notes=(r5-alpha.md r5-beta.md)

hook_seed_old() {
  local out
  if [ "$SHAPE" != prod ]; then
    fail "chunks-drop checks SaaS (shape prod) only: the self-host copy is ChunksContractTest's"
    return
  fi
  seed_old_flag_era "$OLD_REF"
  out=$(rpc old-ledger.exs) || fail "$OLD_REF's ledger rpc failed"
  echo "$out"
  [ "$(val COPIED "$out")" = true ] || fail "$OLD_REF's copied? is not true after phase 1"
  PYTHONPATH=e2e/scripts python3 - "$API" "$STATE" "${notes[@]}" <<'PY' || fail "could not write the notes on $OLD_REF"
import sys

from rollback_compat import _client, _load

api, state, *paths = sys.argv[1:]
client = _client(api, _load(state))
for path in paths:
    client.create_note(path, f"# {path}\n\nBody of {path}.\n")  # raises on any non-2xx
print(f"wrote {paths}")
PY
}

hook_before_new() {
  ddl_migrations_arm
  ddl_log_arm
}

hook_after_new_boot() {
  local n
  ddl_log_read
  ddl_log_expect_migrations
  [ "$(sql "SELECT to_regclass('public.chunks') IS NULL AND to_regproc('public.chunks_sync_note_counts') IS NULL")" = t ] \
    || fail "chunks or chunks_sync_note_counts() still exists after R5's boot"
  n=$(sql "SELECT (SELECT count(*) FROM pg_class WHERE relname IN ('chunks_pkey', 'chunks_note_id_position_index', 'chunks_vault_id_index', 'idx_chunks_user', 'chunks_qdrant_point_id_index'))
    + (SELECT count(*) FROM pg_policy WHERE polname = 'tenant_isolation_chunks')
    + (SELECT count(*) FROM pg_trigger WHERE tgname LIKE 'chunks_sync_note_counts_%')
    + (SELECT count(*) FROM pg_statistic_ext WHERE stxname = 'chunks_user_vault_stats')")
  [ "$n" -eq 0 ] || fail "$n objects of chunks are left after R5's boot, want none"
  [ "$(sql "SELECT count(*) FROM data_migrations WHERE name = 'chunks_contract' AND completed_at IS NOT NULL")" -eq 1 ] \
    || fail "R5's chunks_contract ledger is not done"
  python3 e2e/scripts/rollback_compat.py seed-new --api-url "$API" --state "$STATE" --fault none
  check_merges
}

# What OLD's boot, data migrations and jobs must not change: folders, live
# notes and every chunk_points row with its point and span.
hook_snapshot() {
  { folder_note_snapshot
    sql "SELECT 'point ' || point_id || ' note=' || note_id || ' pos=' || position || ' span=' || char_start || '-' || char_end FROM chunk_points"
  } | sort
}

hook_old_checks() {
  local out
  out=$(rpc old-probe.exs) || { fail "$OLD_REF's probe raised on R5's schema"; return; }
  echo "$out"
  [ "$(val COPIED "$out")" = true ] || fail "$OLD_REF's copied? is '$(val COPIED "$out")' on R5's schema, want true"
  [ "$(val RETIRE "$out")" = ok ] || fail "$OLD_REF's ChunkRows.retire!/1 is '$(val RETIRE "$out")' with chunks gone, want ok"
  [ "$(val COPY_ENABLED "$out")" = false ] || fail "$OLD_REF's chunk_points_backfill is enabled on R5's schema"
  [ "$(val RLS "$out")" = enforced ] || fail "$OLD_REF reads RLS as '$(val RLS "$out")' with chunks gone, want enforced"
}

hook_verify_old() { verify_old_rest --read-notes --fault "$FAULT"; }

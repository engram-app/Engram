# Per-pair checks for .github/workflows/rollback-compat.yml: release M (every
# note path read from the folder row plus the name; path_* still written)
# rolled back to release L.
#
# M changes reads only, plus the write paths a rollback must survive: delete,
# batch delete and folder delete write path_* and deleted_at in one UPDATE,
# delete-by-id tombstones the row it fetched, the resurrect fence, DEK
# rotation rewraps names, and the 409/422 conflict replies. M makes them
# through its REST and rpc entry points (seed-read-switch, rotate-dek.exs),
# records its own view of every note (vault tree, folder listings, manifest,
# GET by path and by id, the catch-up feed since 0), and after the rollback
# L's view is judged against it id by id (verify-read-switch, one VERDICT
# line per check, 13 checks):
#   nested-creates, rename-move, folder-rename, deletes-tombstones (L's feed
#   shows each tombstone at the path M showed, no live row missing or extra),
#   conflict-refusals (M refused, L sees no extra row), dek-rotation-decrypt,
#   view-tree, view-listing, view-manifest, view-get-by-path, view-get-by-id,
#   view-catchup, read-every-note (the zero-notes guard).
# Also: M's boot runs no DDL beyond the boot's GRANT baseline; M reads by name
# (NAME_READS, else the pair proves nothing); every note row M leaves, live
# or tombstone, carries path_*; the rotation returns :ok and bumps
# dek_version; every job worker in the queue is a module L has, and no job
# failed as an unknown worker.
# The re-create at a just-deleted path accepts whichever way M's resurrect
# fence goes (revive or a new row); it checks only that L agrees with M.
# Listings are keyed by (folder, id) and every entry must sit in the folder
# it was listed under; the folder sets of M and L must match.
# Faults: m-path-mismatch rewrites one live note's path_hmac after M halts
# and recorded its view, so L no longer finds it at the path M served
# (view-get-by-path and read-every-note go red). It corrupts L's read only:
# for a keyed row M's lookup also goes through the stored key, and M shows a
# derived path only when it agrees with that key. m-keyless-row is the
# M-read control: one live note loses every path column (N's shape) before M
# records its view; M must still serve it from its name and folder row (the
# hook checks M found it by path), and L, which cannot, must differ.
# zero-notes empties L's read-back. Only the hmac lookups have a red proof: the other views are plain equality, and a
# corrupted path_ciphertext fails its AEAD check loudly (a 500) rather than
# reading as a different path.
#
# Sourced after rbc-lib.sh, ddl-log.sh and folder-checks.sh.

# "<user_id> <vault_id>" for the rpc snippets.
rs_args() {
  local vid
  vid=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['vault_id'])" "$STATE")
  echo "$(sql "SELECT user_id FROM vaults WHERE id = '$vid'") $vid"
}

# view.exs on the running node; $1 names the side. Catch-up rows go to
# $RUNNER_TEMP/catchup-$1.jsonl, the rest of the output to RS_OUT.
rs_view() {
  RS_OUT=$(RPC_ARGS=$(rs_args) rpc view.exs)
  grep '^CHANGE ' <<<"$RS_OUT" | cut -c8- > "$RUNNER_TEMP/catchup-$1.jsonl" || true
  grep -q '^CATCHUP_END$' <<<"$RS_OUT" || fail "$1: the catch-up walk did not reach its last page"
  echo "$1: NAME_READS=$(val NAME_READS "$RS_OUT") FOLDER_OPS=$(val FOLDER_OPS "$RS_OUT") catch-up rows=$(wc -l < "$RUNNER_TEMP/catchup-$1.jsonl")"
}

# Phase 1, OLD (L) running: close FolderTable, then seed through L's writers.
hook_seed_old() {
  local out markers
  out=$(rpc ../folder-table-ledgers.exs)
  echo "$out"
  [ "$(val LEDGERS_DONE "$out")" = true ] || fail "L's folder_table ledger did not close in phase 1"
  [ "$(val EXPLICIT_READS "$out")" = true ] || fail "L does not read explicit folders from the flag after phase 1"
  [ "$(val MARKER_STOP "$out")" = true ] || fail "L's writers are not on the marker stop path"
  python3 e2e/scripts/rollback_compat.py seed-old --api-url "$API" --state "$STATE" --with-notes
  markers=$(sql "SELECT count(*) FROM notes WHERE kind = 'folder' AND deleted_at IS NULL")
  [ "$markers" -eq 0 ] || fail "L wrote $markers folder markers (marker stop off?)"
}

hook_before_new() { ddl_log_arm; }

# Phase 2, NEW (M) booted: no DDL, the note_name ledger to done (prod's
# state) so M reads names, the DEK rotation, M's writes, then M's view.
hook_after_new_boot() {
  local uid v0 v1 out n
  ddl_log_read
  # M adds no schema: the boot's own baseline and nothing else.
  ddl_baseline_want > "$RUNNER_TEMP/ddl-want.txt"
  diff "$RUNNER_TEMP/ddl-want.txt" "$RUNNER_TEMP/ddl.txt" \
    || fail "M's boot ran DDL beyond the GRANT baseline (diff above: < want, > got)"
  out=$(rpc name-ledger.exs)
  echo "$out"
  [ "$(val NOTE_NAME_DONE "$out")" = true ] || fail "the note_name ledger did not close on M within 300 s"
  rs_view new-before
  [ "$(val NAME_READS "$RS_OUT")" = true ] || fail "M does not read names (name_reads off or note_name ledger open), so it reads as L and the pair proves nothing"
  # folder_ops gates only the plugin wire's folder echo; the REST folder
  # rename seed-read-switch makes runs either way.
  echo "folder_ops on M: $(val FOLDER_OPS "$RS_OUT"); the folder rename goes through REST regardless"
  # The rotation runs BEFORE the writes: a rename's RewriteNoteLinks job
  # finds the old path by the tombstone's path_hmac, which a rotation
  # re-keys, so a rotation between the rename and the job discards it as
  # :old_path_unrecoverable (documented in that worker). Rotating first keeps
  # M's rename jobs a real test of L running them. The rotation still
  # rewraps every path and name L seeded, and M writes under the new key.
  uid=$(rs_args | cut -d' ' -f1)
  v0=$(sql "SELECT dek_version FROM users WHERE id = '$uid'")
  out=$(RPC_ARGS=$(rs_args) rpc rotate-dek.exs)
  v1=$(sql "SELECT dek_version FROM users WHERE id = '$uid'")
  echo "DEK rotation on M: $(val ROTATE "$out"), dek_version $v0 -> $v1"
  [ "$(val ROTATE "$out")" = :ok ] || fail "M's DEK rotation returned $(val ROTATE "$out")"
  [ "$v1" -gt "$v0" ] || fail "M's DEK rotation left dek_version at $v1"
  # This stack has no vector store, so the rotation's post-flip point sweep
  # fails each of its 3 scroll attempts ("T3.7 sweep_<store>: scroll failed")
  # and then requeues every note for a rebuild ("... incomplete after the
  # flip: notes requeued for a rebuild"; EmbedNote jobs, jobs-allow.txt) and
  # returns :ok. Those two line classes are the only errors it may log; its
  # text guard job is cancelled before it returns.
  local pat='"severity":"(error|critical|alert|emergency)"|\[error\]' ok='T3\.7 sweep_[a-z]+: scroll failed|incomplete after the flip: notes requeued for a rebuild' errs guards
  errs=$(grep -E "$pat" <<<"$out" | grep -vE "$ok" || true)
  echo "rotation error lines: $(grep -E "$pat" <<<"$out" | grep -cE "$ok" || true) expected (no vector store), $(grep -c . <<<"$errs" || true) other"
  [ -z "$errs" ] || fail "M's DEK rotation logged errors other than the no-vector-store sweep and requeue: $(head -3 <<<"$errs" | tr '\n' ' ')"
  guards=$(sql "SELECT coalesce(string_agg(state::text, ','), '') FROM oban_jobs WHERE worker = 'Engram.Workers.RotationTextGuard'")
  echo "rotation text guard jobs: ${guards:-none}"
  [ -z "$(tr ',' '\n' <<<"$guards" | grep -vx cancelled || true)" ] || fail "a rotation text guard job is $guards, want cancelled (L would run it)"
  python3 e2e/scripts/rollback_compat.py seed-read-switch --api-url "$API" --state "$STATE"
  n=$(sql "SELECT count(*) FROM notes WHERE kind = 'note' AND (path_hmac IS NULL OR path_ciphertext IS NULL OR path_nonce IS NULL)")
  echo "note rows without path_* after M's writes: $n (tombstones: $(sql "SELECT count(*) FROM notes WHERE kind = 'note' AND deleted_at IS NOT NULL"))"
  [ "$n" -eq 0 ] || fail "M left $n note rows (live or tombstone) without path_*"
  if [ "$FAULT" = m-keyless-row ]; then
    # N's shape on one live note M wrote: no stored path at all, only its
    # name and folder row. M must serve it from those (its derived read);
    # L cannot, so L's view must differ from M's recorded one. One UPDATE,
    # the same as Engram.KeylessNotes.keyless!/1 (test/support): the six path
    # columns NULL and name_stamp re-anchored on the name nonce
    # (NameKeys.stamp/1, version byte 1), as N writes it. Nulling path_nonce
    # alone leaves the stamp on the old path nonce: the row is then not
    # derivable and M's whole listing raises (run 46247119683).
    local planted
    planted=$(sql "WITH u AS (UPDATE notes SET path_hmac = NULL, path_ciphertext = NULL, path_nonce = NULL, path_ci_hmac = NULL, path_length = NULL, link_keys_stamp = NULL, name_stamp = name_nonce || '\\x01'::bytea WHERE id = (SELECT id FROM notes WHERE kind = 'note' AND deleted_at IS NULL AND name_hmac IS NOT NULL AND name_nonce IS NOT NULL AND folder_ref_id IS NOT NULL ORDER BY id DESC LIMIT 1) RETURNING id) SELECT id FROM u")
    echo "fault m-keyless-row: path_* NULL on note ${planted:-none}"
    [ -n "$planted" ] || fail "fault m-keyless-row: no live note matched, nothing planted"
    echo "$planted" > "$RUNNER_TEMP/keyless-id.txt"
  fi
  rs_view new
  [ "$(val NAME_READS "$RS_OUT")" = true ] || fail "M stopped reading names after its writes, so its recorded view is a path read"
  python3 e2e/scripts/rollback_compat.py view-read-switch --api-url "$API" --state "$STATE" \
    --catchup "$RUNNER_TEMP/catchup-new.jsonl" --out "$RUNNER_TEMP/view-new.json"
  if [ "$FAULT" = m-keyless-row ]; then
    # The fault is only a proof if M served that note by name.
    python3 -c "import json,sys; v=json.load(open(sys.argv[1])); i=sys.argv[2]; p=v['tree'].get(i); ok=p and (v['by_path'].get(p) or [None])[0] == i; print(f'M serves keyless note {i} at {p!r} by name: {bool(ok)}'); sys.exit(0 if ok else 1)" \
      "$RUNNER_TEMP/view-new.json" "$(cat "$RUNNER_TEMP/keyless-id.txt")" \
      || fail "fault m-keyless-row: M does not serve the keyless note by name, so the fault proves nothing about M's derived read"
  fi
}

# Phase 2, NEW (M) halted, its view recorded: the L-side red control.
hook_after_new_halt() {
  [ "$FAULT" = m-path-mismatch ] || return 0
  local planted
  planted=$(sql "WITH u AS (UPDATE notes SET path_hmac = sha256(path_hmac) WHERE id = (SELECT id FROM notes WHERE kind = 'note' AND deleted_at IS NULL ORDER BY id DESC LIMIT 1) RETURNING id) SELECT 'fault m-path-mismatch: path_hmac rewritten on note ' || id FROM u")
  echo "$planted"
  [ -n "$planted" ] || fail "fault m-path-mismatch: no live note matched, nothing planted"
}

hook_snapshot() { folder_note_snapshot; }

# Phase 3, OLD (L) running, after every L data migration ran once: every
# worker in the queue (NEW's jobs included) is one L has.
hook_old_checks() {
  local workers out
  workers=$(sql "SELECT coalesce(string_agg(DISTINCT worker, ' '), '') FROM oban_jobs")
  out=$(RPC_ARGS="$workers" rpc workers-known.exs)
  echo "job workers checked on L: $(val WORKERS_CHECKED "$out"), unknown: $(val WORKERS_UNKNOWN "$out")"
  [ "$(val WORKERS_CHECKED "$out")" -ge 1 ] || fail "no job worker to check, so an unknown one cannot show"
  [ -z "$(val WORKERS_UNKNOWN "$out")" ] || fail "L does not know NEW's job workers: $(val WORKERS_UNKNOWN "$out")"
}

# Phase 3: L's view of every note, judged against M's.
hook_verify_old() {
  local out rc=0 total
  rs_view old
  out=$(python3 e2e/scripts/rollback_compat.py verify-read-switch --api-url "$API" --state "$STATE" \
    --catchup "$RUNNER_TEMP/catchup-old.jsonl" --new-view "$RUNNER_TEMP/view-new.json" \
    --out "$LOGS/view-old.json" --fault "$FAULT") || rc=$?
  echo "$out"
  cp "$RUNNER_TEMP/view-new.json" "$LOGS/view-new.json" || true
  total=$(grep -c '^VERDICT ' <<<"$out" || true)
  echo "read-switch verdicts: $total, failed: $(grep -c '^VERDICT .* FAIL$' <<<"$out" || true)"
  [ "$total" -eq 13 ] || fail "verify-read-switch printed $total verdicts, want 13"
  [ "$rc" -eq 0 ] || fail "L's view of M's writes differs from M's (VERDICT FAIL lines above)"
}

# Phase 3, OLD (L) halted: no job failed as an unknown worker.
hook_old_jobs() {
  local n
  n=$(sql "SELECT count(*) FROM oban_jobs WHERE EXISTS (SELECT 1 FROM unnest(errors) e WHERE e->>'error' LIKE '%unknown worker%')")
  echo "jobs that failed as an unknown worker: $n"
  [ "$n" -eq 0 ] || fail "$n jobs failed on L as an unknown worker"
}

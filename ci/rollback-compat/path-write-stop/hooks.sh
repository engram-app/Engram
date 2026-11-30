# Per-pair checks for .github/workflows/rollback-compat.yml: release N (live
# note writes store no notes.path_*, Engram.Notes.PathWrites) rolled back to
# release M (0.99.0, the first release that reads keyless rows).
#
# N's write stop needs notes_name_live VALID, which L's boot step builds only
# when the service flag notes_name_unique_build is true (it ships dark). The
# pair's service-flags.json sets it; the workflow mounts it as
# SERVICE_FLAGS_FILE from NEW's boot on (phase 1, M, sees no flags source, so
# M seeds without the index, as prod did). Without it the gate stays shut,
# N writes paths like M, and the pair proves nothing: hooks fail then.
#
# Phase 1, M: close FolderTable, seed, close note_name (prod's state).
# Phase 2, N: its boot runs no DDL but the notes_name_live build; the index is
# valid, the v4 shape CHECK gone, PathWrites.stop?() true; N's writers
# (seed-read-switch: create, edit, rename, move, folder rename, deletes by
# path, batch, id and folder, a re-create, refused writes); every live note
# N wrote is keyless (path_ciphertext, path_nonce, path_hmac, path_ci_hmac,
# path_length, link_keys_stamp NULL; name_stamp = name_nonce || 0x01) and
# every tombstone keeps its path; N records its view.
# Phase 3, M: the notes-read-switch judge (13 verdicts: tree, listings,
# manifest, GET by path and id, catch-up, the writes' expectations), plus
# old-deletes-keyless: M deletes four keyless notes (by path, by id, batch)
# and they leave the manifest and the tree, GET answers 404; their
# tombstones carry a path.
# Fault: n-stale-stamp re-anchors one keyless row's name_stamp on a nonce it
# does not carry (a stamp N failed to re-anchor) after N halts; M cannot
# derive its path and must go red.
#
# Sourced after rbc-lib.sh, ddl-log.sh and folder-checks.sh. Reuses the
# notes-read-switch helpers (rs_args, rs_view, rs_verify_old, the snapshot,
# worker and job checks).

. ci/rollback-compat/notes-read-switch/hooks.sh

RS_VERDICTS=14
RS_VERIFY_ARGS=(--old-deletes "$RUNNER_TEMP/keyless-ids.txt")

live_note="kind = 'note' AND deleted_at IS NULL"
keyless_row="path_ciphertext IS NULL AND path_nonce IS NULL AND path_hmac IS NULL AND path_ci_hmac IS NULL AND path_length IS NULL AND link_keys_stamp IS NULL AND name_nonce IS NOT NULL AND name_stamp = name_nonce || '\\x01'::bytea"

# notes_name_live's state ($2: absent or true) and no v4 CHECK. $1 names the moment.
pw_schema() {
  local uniq v4
  uniq=$(sql "SELECT coalesce((SELECT i.indisvalid::text FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid WHERE c.relname = 'notes_name_live'), 'absent')")
  v4=$(sql "SELECT count(*) FROM pg_constraint WHERE conrelid = 'public.notes'::regclass AND conname = 'notes_kind_shape_v4_check'")
  echo "$1: notes_name_live valid=$uniq, v4 check present=$v4"
  [ "$uniq" = "$2" ] || fail "$1: notes_name_live is $uniq, want $2"
  [ "$v4" -eq 0 ] || fail "$1: notes_kind_shape_v4_check is still there"
}

# "'id1', 'id2'" for an IN list, from ids on stdin (one per line or word).
pw_in() { tr -s ' \n' '\n' | grep . | sed "s/.*/'&'/" | paste -sd, -; }

# Phase 1, OLD (M): seed, then note_name to done so M reads names.
hook_seed_old() {
  local out
  seed_old_with_notes
  out=$(rpc ../notes-read-switch/name-ledger.exs)
  echo "$out"
  [ "$(val NOTE_NAME_DONE "$out")" = true ] || fail "the note_name ledger did not close on M within 300 s"
  [ "$(val NAME_READS "$out")" = true ] || fail "M does not read names after phase 1"
  pw_schema "after M's phase-1 boot" absent
}

# Phase 2, NEW (N) booted: its DDL and gate, its writes, then its view.
hook_after_new_boot() {
  local out ids total keyless tomb
  ddl_log_read
  # N adds no schema; its boot builds the index the flags file opened.
  ddl_baseline_want > "$RUNNER_TEMP/ddl-want.txt"
  grep -vx 'CREATE INDEX public.notes_name_live' "$RUNNER_TEMP/ddl.txt" > "$RUNNER_TEMP/ddl-rest.txt" || true
  diff "$RUNNER_TEMP/ddl-want.txt" "$RUNNER_TEMP/ddl-rest.txt" \
    || fail "N's boot ran DDL beyond the GRANT baseline and the notes_name_live build (diff above: < want, > got)"
  dc logs --no-color engram 2>&1 | grep -F 'notes_name_unique_build' | tail -3 | sed 's/^/N boot log: /'
  pw_schema "after N's boot" true
  [ "$(sql "SELECT count(*) FROM data_migrations WHERE name = 'notes_name_unique_build' AND completed_at IS NOT NULL")" -eq 1 ] \
    || fail "N's notes_name_unique_build boot step is not done (flags file not read?)"
  out=$(rpc path-writes.exs)
  echo "$out"
  [ "$(val PATH_WRITE_STOP "$out")" = true ] \
    || fail "PathWrites.stop?() is false on N (FLAG=$(val FLAG "$out") FLOORS=$(val FLOORS "$out") DB_READY=$(val DB_READY "$out")): N writes paths, so the pair proves nothing"
  python3 e2e/scripts/rollback_compat.py seed-read-switch --api-url "$API" --state "$STATE"
  # Every live note N's writes left, but the one no write touched.
  ids=$(python3 -c "import json,sys; rs=json.load(open(sys.argv[1]))['rs']; print('\n'.join(sorted(set(rs['live']) - set(rs['untouched']))))" "$STATE")
  printf '%s\n' "$ids" > "$RUNNER_TEMP/keyless-ids.txt"
  total=$(grep -c . <<<"$ids" || true)
  keyless=$(sql "SELECT count(*) FROM notes WHERE $live_note AND id IN ($(pw_in <<<"$ids")) AND $keyless_row")
  echo "live notes N wrote: $total, keyless: $keyless"
  [ "$total" -ge 5 ] || fail "seed-read-switch left $total live notes N wrote, want at least 5"
  # Shape of any row that is not keyless, as booleans only (which path_* are set, the stamp anchor).
  sql "SELECT id, path_ciphertext IS NULL, path_nonce IS NULL, path_hmac IS NULL, path_ci_hmac IS NULL, path_length IS NULL, link_keys_stamp IS NULL, name_nonce IS NULL, name_stamp = name_nonce || '\\x01'::bytea, name_stamp = path_nonce || '\\x01'::bytea, seq, version FROM notes WHERE $live_note AND id IN ($(pw_in <<<"$ids")) AND NOT ($keyless_row)" | sed 's/^/not keyless (id, pct_null, pnonce_null, phmac_null, pci_null, plen_null, lks_null, nnonce_null, stamp_on_name, stamp_on_path, seq, version): /'
  [ "$keyless" -eq "$total" ] \
    || fail "N wrote $((total - keyless)) live notes with a path or an unanchored stamp: $(sql "SELECT string_agg(id::text, ' ') FROM notes WHERE $live_note AND id IN ($(pw_in <<<"$ids")) AND NOT ($keyless_row)")"
  tomb=$(sql "SELECT count(*) FROM notes WHERE kind = 'note' AND deleted_at IS NOT NULL AND path_hmac IS NULL")
  echo "tombstones without a path after N's writes: $tomb"
  [ "$tomb" -eq 0 ] || fail "N left $tomb tombstones without a path"
  rs_view new
  python3 e2e/scripts/rollback_compat.py view-read-switch --api-url "$API" --state "$STATE" \
    --catchup "$RUNNER_TEMP/catchup-new.jsonl" --out "$RUNNER_TEMP/view-new.json"
}

# Phase 2, NEW (N) halted, its view recorded: the red control.
hook_after_new_halt() {
  [ "$FAULT" = n-stale-stamp ] || return 0
  local planted
  # The last keyless id, so the planted row is not one old-deletes targets.
  planted=$(sql "WITH u AS (UPDATE notes SET name_stamp = substring(sha256(name_nonce) FROM 1 FOR 12) || '\\x01'::bytea WHERE id = '$(tail -1 "$RUNNER_TEMP/keyless-ids.txt")' AND $live_note AND $keyless_row RETURNING id) SELECT id FROM u")
  echo "fault n-stale-stamp: name_stamp off its name nonce on keyless note ${planted:-none}"
  [ -n "$planted" ] || fail "fault n-stale-stamp: no keyless note matched, nothing planted"
}

# Phase 3, OLD (M): the judge and M's deletes, then their tombstones' paths.
hook_verify_old() {
  local n
  rs_verify_old
  n=$(sql "SELECT count(*) FROM notes WHERE kind = 'note' AND deleted_at IS NOT NULL AND path_hmac IS NULL")
  echo "tombstones without a path after M's deletes: $n"
  [ "$n" -eq 0 ] || fail "M left $n tombstones without a path"
}

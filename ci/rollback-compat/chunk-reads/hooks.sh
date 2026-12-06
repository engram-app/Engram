# Per-pair checks for .github/workflows/rollback-compat.yml: release 0.107.0
# (readers move to chunk_points once the chunk_points_backfill ledger is
# done; `chunks` writes stop only once the rollback floor reaches
# release-v0.107.0, so below the floor 0.107.0 still writes both tables)
# rolled back to 0.106.0, which reads `chunks`. No migrations in between.
#
# Asserts, both shapes: 0.107.0's boot runs no DDL beyond the GRANT
# baseline. Phase 1 (0.106.0) closes FolderTable and, prod shape only, the
# chunk_points_backfill ledger (done in prod), so 0.107.0 reads chunk_points
# there and `chunks` on selfhost. Three notes written on 0.107.0 through
# REST are indexed by 0.107.0's own commit (new-index.exs): each gets
# `chunks` rows equal to its chunk_points rows, row for row, count > 0, the
# write-stop latch stays unset and the floor is release-v0.101.1. After the
# rollback, 0.106.0's search hit reader (Notes.search_hits_by_*_points/2,
# where `chunks` is the existence check) returns every point of the two kept
# notes with the exact chunk text 0.107.0 indexed, and the phase-2 term in
# it; run first on 0.107.0 as the control. Negative: the third note's
# `chunks` rows are deleted at the halt (its chunk_points kept), and 0.106.0
# must return no hit and no note id for any of its points. OLD's data
# migrations and jobs must not drop a chunks row (snapshot). Every 0.106.0
# data migration gets a verdict.
# Not covered: dense or keyword search through a vector store (this stack
# has none), so the points are written by hand-built rows through
# Indexing.commit_index/2, not by EmbedNote. No pair-specific fault.
#
# Sourced after rbc-lib.sh, ddl-log.sh and folder-checks.sh.

term=zephyrquartz107

# The notes 0.107.0 writes and indexes; the last one is the negative.
kept=(chunks-alpha.md chunks-beta.md)
gone=chunks-gone.md

# Phase 1, OLD (0.106.0) running: its ledgers, then seed through its writers.
hook_seed_old() {
  local out markers want
  out=$(rpc ../folder-table-ledgers.exs)
  echo "$out"
  [ "$(val LEDGERS_DONE "$out")" = true ] || fail "0.106.0's folder_table ledger did not close in phase 1"
  [ "$(val EXPLICIT_READS "$out")" = true ] || fail "0.106.0 does not read explicit folders from the flag after phase 1"
  [ "$(val MARKER_STOP "$out")" = true ] || fail "0.106.0's writers are not on the marker stop path"
  out=$(rpc old-chunk-ledger.exs)
  echo "$out"
  want=false; [ "$SHAPE" = prod ] && want=true
  [ "$(val CHUNK_POINTS_DONE "$out")" = "$want" ] \
    || fail "chunk_points_backfill done is '$(val CHUNK_POINTS_DONE "$out")' after phase 1, want $want for $SHAPE"
  python3 e2e/scripts/rollback_compat.py seed-old --api-url "$API" --state "$STATE" --with-notes
  markers=$(sql "SELECT count(*) FROM notes WHERE kind = 'folder' AND deleted_at IS NULL")
  [ "$markers" -eq 0 ] || fail "0.106.0 wrote $markers folder markers (marker stop off?)"
}

hook_before_new() { ddl_log_arm; }

# Three multi-section root notes, each naming $term, through 0.107.0's REST.
write_notes() {
  python3 - "$API" "$STATE" "$term" "${kept[@]}" "$gone" <<'PY'
import sys
sys.path.insert(0, "e2e/scripts")
from rollback_compat import _client, _load  # noqa: E402

api, state, term, *paths = sys.argv[1:]
client = _client(api, _load(state))
for path in paths:
    name = path.removesuffix(".md")
    # Long sections, so the parser cuts more than one chunk per note.
    prose = " ".join(f"Sentence {j} of this section keeps the chunker busy." for j in range(60))
    body = "\n\n".join(f"## Section {i}\n\n{name} section {i} names {term}. {prose}" for i in range(1, 4))
    client.create_note(path, f"# {name}\n\n{body}\n")  # raises on any non-2xx
print(f"wrote {paths}")
PY
}

# Points whose hit text (HIT lines in $2) is the text 0.107.0 indexed
# (POINT lines of new-index.txt) for note $1.
text_ok() {
  comm -12 <(grep -E "^POINT $1 " "$RUNNER_TEMP/new-index.txt" | sort) \
    <(grep -E "^HIT $1 " <<<"$2" | sed 's/^HIT /POINT /' | sort) | wc -l
}

# Phase 2, NEW (0.107.0) booted: no DDL, its writers, then its index commit.
hook_after_new_boot() {
  local out want n p c pts same t hits ok
  ddl_log_read
  grep -vE '^(GRANT|REVOKE|ALTER DEFAULT PRIVILEGES) ' "$RUNNER_TEMP/ddl.txt" > "$RUNNER_TEMP/ddl-other.txt" || true
  [ ! -s "$RUNNER_TEMP/ddl-other.txt" ] \
    || fail "0.107.0's boot ran DDL besides the GRANT baseline (no migrations expected): $(tr '\n' ';' < "$RUNNER_TEMP/ddl-other.txt")"
  # Before seed-new, so its tree snapshot (verify-old's read-back) lists them.
  write_notes || fail "could not write the chunk notes on 0.107.0"
  python3 e2e/scripts/rollback_compat.py seed-new --api-url "$API" --state "$STATE" --fault none
  check_merges
  out=$(rpc new-index.exs)
  echo "$out"
  echo "$out" > "$RUNNER_TEMP/new-index.txt"
  want=false; [ "$SHAPE" = prod ] && want=true
  [ "$(val POINTS_READ "$out")" = "$want" ] || fail "0.107.0 reads chunk_points=$(val POINTS_READ "$out"), want $want for $SHAPE"
  [ "$(val WRITE_CHUNKS "$out")" = true ] || fail "0.107.0 has stopped chunks writes below the floor (write_chunks?=$(val WRITE_CHUNKS "$out"))"
  [ "$(val FLOOR "$out")" = release-v0.101.1 ] || fail "0.107.0's floor is '$(val FLOOR "$out")', want release-v0.101.1"
  n=$(sql "SELECT count(*) FROM data_migrations WHERE name = 'chunks_write_stopped'")
  [ "$n" -eq 0 ] || fail "0.107.0 latched the chunks write stop ($n ledger rows)"
  for p in "${kept[@]}" "$gone"; do
    # INDEXED <path> <note id> chunks=<n> points=<n> same=<bool> term=<n>
    read -r _ _ _ c pts same t < <(grep -E "^INDEXED $p " <<<"$out") || true
    [ "$c" = "chunks=${pts#points=}" ] && [ "${pts#points=}" -gt 0 ] && [ "$same" = same=true ] \
      || fail "0.107.0 indexed $p as '$c $pts $same', want equal chunks and chunk_points rows, more than 0, row for row"
    [ "${t#term=}" -ge 1 ] 2>/dev/null || fail "0.107.0's chunks of $p name $term in '${t#term=}' chunks, want at least 1"
  done
  # Control: 0.107.0's own hit reader returns every point, the negative's
  # note included, so its miss on 0.106.0 can only be the deleted chunks rows.
  out=$(rpc hits-probe.exs)
  echo "$out"
  for p in "${kept[@]}" "$gone"; do
    read -r _ _ pts hits _ < <(grep -E "^HITS $p " <<<"$out") || true
    ok=$(text_ok "$p" "$out")
    [ "${hits#hits=}" = "${pts#points=}" ] && [ "$ok" = "${pts#points=}" ] && [ "${pts#points=}" -gt 0 ] 2>/dev/null \
      || fail "0.107.0 (control) serves $p as '$pts $hits', $ok with its indexed text; want a hit with its text per point"
  done
}

# Phase 2, NEW halted: the negative. The third note loses its chunks rows
# and keeps its chunk_points, so only a reader of `chunks` misses it.
hook_after_new_halt() {
  local id n
  id=$(grep -E "^INDEXED $gone " "$RUNNER_TEMP/new-index.txt" | awk '{print $3}')
  n=$(sql "WITH d AS (DELETE FROM chunks WHERE note_id = '${id:-00000000-0000-0000-0000-000000000000}' RETURNING 1) SELECT count(*) FROM d")
  echo "negative: deleted $n chunks rows of $gone ($id)"
  [ "$n" -gt 0 ] || fail "negative: $gone had no chunks rows to delete"
  echo "$id" > "$RUNNER_TEMP/gone-id.txt"
}

# What 0.106.0's boot, data migrations and jobs must not change: folders,
# live notes, and every chunks row with its point and span.
hook_snapshot() {
  { folder_note_snapshot
    sql "SELECT 'chunk ' || qdrant_point_id || ' note=' || note_id || ' pos=' || position || ' span=' || char_start || '-' || char_end FROM chunks"
  } | sort
}

# Phase 3, OLD (0.106.0) running, after every data migration ran once.
hook_old_checks() {
  local out p c pts hits ok t ids want
  out=$(rpc hits-probe.exs)
  echo "$out"
  for p in "${kept[@]}"; do
    read -r _ _ pts hits t ids c < <(grep -E "^HITS $p " <<<"$out") || true
    ok=$(text_ok "$p" "$out")
    want=$(grep -E "^INDEXED $p " "$RUNNER_TEMP/new-index.txt" | awk '{print $5}')
    [ "$pts" = "$want" ] && [ "${pts#points=}" -gt 0 ] \
      || fail "0.106.0 finds $p's chunk_points as '$pts', want 0.107.0's $want"
    [ "$c" = "chunks=${pts#points=}" ] || fail "0.106.0 reads $p's chunks rows as '$c', want ${pts#points=} (0.107.0's)"
    [ "${hits#hits=}" = "${pts#points=}" ] && [ "${ids#note_ids=}" = "${pts#points=}" ] \
      || fail "0.106.0's search reader maps $p's points to '$hits $ids', want one hit per point"
    [ "$ok" = "${pts#points=}" ] || fail "0.106.0 serves the indexed text at $ok of $p's points, want the text 0.107.0 indexed at every point"
    [ "${t#term=}" -ge 1 ] 2>/dev/null || fail "0.106.0's hits of $p name $term in '${t#term=}' hits, want at least 1"
  done
  read -r _ _ pts hits t ids c < <(grep -E "^HITS $gone " <<<"$out") || true
  echo "negative $gone on 0.106.0: $pts $hits $ids $c"
  [ "${pts#points=}" -gt 0 ] 2>/dev/null || fail "negative: $gone has no chunk_points, so a miss would prove nothing"
  [ "$hits $ids $c" = "hits=0 note_ids=0 chunks=0" ] \
    || fail "negative: 0.106.0 serves $gone, whose chunks rows were deleted, as '$hits $ids $c', want nothing (it must read chunks)"
}

hook_verify_old() { verify_old_rest --read-notes --fault "$FAULT"; }

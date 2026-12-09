# Per-pair checks for .github/workflows/rollback-compat.yml: R4 (Engram#2824:
# every `chunks` reader and writer removed; on SaaS nothing touches `chunks`,
# the table stays) rolled back to each of its targets (old-refs.txt: the
# newest release before it, which is R3 once tagged, then 0.109.0, 0.108.0
# and the floor 0.107.1). Those read chunk rows through ChunkRows.source/0
# and table/0, which pick chunk_points once the copy ledger is done or the
# chunks_write_stopped latch is set; prod has both. R4's one migration since
# 0.107.1 is R3's (Engram#2767) link-key stale index rebuild, which a target
# older than R3 lacks (r3_migration below); #2824 adds none.
#
# prod shape only (SaaS, latch set). A self-host whose copy is still open
# reads `chunks` after a rollback and misses the notes R4 re-indexed: the
# accepted risk in docs/superpowers/plans/2026-12-05-drop-chunks-table.md,
# not checked here.
#
# Asserts:
# - phase 1, OLD: FolderTable closed and seeded (seed_old_flag_era); the copy
#   ledger done and the latch set (old-ledger.exs); OLD reads chunk_points.
# - phase 2, R4: boot DDL is the GRANT baseline plus, on a target older than
#   R3, exactly R3's index rebuild (ddl_log_expect, r3_ddl); copied? is true; three notes written over R4's REST and indexed by
#   R4's own commit (new-index.exs) each get chunk_points rows (1 to 127) and
#   no chunks row; R4's hit reader serves every point of all three with its
#   indexed text (the control, decoy included).
# - halt: the decoy note's rows move from chunk_points to chunks, same point
#   ids, positions, spans and fingerprints: what a `chunks` reader serves.
# - phase 3, OLD, hits-probe.exs twice. With the grants as booted (both
#   logins may read chunks): every point of the two kept notes is served with
#   the exact text R4 indexed (sha256), the term in it, mapped to its note,
#   none stale; the decoy gets no hit and no note id (negative control: a
#   reader of `chunks` would serve it). Then with SELECT on chunks revoked
#   from engram_app and engram_maintenance: the same answers without a raise,
#   and a direct chunks read is denied on both pools (the revoke binds), so
#   the hit path read no `chunks` row at all. No chunk_points or chunks row
#   lost (snapshot); every OLD data migration judged; no error lines; REST
#   read-back of every note (verify_old_rest).
# Not covered: vector search (no vector store here: the points are written
# by hand through commit_index/2, not EmbedNote). 0.107.1 still writes
# `chunks` on re-index and reads it for its twin check (in a savepoint,
# counts only); nothing re-indexes during the revoke window here.
#
# Sourced after rbc-lib.sh, ddl-log.sh and folder-checks.sh.

term=quillvortex2824

# The notes R4 writes and indexes, and the decoy whose rows move to chunks.
kept=(r4-alpha.md r4-beta.md)
decoy=r4-decoy.md

# Positions the probes try per note (hits-probe.exs: 0 to 127).
max_points=128

# Phase 1, OLD running: SaaS's ledgers, then seed through its writers.
hook_seed_old() {
  local out
  if [ "$SHAPE" != prod ]; then
    fail "chunks-removal checks SaaS (shape prod) only: a self-host with the copy open is the plan's accepted risk"
    return
  fi
  seed_old_flag_era "$OLD_REF"
  out=$(rpc old-ledger.exs) || fail "$OLD_REF's ledger rpc failed"
  echo "$out"
  [ "$(val CHUNK_POINTS_DONE "$out")" = true ] || fail "$OLD_REF's chunk_points_backfill ledger is not done after phase 1"
  [ "$(val LATCH "$out")" = true ] || fail "$OLD_REF's chunks_write_stopped latch is not set after phase 1"
  [ "$(val POINTS_READ "$out")" = true ] || fail "$OLD_REF does not read chunk_points with the ledger done and the latch set"
}

# R3's boot migration (the Unicode 17.0 rebuild of the link-key stale
# indexes), in R4's tree. On a target older than R3 R4's boot runs it: the two
# notes indexes dropped, the attachments and note_links ones dropped and
# rebuilt. On R3 it already ran. 0.107.1, 0.108.0 and 0.109.0 ship the same
# 247 migrations; R4 ships 248.
r3_migration=20261204120000
r3_ddl=('CREATE INDEX public.attachments_link_keys_stale_index'
  'CREATE INDEX public.note_links_link_keys_stale_index'
  'DROP index public.attachments_link_keys_stale_index'
  'DROP index public.note_links_link_keys_stale_index'
  'DROP index public.notes_link_keys_stale'
  'DROP index public.notes_link_keys_stale_index')

hook_before_new() {
  sql "SELECT count(*) FROM schema_migrations WHERE version = $r3_migration" > "$RUNNER_TEMP/old-ran-r3.txt"
  ddl_log_arm
}

# Three multi-section root notes, each naming $term, through R4's REST.
write_notes() {
  PYTHONPATH=e2e/scripts python3 - "$API" "$STATE" "$term" "${kept[@]}" "$decoy" <<'PY'
import sys

from rollback_compat import _client, _load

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

# Fails unless node $1 served every point R4 indexed for note $2 (POINT lines
# of new-index.txt), each hit with the text R4 indexed, mapped to the note,
# the term in at least one, none stale. $3 is hits-probe.exs output.
served_ok() {
  local who=$1 p=$2 out=$3 want hits t ids stale ok
  want=$(grep -cE "^POINT $p " "$RUNNER_TEMP/new-index.txt" || true)
  read -r _ _ hits t ids stale < <(grep -E "^HITS $p " <<<"$out") || true
  ok=$(comm -12 <(grep -E "^POINT $p " "$RUNNER_TEMP/new-index.txt" | sort) \
    <(grep -E "^HIT $p " <<<"$out" | sed 's/^HIT /POINT /' | sort) | wc -l)
  [ "$want" -gt 0 ] && [ "$hits" = "hits=$want" ] && [ "$ids" = "note_ids=$want" ] && [ "$ok" -eq "$want" ] \
    || fail "$who serves $p as '${hits:-no HITS line} $ids', $ok of $want points with R4's indexed text; want every point"
  [ "${t#term=}" -ge 1 ] 2>/dev/null || fail "$who's hits of $p name $term in '${t#term=}' hits, want at least 1"
  [ "$stale" = stale=0 ] || fail "$who flags $p's hits '$stale', want none stale"
}

# Fails unless node $1 served nothing for the decoy. $2 is hits-probe.exs output.
decoy_unserved() {
  local hits ids
  read -r _ _ hits _ ids _ < <(grep -E "^HITS $decoy " <<<"$2") || true
  [ "$hits $ids" = "hits=0 note_ids=0" ] \
    || fail "negative: $1 serves $decoy, whose points are only in chunks, as '${hits:-no HITS line} $ids', want nothing (it read chunks)"
}

# Phase 2, R4 booted: no DDL, its writers, then its index commit.
hook_after_new_boot() {
  local out p id pts c t n
  ddl_log_read
  case $(cat "$RUNNER_TEMP/old-ran-r3.txt" 2>/dev/null) in
    1) ddl_log_expect "the GRANT baseline alone (OLD already ran R3's $r3_migration)" ;;
    0) ddl_log_expect "R3's link-key stale index rebuild ($r3_migration, which OLD lacks)" "${r3_ddl[@]}" ;;
    *) fail "could not tell whether $OLD_REF ran R3's migration $r3_migration, so R4's boot DDL is unchecked" ;;
  esac
  # Before seed-new, so its tree snapshot (verify-old's read-back) lists them.
  write_notes || fail "could not write the chunk notes on R4"
  python3 e2e/scripts/rollback_compat.py seed-new --api-url "$API" --state "$STATE" --fault none
  check_merges
  out=$(rpc new-index.exs) || fail "R4's index rpc failed"
  echo "$out"
  echo "$out" > "$RUNNER_TEMP/new-index.txt"
  [ "$(val COPIED "$out")" = true ] || fail "R4 sees copied?=$(val COPIED "$out"), want true with the ledger and latch set"
  for p in "${kept[@]}" "$decoy"; do
    # INDEXED <path> <note id> points=<n> chunks=<n> term=<n>
    read -r _ _ id pts c t < <(grep -E "^INDEXED $p " <<<"$out") || true
    n=$(grep -cE "^POINT $p " <<<"$out" || true)
    [ "$pts" = "points=$n" ] && [ "$n" -gt 0 ] && [ "$n" -lt "$max_points" ] \
      || fail "R4 indexed $p as '${pts:-nothing}' for $n chunks, want 1 to $((max_points - 1)) chunk_points rows, one per chunk"
    [ "$c" = chunks=0 ] || fail "R4 left $p with '$c' rows in chunks, want none"
    [ "${t#term=}" -ge 1 ] 2>/dev/null || fail "R4's chunks of $p name $term in '${t#term=}' chunks, want at least 1"
  done
  # Control: R4's hit reader serves every point, the decoy's included, so
  # its miss on OLD can only be the rows moved to chunks.
  out=$(rpc hits-probe.exs) || fail "R4's hits probe failed"
  echo "$out"
  for p in "${kept[@]}" "$decoy"; do served_ok "R4 (control)" "$p" "$out"; done
}

# Phase 2, R4 halted: the decoy's rows leave chunk_points for chunks, so only
# a reader of `chunks` finds its points.
hook_after_new_halt() {
  local id want n m
  id=$(grep -E "^INDEXED $decoy " "$RUNNER_TEMP/new-index.txt" | awk '{print $3}')
  want=$(grep -cE "^POINT $decoy " "$RUNNER_TEMP/new-index.txt" || true)
  if [ -z "$id" ]; then
    fail "negative: R4 did not index $decoy"
    return
  fi
  n=$(sql "WITH c AS (INSERT INTO chunks (note_id, user_id, vault_id, position, char_start, char_end, token_count, qdrant_point_id, context_hmac)
    SELECT p.note_id, p.user_id, n.vault_id, p.position, p.char_start, p.char_end, p.token_count, p.point_id, p.context_hmac
    FROM chunk_points p JOIN notes n ON n.id = p.note_id WHERE p.note_id = '$id' RETURNING 1) SELECT count(*) FROM c")
  m=$(sql "WITH d AS (DELETE FROM chunk_points WHERE note_id = '$id' RETURNING 1) SELECT count(*) FROM d")
  echo "negative: $decoy ($id): $n rows copied to chunks, $m chunk_points rows deleted, of $want"
  [ "$n" -eq "$want" ] && [ "$m" -eq "$want" ] && [ "$want" -gt 0 ] \
    || fail "negative: moved $n and deleted $m of $want rows of $decoy, want every row in chunks only"
  echo "$id" > "$RUNNER_TEMP/decoy-id.txt"
}

# What OLD's boot, data migrations and jobs must not change: folders, live
# notes, every chunk_points row and every chunks row with its point and span.
hook_snapshot() {
  { folder_note_snapshot
    sql "SELECT 'point ' || point_id || ' note=' || note_id || ' pos=' || position || ' span=' || char_start || '-' || char_end || ' hmac=' || (context_hmac IS NOT NULL) FROM chunk_points"
    sql "SELECT 'chunk ' || qdrant_point_id || ' note=' || note_id || ' pos=' || position || ' span=' || char_start || '-' || char_end FROM chunks"
  } | sort
}

# One hits-probe.exs pass on OLD: $1 names it, $2 is the CHUNKS_SELECT it
# must print. Kept notes served, the decoy not.
old_probe() {
  local out p
  out=$(rpc hits-probe.exs) || { fail "$OLD_REF's hits probe raised ($1)"; return; }
  echo "$out"
  [ "$(val POINTS_READ "$out")" = true ] || fail "$OLD_REF reads chunk_points=$(val POINTS_READ "$out") ($1), want true"
  [ "$(val CHUNKS_SELECT "$out")" = "$2" ] \
    || fail "$OLD_REF's direct chunks read is '$(val CHUNKS_SELECT "$out")' ($1), want '$2'"
  for p in "${kept[@]}"; do served_ok "$OLD_REF ($1)" "$p" "$out"; done
  decoy_unserved "$OLD_REF ($1)" "$out"
}

# Phase 3, OLD running, after every data migration ran once.
hook_old_checks() {
  local id n want
  id=$(cat "$RUNNER_TEMP/decoy-id.txt" 2>/dev/null || true)
  want=$(grep -cE "^POINT $decoy " "$RUNNER_TEMP/new-index.txt" || true)
  n=$(sql "SELECT count(*) FROM chunks WHERE note_id = '${id:-00000000-0000-0000-0000-000000000000}'")
  [ "$n" -eq "$want" ] && [ "$n" -gt 0 ] || fail "negative: $decoy has $n chunks rows on OLD, want $want, so its miss would prove nothing"
  old_probe "grants as booted" "app=ok maintenance=ok"
  sql "REVOKE SELECT ON chunks FROM engram_app, engram_maintenance" >/dev/null
  old_probe "SELECT on chunks revoked" "app=denied maintenance=denied"
  sql "GRANT SELECT ON chunks TO engram_app, engram_maintenance" >/dev/null
}

hook_verify_old() { verify_old_rest --read-notes --fault "$FAULT"; }

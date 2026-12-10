#!/usr/bin/env bash
# test/scripts/rollback_compat_chunks_removal_test.sh
#
# Guards ci/rollback-compat/chunks-removal/hooks.sh, the R4 (Engram#2824)
# rollback checks. The run's verdict rests on these shell asserts, so each
# must go red on the failure it names: OLD serving the decoy whose points
# live only in `chunks` (it read chunks), a probe that raises or a revoke
# that does not bind, a hit with other text or flagged stale, R4 writing
# chunks rows, a control that never served the decoy, and boot DDL other
# than that of the migrations R4 has and the target lacks.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export RUNNER_TEMP="$TMP" SHAPE=prod API=http://stub STATE="$TMP/state.json" FAULT=none OLD_REF=release-v0.108.0

FAILS="$TMP/fails"
fail() { echo "$1" >> "$FAILS"; }
val() { grep -oE "^$1=.*" <<<"$2" | tail -1 | cut -d= -f2-; }
die() { echo "FAIL: $*" >&2; exit 1; }

. "$ROOT/ci/rollback-compat/ddl-log.sh"
. "$ROOT/ci/rollback-compat/chunks-removal/hooks.sh"

# The workflow's I/O, stubbed.
ddl_log_read() { got_ddl "${DDL[@]}"; }
write_notes() { :; }
check_merges() { :; }
seed_old_flag_era() { :; }
python3() { :; }
got_ddl() {
  { if [ $# -gt 0 ]; then printf '%s\n' "$@"; fi
    for _ in 1 2 3 4; do echo 'ALTER DEFAULT PRIVILEGES -'; done
    for _ in 1 2 3 4 5; do echo 'GRANT -'; done; } | sort > "$RUNNER_TEMP/ddl.txt"
}
DDL=()

PATHS=(r4-alpha.md r4-beta.md r4-decoy.md)
LEDGER=$'CHUNK_POINTS_DONE=true\nLATCH=true\nPOINTS_READ=true'

# new-index.exs output: two points per note; $1 overrides the decoy's chunks count.
index_out() {
  local p c
  echo "COPIED=true"
  for p in "${PATHS[@]}"; do
    c=0; [ "$p" = r4-decoy.md ] && c=${1:-0}
    echo "INDEXED $p id-$p points=2 chunks=$c term=1"
    echo "POINT $p pt1-$p sum1-$p"
    echo "POINT $p pt2-$p sum2-$p"
  done
}

# hits-probe.exs output. $1: the decoy's hit count (0 or 2); $2: CHUNKS_SELECT;
# $3: the text sum alpha's second hit carries; $4: alpha's stale count.
probe_out() {
  local p n
  echo "POINTS_READ=true"
  for p in "${PATHS[@]}"; do
    n=2; [ "$p" = r4-decoy.md ] && n=$1
    echo "HITS $p hits=$n term=$((n > 0 ? 1 : 0)) note_ids=$n stale=$([ "$p" = r4-alpha.md ] && echo "${4:-0}" || echo 0)"
    [ "$n" -eq 0 ] && continue
    echo "HIT $p pt1-$p sum1-$p"
    if [ "$p" = r4-alpha.md ]; then echo "HIT $p pt2-$p ${3:-sum2-$p}"; else echo "HIT $p pt2-$p sum2-$p"; fi
  done
  echo "CHUNKS_SELECT=$2"
}

reset() { : > "$FAILS"; }
clean() { [ ! -s "$FAILS" ] || die "$1 reported: $(cat "$FAILS")"; echo "ok: $1 passes"; }
red() { grep -q -- "$2" "$FAILS" || die "$1 passed (want a failure matching '$2'); got: $(cat "$FAILS")"; echo "ok: $1 fails"; }

# Phase 1.
rpc() { echo "$LEDGER"; }
reset; hook_seed_old >/dev/null; clean "phase 1 with ledger and latch"
LEDGER=$'CHUNK_POINTS_DONE=true\nLATCH=false\nPOINTS_READ=true'
reset; hook_seed_old >/dev/null; red "phase 1 without the latch" "latch is not set"
LEDGER=$'CHUNK_POINTS_DONE=true\nLATCH=true\nPOINTS_READ=false'
reset; hook_seed_old >/dev/null; red "OLD on chunks after phase 1" "does not read chunk_points"
reset; SHAPE=selfhost hook_seed_old >/dev/null; red "selfhost shape" "shape prod"

# Phase 2: R4's DDL, index and control.
run_new() {
  INDEX_OUT=$(index_out "$1")
  PROBE_OUT=$(probe_out "$2" "app=ok maintenance=ok")
  rpc() { case $1 in new-index.exs) echo "$INDEX_OUT" ;; hits-probe.exs) echo "$PROBE_OUT" ;; esac; }
  reset
  hook_after_new_boot >/dev/null
}
# R4's boot DDL is derived from the migrations R4 has and OLD lacks: R4's own
# tree (NEW_REF) against OLD's schema_migrations, read at phase 1's end (DB
# below). Each migration's DDL is spelled out here, independent of
# ci/rollback-compat/migration-ddl.txt, so a wrong line there goes red too.
cd "$ROOT"
export NEW_REF=HEAD
ALL=$(ddl_new_migrations)
want=$(git ls-tree --name-only HEAD priv/repo/migrations/ | grep -cE '/[0-9]{14}_[^/]*\.exs$')
[ "$(wc -l <<<"$ALL")" -eq "$want" ] && [ "$want" -gt 200 ] || die "ddl_new_migrations listed $(wc -l <<<"$ALL") of HEAD's $want migrations"
R3=20261204120000
BYTES=20261208210000
grep -qx "$R3" <<<"$ALL" && grep -qx "$BYTES" <<<"$ALL" || die "HEAD lacks R3's or 0.110.0's migration"
R3_DDL=('CREATE INDEX public.attachments_link_keys_stale_index' 'CREATE INDEX public.note_links_link_keys_stale_index'
  'DROP index public.attachments_link_keys_stale_index' 'DROP index public.note_links_link_keys_stale_index'
  'DROP index public.notes_link_keys_stale' 'DROP index public.notes_link_keys_stale_index')
BYTES_DDL=('ALTER TABLE public.client_origin_stats' 'ALTER TABLE public.client_origin_stats')
# Every version migration-ddl.txt names is a migration in the tree.
for v in $(awk '$1 ~ /^[0-9]+$/ {print $1}' ci/rollback-compat/migration-ddl.txt | sort -u); do
  grep -qx "$v" <<<"$ALL" || die "migration-ddl.txt names $v, which is no migration in priv/repo/migrations"
done
DB="$TMP/schema-migrations"
ddl_log_arm() { :; }
sql() { case $1 in *schema_migrations*) cat "$DB" ;; *) echo 0 ;; esac; }
# Phase 1's end on an OLD lacking the given migrations; R4's boot then ran
# every one of them (RAN overrides what it ran).
boot_over() {
  local v
  printf '%s\n' "$ALL" > "$DB"
  for v in "$@"; do grep -vx "$v" "$DB" > "$DB.tmp" || true; mv "$DB.tmp" "$DB"; done
  hook_before_new
  printf '%s\n' "$ALL" ${RAN:-} | sort -u > "$DB"
  if [ -n "${DROP:-}" ]; then grep -vx "$DROP" "$DB" > "$DB.tmp"; mv "$DB.tmp" "$DB"; fi
}
# OLD older than R3 (0.109.0, 0.108.0, 0.107.1): R4's boot runs R3's
# rebuild and 0.110.0's resp_bytes columns.
boot_over $R3 $BYTES
DDL=("${R3_DDL[@]}" "${BYTES_DDL[@]}"); run_new 0 2; clean "phase 2 over a pre-R3 OLD"
DDL=("${R3_DDL[@]}"); run_new 0 2; red "a pre-R3 OLD with R4 booting R3's DDL alone" "boot DDL is not exactly"
DDL=(); run_new 0 2; red "a pre-R3 OLD with R4 booting no DDL" "boot DDL is not exactly"
DDL=("${R3_DDL[@]}" "${BYTES_DDL[@]}" 'CREATE INDEX public.x'); run_new 0 2; red "a pre-R3 OLD with extra DDL" "boot DDL is not exactly"
# OLD is R3 (0.109.1): only the resp_bytes columns.
boot_over $BYTES
DDL=("${BYTES_DDL[@]}"); run_new 0 2; clean "phase 2 over R3"
DDL=("${R3_DDL[@]}" "${BYTES_DDL[@]}"); run_new 0 2; red "R3's rebuild over R3" "boot DDL is not exactly"
DDL=("${BYTES_DDL[@]:1}"); run_new 0 2; red "one resp_bytes ALTER missing" "boot DDL is not exactly"
# OLD is 0.110.0: no DDL at all.
boot_over
DDL=(); run_new 0 2; clean "phase 2"
DDL=("${BYTES_DDL[@]}"); run_new 0 2; red "the resp_bytes DDL over 0.110.0" "boot DDL is not exactly the DDL of the migrations OLD lacks (none"
# A migration OLD lacks that migration-ddl.txt does not list.
boot_over "$(head -1 <<<"$ALL")" $BYTES
DDL=("${BYTES_DDL[@]}"); run_new 0 2; red "an unlisted migration OLD lacks" "has no line in"
# R4's boot ran other migrations than the ones OLD lacks.
DROP=$BYTES boot_over $BYTES
DDL=(); run_new 0 2; red "R4's boot skipping a migration OLD lacks" "want exactly the ones NEW has and OLD lacks"
RAN=20991231000000 boot_over $BYTES
DDL=("${BYTES_DDL[@]}"); run_new 0 2; red "R4's boot running a migration not in its tree" "want exactly the ones NEW has and OLD lacks"
# OLD's schema_migrations never read.
boot_over
rm "$RUNNER_TEMP/migrations-old.txt"
DDL=(); run_new 0 2; red "OLD's migrations unread" "was not read before NEW's boot"
boot_over
DDL=()
run_new 2 2; red "R4 writing the decoy's chunks rows" "rows in chunks, want none"
run_new 0 0; red "a control that never served the decoy" "R4 (control) serves r4-decoy.md"
DDL=('CREATE INDEX public.x'); run_new 0 2; red "boot DDL" "boot DDL is not exactly"; DDL=()

# Halt: the decoy's rows move; the counts must match.
run_new 0 2 >/dev/null
moved=2
sql() { echo "$moved"; }
reset; hook_after_new_halt >/dev/null; clean "decoy move"
moved=1
reset; hook_after_new_halt >/dev/null; red "a partial decoy move" "want every row in chunks only"

# Phase 3: OLD twice, grants as booted, then revoked.
run_old() {
  local decoy_hits=$1 revoked=$2 text=${3:-} stale=${4:-0} raise=${5:-}
  BOOTED=$(probe_out "$decoy_hits" "app=ok maintenance=ok" "$text" "$stale")
  REVOKED=$(probe_out "$decoy_hits" "$revoked" "$text" "$stale")
  GRANTS=booted
  sql() {
    case $1 in
      REVOKE*) GRANTS=revoked ;;
      GRANT*) GRANTS=booted ;;
      *) echo 2 ;;
    esac
  }
  rpc() {
    if [ "$GRANTS" = revoked ]; then
      [ -z "$raise" ] || return 1
      echo "$REVOKED"
    else
      echo "$BOOTED"
    fi
  }
  reset
  hook_old_checks >/dev/null
  [ "$GRANTS" = booted ] || die "phase 3 left SELECT on chunks revoked"
}
run_old 0 "app=denied maintenance=denied"; clean "phase 3"
run_old 2 "app=denied maintenance=denied"; red "OLD serving the decoy (it read chunks)" "^negative: release-v0.108.0 (grants as booted) serves r4-decoy.md"
run_old 0 "app=ok maintenance=denied"; red "a revoke that does not bind the app login" "direct chunks read is 'app=ok maintenance=denied' (SELECT on chunks revoked)"
run_old 0 "app=denied maintenance=denied" "" 0 raise; red "a probe that raises with chunks revoked" "hits probe raised (SELECT on chunks revoked)"
run_old 0 "app=denied maintenance=denied" other-sum; red "a hit with other text" "1 of 2 points with R4's indexed text"
run_old 0 "app=denied maintenance=denied" "" 1; red "a stale hit" "want none stale"

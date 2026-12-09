#!/usr/bin/env bash
# test/scripts/rollback_compat_chunks_removal_test.sh
#
# Guards ci/rollback-compat/chunks-removal/hooks.sh, the R4 (Engram#2824)
# rollback checks. The run's verdict rests on these shell asserts, so each
# must go red on the failure it names: OLD serving the decoy whose points
# live only in `chunks` (it read chunks), a probe that raises or a revoke
# that does not bind, a hit with other text or flagged stale, R4 writing
# chunks rows, a control that never served the decoy, and boot DDL.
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
# Phase 1's end: whether OLD ran R3's link-key index rebuild (R4 carries it).
ddl_log_arm() { :; }
sql() { echo 0; }
hook_before_new
[ "$(cat "$RUNNER_TEMP/old-ran-r3.txt")" = 0 ] || die "hook_before_new did not record OLD's R3 migration count"
R3_DDL=('CREATE INDEX public.attachments_link_keys_stale_index' 'CREATE INDEX public.note_links_link_keys_stale_index'
  'DROP index public.attachments_link_keys_stale_index' 'DROP index public.note_links_link_keys_stale_index'
  'DROP index public.notes_link_keys_stale' 'DROP index public.notes_link_keys_stale_index')
# OLD before R3 (0.109.0 and older): R4's boot runs R3's rebuild.
run_new 0 2; red "a pre-R3 OLD with R4 booting no DDL" "boot DDL is not exactly R3's link-key"
DDL=("${R3_DDL[@]}"); run_new 0 2; clean "phase 2 over a pre-R3 OLD"; DDL=()
rm "$RUNNER_TEMP/old-ran-r3.txt"
run_new 0 2; red "an unknown R3 migration state" "could not tell whether"
# OLD is R3: no DDL at all.
echo 1 > "$RUNNER_TEMP/old-ran-r3.txt"
DDL=("${R3_DDL[@]}"); run_new 0 2; red "R3's rebuild over R3" "boot DDL is not exactly the GRANT baseline"; DDL=()
run_new 0 2; clean "phase 2"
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

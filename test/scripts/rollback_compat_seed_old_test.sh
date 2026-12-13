#!/usr/bin/env bash
# test/scripts/rollback_compat_seed_old_test.sh
#
# Guards seed_old_flag_era in ci/rollback-compat/folder-checks.sh: phase 1
# must leave OLD with folder_table and note_name closed and names on, as
# prod has them, before anything is seeded. With names off, NEW's first move
# of a folder with notes under it is refused (REST 503 folder_unavailable,
# rollback-compat run 48513961757), so the run went red on a seed artifact.
# The rpc, the REST seed and SQL are stubbed: no container, no database.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
. "$ROOT/ci/rollback-compat/folder-checks.sh"

API=http://rbc.invalid/api
STATE=/dev/null
FAILURES=$(mktemp)
trap 'rm -f "$FAILURES"' EXIT

val() { grep -oE "^$1=.*" <<<"$2" | tail -1 | cut -d= -f2-; }
fail() { echo "$1" >> "$FAILURES"; }
sql() { echo 0; }
python3() { :; }
die() { echo "FAIL: $*" >&2; exit 1; }

# The rpc output phase 1 reads, with KEY overridden to VALUE.
RPC_OUT=""
rpc() { echo "$RPC_OUT"; }
ledgers() {
  RPC_OUT="LEDGERS_DONE=true
NOTE_NAME_DONE=true
EXPLICIT_READS=true
MARKER_STOP=true
NAMES_ON=true"
  if [ $# -gt 0 ]; then RPC_OUT=$(sed "s/^$1=.*/$1=$2/" <<<"$RPC_OUT"); fi
}

# Runs seed_old_flag_era; $1 = want "ok" or the failure text to find.
check() {
  local label=$1 want=$2
  : > "$FAILURES"
  seed_old_flag_era OLD >/dev/null
  if [ "$want" = ok ]; then
    [ ! -s "$FAILURES" ] || die "$label: want no failure, got: $(cat "$FAILURES")"
  else
    grep -qF "$want" "$FAILURES" || die "$label: want a failure naming '$want', got: '$(cat "$FAILURES")'"
  fi
  echo "ok: $label"
}

ledgers
check "prod shape: every ledger closed, names on" ok

ledgers NAMES_ON false
check "names off fails before the seed" "does not read names"

ledgers NOTE_NAME_DONE false
check "note_name open fails" "note_name ledger did not close"

ledgers LEDGERS_DONE false
check "folder_table open fails" "folder_table ledger did not close"

ledgers NAMES_ON ""
check "no NAMES_ON line fails" "does not read names"

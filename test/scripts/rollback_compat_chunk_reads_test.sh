#!/usr/bin/env bash
# test/scripts/rollback_compat_chunk_reads_test.sh
#
# Guards ci/rollback-compat/chunk-reads/hooks.sh, the 0.107.0 -> 0.106.0
# rollback checks. Its negative (0.106.0 serves nothing for the note whose
# `chunks` rows were deleted) only proves 0.106.0 reads `chunks` if that note
# was servable before the delete, so the phase-2 control must cover it too.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export RUNNER_TEMP="$TMP" SHAPE=prod API=http://stub STATE="$TMP/state.json" FAULT=none

FAILS="$TMP/fails"
fail() { echo "$1" >> "$FAILS"; }
val() { grep -oE "^$1=.*" <<<"$2" | tail -1 | cut -d= -f2-; }
die() { echo "FAIL: $*" >&2; exit 1; }

. "$ROOT/ci/rollback-compat/chunk-reads/hooks.sh"

# The workflow's I/O, stubbed: no DDL, no ledger rows, REST and merges fine.
ddl_log_read() { : > "$RUNNER_TEMP/ddl.txt"; }
write_notes() { :; }
check_merges() { :; }
python3() { :; }
sql() { echo 0; }

INDEX=$'POINTS_READ=true\nWRITE_CHUNKS=true\nFLOOR=release-v0.101.1'
for p in chunks-alpha.md chunks-beta.md chunks-gone.md; do
  INDEX+=$'\n'"INDEXED $p id-$p chunks=1 points=1 same=true term=1"
  INDEX+=$'\n'"POINT $p pt-$p sum-$p"
done

# hits-probe.exs output with note $1 served as $2 hits (others: one each).
hits() {
  local p n
  for p in chunks-alpha.md chunks-beta.md chunks-gone.md; do
    n=1; [ "$p" = "$1" ] && n=$2
    echo "HITS $p points=1 hits=$n term=$n note_ids=$n chunks=$n"
    [ "$n" -eq 0 ] || echo "HIT $p pt-$p sum-$p"
  done
}

run_new() {
  : > "$FAILS"
  HITS_OUT=$(hits "$1" "$2")
  rpc() { case $1 in new-index.exs) echo "$INDEX" ;; hits-probe.exs) echo "$HITS_OUT" ;; esac; }
  hook_after_new_boot >/dev/null
}

run_new none 1
[ ! -s "$FAILS" ] || die "clean phase 2 reported: $(cat "$FAILS")"
echo "ok: clean phase 2 passes"

run_new chunks-alpha.md 0
grep -q 'control.*chunks-alpha.md' "$FAILS" || die "a kept note 0.107.0 does not serve passed the control"
echo "ok: control fails when 0.107.0 does not serve a kept note"

run_new chunks-gone.md 0
grep -q 'control.*chunks-gone.md' "$FAILS" \
  || die "the negative's note was never served on 0.107.0, yet the control passed (the negative would prove nothing)"
echo "ok: control fails when 0.107.0 does not serve the negative's note"

# Phase 3: 0.106.0 must serve the kept notes and nothing for the negative's.
run_old() {
  : > "$FAILS"
  HITS_OUT=$(hits chunks-gone.md "$1")
  rpc() { echo "$HITS_OUT"; }
  hook_old_checks >/dev/null
}
run_old 0
[ ! -s "$FAILS" ] || die "clean phase 3 reported: $(cat "$FAILS")"
echo "ok: clean phase 3 passes"

run_old 1
grep -q '^negative: 0.106.0 serves chunks-gone.md' "$FAILS" || die "0.106.0 serving the deleted chunks passed the negative"
echo "ok: negative fails when 0.106.0 serves the note without chunks rows"

#!/usr/bin/env bash
# ci/bin/wait-embedder with a fake curl, and its use in both Obsidian suites.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $1"; exit 1; }

mkdir "$TMP/bin"
cat > "$TMP/bin/curl" <<'SH'
#!/bin/sh
echo "$*" | head -1 >> "$CALLS"
[ "$(wc -l < "$CALLS")" -gt "$DOWN_FOR" ]
SH
chmod +x "$TMP/bin/curl"
run() { # <failed calls first> <max seconds>
  : > "$TMP/calls"
  PATH="$TMP/bin:$PATH" CALLS="$TMP/calls" DOWN_FOR="$1" WAIT_EMBEDDER_PAUSE=0.1 \
    "$ROOT/ci/bin/wait-embedder" http://embedder "$2" > "$TMP/out"
}

run 0 5 || fail "a working embedder passes"
run 3 5 || fail "an embedder that comes back is waited for"
[ "$(wc -l < "$TMP/calls")" = 4 ] || fail "it stops at the first embed"
run 0 180 && grep -q -- '--max-time 60 ' "$TMP/calls" || fail "one hung request cannot use up the whole wait"
if run 9999 1; then fail "a dead embedder fails"; fi
grep -q '^::error::' "$TMP/out" || fail "and says so"
echo "ok: waits for a restart, fails on a dead embedder"

grep -q 'ci/bin/wait-embedder http' "$ROOT/.github/workflows/verify.yml" &&
  grep -qF 'ci/bin/wait-embedder "$EMBEDDER_URL"' "$ROOT/.github/actions/obsidian-stack/action.yml" ||
  fail "both Obsidian suites use wait-embedder"
echo "ok: both Obsidian suites use it"

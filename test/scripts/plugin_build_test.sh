#!/usr/bin/env bash
# ci/bin/plugin-build with a fake bun, and its use wherever CI needs the plugin.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $1"; exit 1; }

mkdir -p "$TMP/home/.bun/bin" "$TMP/plugin"
echo '{}' > "$TMP/plugin/manifest.json"
cat > "$TMP/home/.bun/bin/bun" <<'SH'
#!/bin/sh
echo "$*" >> "$CALLS"
case "$1" in
  install) [ "$(grep -c '^install' "$CALLS")" -gt "$DOWN_FOR" ] ;;
  run) [ "$BUILDS" = no ] || touch main.js ;;
esac
SH
chmod +x "$TMP/home/.bun/bin/bun"
run() { # <failed installs first> <build writes main.js: yes|no> [flag]
  : > "$TMP/calls"
  HOME="$TMP/home" CALLS="$TMP/calls" DOWN_FOR="$1" BUILDS="$2" TAG_STATE_RETRY_SLEEP=0 \
    "$ROOT/ci/bin/plugin-build" "$TMP/plugin" http://registry ${3:+"$3"} > "$TMP/out" 2>&1
}

run 0 yes || fail "a working registry builds"
run 2 yes || fail "a registry that comes back is tried again"
[ "$(grep -c '^install' "$TMP/calls")" = 3 ] || fail "with 3 installs"
if run 9 yes; then fail "a dead registry fails"; fi
if grep -q '^run build' "$TMP/calls"; then fail "and builds nothing"; fi
echo "ok: retries the install, then fails"

touch "$TMP/plugin/main.js"
if run 0 no; then fail "an old main.js does not pass for a new build"; fi
run 0 no --deps-only || fail "--deps-only needs no build"
if grep -q '^run build' "$TMP/calls"; then fail "--deps-only does not build"; fi
echo "ok: only this run's main.js counts"

cd "$ROOT/.github"
[ "$(cat workflows/verify.yml actions/obsidian-stack/action.yml | grep -c 'if ci/bin/plugin-build plugin-src ')" = 2 ] ||
  fail "both Obsidian suites build through it and mark a failure"
if grep -n 'cd plugin-src && bun install\|^ *bun run build' workflows/verify.yml actions/obsidian-stack/action.yml; then
  fail "no second copy of the plugin build"
fi
[ "$(cat workflows/verify.yml actions/obsidian-crdt-tests/action.yml | grep -c "steps.plugin.outcome == 'success'")" = 2 ] ||
  fail "no Obsidian test runs without a plugin"
echo "ok: both Obsidian suites use it"

#!/usr/bin/env bash
# test/scripts/kwsearch_arm64_cache_test.sh
#
# Guards ci/bin/kwsearch-arm64's toolchain cleanup. It removes older Zig
# installs ($HOME/.cache/engram-zig-<version>) so a version bump does not
# leave the old one behind. Zig's own cache (ZIG_GLOBAL_CACHE_DIR) lives
# beside them; the cleanup must never take it: two `heavy` runners share one
# VM's $HOME, and deleting the cache under a concurrent link fails that job.
#
# Stubs rustup, zig and cargo on PATH; no network, no build.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

SCRIPT="$ROOT/ci/bin/kwsearch-arm64"
ZIG_VERSION=$(sed -n 's/^ZIG_VERSION=//p' "$SCRIPT")
ZIGBUILD_VERSION=$(sed -n 's/^ZIGBUILD_VERSION=//p' "$SCRIPT")

export HOME="$TMP/home"
CACHE="$HOME/.cache"
mkdir -p "$TMP/bin" "$CACHE/engram-zig-$ZIG_VERSION" \
  "$CACHE/engram-cargo-zigbuild-$ZIGBUILD_VERSION/bin" \
  "$CACHE/engram-zig-0.0.1" "$CACHE/engram-zig-cache"
touch "$CACHE/engram-zig-cache/in-use"

stub() { printf '#!/bin/sh\n%s\n' "$2" > "$1"; chmod +x "$1"; }
stub "$TMP/bin/rustup" 'echo aarch64-unknown-linux-gnu'
stub "$CACHE/engram-zig-$ZIG_VERSION/zig" 'echo 0'
stub "$CACHE/engram-cargo-zigbuild-$ZIGBUILD_VERSION/bin/cargo-zigbuild" 'exit 0'
# The build itself is out of scope: stop the script there.
stub "$TMP/bin/cargo" 'exit 3'

PATH="$TMP/bin:$PATH" bash "$SCRIPT" "$TMP/out" >/dev/null 2>&1 || true

[ -d "$CACHE/engram-zig-$ZIG_VERSION" ] || fail "the current Zig install was removed"
[ ! -e "$CACHE/engram-zig-0.0.1" ] || fail "an old Zig install was kept"
[ -e "$CACHE/engram-zig-cache/in-use" ] || fail "the cleanup removed Zig's global cache"

echo "kwsearch_arm64_cache_test: ok"

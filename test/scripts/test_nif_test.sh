#!/usr/bin/env bash
# Guards ci/bin/test-nif: the :test build's own NIF survives the shared
# priv/native cache, and every job that restores that cache puts it back.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WF="${VERIFY_WF:-$ROOT/.github/workflows/verify.yml}"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fail=0
ok() { if "${@:2}"; then echo "ok: $1"; else echo "FAIL: $1"; fail=1; fi; }

cd "$T"; mkdir -p priv/native priv-test/native _build/test
"$ROOT/ci/bin/test-nif" restore priv >/dev/null
ok "restore without a kept library changes nothing" test ! -e priv/native/engram_native.so
echo dev > priv/native/engram_native.so
echo test > priv-test/native/engram_native.so
touch -d @1700000000 priv-test/native/engram_native.so
"$ROOT/ci/bin/test-nif" save priv-test
rm -rf priv-test
"$ROOT/ci/bin/test-nif" restore priv
ok "restore puts :test's library over :dev's" grep -qx test priv/native/engram_native.so
ok "its mtime is kept" test "$(stat -c %Y priv/native/engram_native.so)" = 1700000000

restores=$(grep -c 'key: ${{ needs.prebuild-mix.outputs.build-test-key }}' "$WF" || true)
puts=$(grep -c 'run: ci/bin/test-nif restore priv$' "$WF" || true)
ok "each of the $restores jobs restoring the :test cache puts it back ($puts)" test "$restores" = "$puts"
ok "prebuild-mix saves it" grep -q 'ci/bin/test-nif save "$RUNNER_TEMP/priv-test"' "$WF"
ok "prebuild-mix starts from it" grep -q 'ci/bin/test-nif restore "$RUNNER_TEMP/priv-test"' "$WF"
exit "$fail"

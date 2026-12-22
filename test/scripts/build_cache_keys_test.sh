#!/usr/bin/env bash
# Guards ci/bin/build-cache-keys: a prefix restore may only reuse _build caches
# saved from main or the caller's own branch (#2827).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
fail=0
run() { # event ref head_ref -> output file contents
  local out; out="$(mktemp)"
  GITHUB_OUTPUT="$out" BEAM=otp27 LOCK_HASH=abc SHA=sha1 EVENT_NAME="$1" REF_NAME="$2" HEAD_REF="${3:-}" \
    "$ROOT/ci/bin/build-cache-keys"
  cat "$out"; rm -f "$out"
}
check() { if ! grep -qxF -- "$2" <<<"$1"; then echo "FAIL: missing line: $2"; fail=1; fi; }
nocheck() { if grep -qF -- "$2" <<<"$1"; then echo "FAIL: unexpected: $2"; fail=1; fi; }

m="$(run push main)"
check "$m" "build-test=mix-build-test-v2-otp27-abc-main-sha1"
check "$m" "mix-build-test-v2-otp27-abc-main-"

check "$(run schedule main)" "build-test=mix-build-test-v2-otp27-abc-main-sha1"

pr="$(run pull_request 123/merge feat/x)"
nocheck "$pr" "-main-sha1"
check "$pr" "mix-build-test-v2-otp27-abc-main-"
own="$(printf '%s' feat/x | sha1sum | cut -c1-12)"
check "$pr" "build-dev=mix-build-dev-v2-otp27-abc-b${own}-sha1"
check "$pr" "mix-build-dev-v2-otp27-abc-b${own}-"

# A PR branch literally named main must not get main's scope.
fk="$(run pull_request 9/merge main)"
nocheck "$fk" "build-test=mix-build-test-v2-otp27-abc-main-"

# Never emit a bare lockfile-wide prefix (the cross-branch hole).
for o in "$m" "$pr" "$fk"; do
  if grep -qxE 'mix-build-(dev|test)-v2-otp27-abc-' <<<"$o"; then echo "FAIL: unscoped prefix"; fail=1; fi
done
[ "$fail" = 0 ] && echo "build_cache_keys_test: ok"
exit "$fail"

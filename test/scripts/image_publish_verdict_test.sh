#!/usr/bin/env bash
# Guards ci/bin/image-publish-verdict: deploy-prod.yml may pin a release only
# once the amd64+arm64 index is in ECR, never on a mirror skipped because the
# arm64 leg failed.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
fail=0
S=completed/success K=completed/skipped F=completed/failure P=in_progress/
expect() { # want build arm mirror
  local got; got="$(bash "$ROOT/ci/bin/image-publish-verdict" "$2" "$3" "$4")"
  if [ "$got" != "$1" ]; then echo "FAIL: ($2|$3|$4) -> $got, want $1"; fail=1; fi
}
expect ok   "$S" "$S" "$S"   # normal deployable merge
expect ok   "$S" "$S" "$K"   # image already existed, nothing to mirror
expect fail "$S" "$F" "$K"   # arm64 failed: mirror skipped, ECR has nothing
expect fail "$S" "$S" "$F"   # mirror itself failed
expect wait "$S" "$P" ""     # arm64 still building
expect wait "$S" "$S" "$P"   # mirror running
expect wait "$S" "$S" ""     # mirror not created yet
expect wait "$P" "" ""       # build running
expect wait "" "" ""         # jobs not created yet
expect fail "$K" "$S" "$K"   # build skipped: wrong run or upstream failure
expect fail "$F" "$S" "$K"
expect ok   "$S" "" "$S"     # run from before publish-image-arm64 existed
expect ok   "$S" "" "$K"
[ "$fail" = 0 ] && echo "image_publish_verdict_test: ok"
exit "$fail"

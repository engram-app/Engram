#!/usr/bin/env bash
# Guards ci/bin/image-build-decision (build / reuse / skip):
#   * a rerun never rebuilds a sha tag attempt 1 already pushed, even when
#     the VERSION tag is missing (VERSION now appears only after the
#     multi-arch join, so it is missing after any failed first attempt);
#   * that rerun still publishes (`reuse`, so mirror-image-to-ecr runs), even
#     when a parent imaged since leaves nothing deployable in the diff;
#   * a GHCR read error on a rerun fails the job instead of rebuilding over
#     a sha tag prod may have pinned;
#   * a CI/docs-only merge never builds, VERSION tag or not.
# `docker` is a stub; no registry is touched.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0

mkdir -p "$T/bin"
# A ref exists when $EXISTING (space separated) lists it.
cat > "$T/bin/docker" <<'EOF'
#!/usr/bin/env bash
[ "$1 $2" = "manifest inspect" ] || { echo "stub: unexpected docker $*" >&2; exit 2; }
[ -z "${GHCR_DOWN:-}" ] || { echo "Get \"https://ghcr.io/v2/\": net/http: TLS handshake timeout" >&2; exit 1; }
for r in $EXISTING; do [ "$r" = "$3" ] && { echo '{}'; exit 0; }; done
echo "no such manifest: $3" >&2
exit 1
EOF
chmod +x "$T/bin/docker"

IMG=ghcr.io/org/engram
check() { # name want attempt deployable existing-refs [ghcr-down]
  local got
  got=$(PATH="$T/bin:$PATH" DECISION_RETRY_SLEEP=0 GHCR_DOWN="${6:-}" GHCR_IMAGE=$IMG SHA_SHORT=abc1234 VERSION=1.6.0 \
    RUN_ATTEMPT="$3" DEPLOYABLE="$4" EXISTING="$5" \
    bash "$ROOT/ci/bin/image-build-decision" 2>/dev/null) || got="error"
  if [ "$got" = "$2" ]; then echo "ok   $1"; else echo "FAIL $1: got '$got', want '$2'"; fail=1; fi
}

check "first attempt, deployable"                    build 1 lib/x.ex "$IMG:1.6.0"
check "first attempt, deployable, new version"       build 1 lib/x.ex ""
check "rerun, sha pushed, version tag present"       reuse 2 lib/x.ex "$IMG:1.6.0 $IMG:abc1234"
check "rerun, sha pushed, version tag missing"       reuse 2 lib/x.ex "$IMG:abc1234"
check "rerun, sha pushed, parent imaged since"       reuse 2 ""       "$IMG:abc1234"
check "rerun, attempt 1 died before the push"        build 2 lib/x.ex "$IMG:1.6.0"
check "rerun, GHCR unreadable: fail, never rebuild"  error 2 lib/x.ex "$IMG:abc1234" down
check "docs-only, version tag present"               skip  1 ""       "$IMG:1.6.0"
check "docs-only, version tag missing"               skip  1 ""       ""

# mirror-image-to-ecr must key on the decision (build or reuse), not on the
# deployable diff: a reuse with an empty diff still owes ECR the index.
gate=$(awk '/^  mirror-image-to-ecr:/{f=1} f&&/^    if:/{g=1;next} g&&/^    [a-z-]+:/{exit} g' "$ROOT/.github/workflows/verify.yml")
if ! grep -q "needs.build-and-publish-image.outputs.publish == 'true'" <<<"$gate" || grep -q 'outputs.deployable' <<<"$gate"; then
  echo "FAIL mirror-image-to-ecr gate does not key on outputs.publish:"; echo "$gate" | sed 's/^/    /'; fail=1
else echo "ok   mirror gate keys on outputs.publish"; fi

exit "$fail"

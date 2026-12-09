#!/usr/bin/env bash
# Guards ci/bin/image-build-decision (build-and-publish-image build vs skip):
#   * a rerun never rebuilds a sha tag attempt 1 already pushed, even when
#     the VERSION tag is missing (VERSION now appears only after the
#     multi-arch join, so it is missing after any failed first attempt);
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
for r in $EXISTING; do [ "$r" = "$3" ] && { echo '{}'; exit 0; }; done
exit 1
EOF
chmod +x "$T/bin/docker"

IMG=ghcr.io/org/engram
check() { # name want attempt deployable existing-refs
  local got
  got=$(PATH="$T/bin:$PATH" GHCR_IMAGE=$IMG SHA_SHORT=abc1234 VERSION=1.6.0 \
    RUN_ATTEMPT="$3" DEPLOYABLE="$4" EXISTING="$5" \
    bash "$ROOT/ci/bin/image-build-decision" 2>/dev/null) || got="error"
  if [ "$got" = "$2" ]; then echo "ok   $1"; else echo "FAIL $1: got '$got', want '$2'"; fail=1; fi
}

check "first attempt, deployable"                    build 1 lib/x.ex "$IMG:1.6.0"
check "first attempt, deployable, new version"       build 1 lib/x.ex ""
check "rerun, sha pushed, version tag present"       skip  2 lib/x.ex "$IMG:1.6.0 $IMG:abc1234"
check "rerun, sha pushed, version tag missing"       skip  2 lib/x.ex "$IMG:abc1234"
check "rerun, attempt 1 died before the push"        build 2 lib/x.ex "$IMG:1.6.0"
check "docs-only, version tag present"               skip  1 ""       "$IMG:1.6.0"
check "docs-only, version tag missing"               skip  1 ""       ""

exit "$fail"

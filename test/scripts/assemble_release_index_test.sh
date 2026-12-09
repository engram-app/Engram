#!/usr/bin/env bash
# Guards ci/bin/assemble-release-index, the GHCR half of mirror-image-to-ecr:
#   * a rerun whose build step skipped (amd64 digest empty) still assembles
#     the index from the amd64 manifest already under the sha tag, so ECR is
#     not left without the image while deploy-prod reads the run as published;
#   * an older commit whose arm64 leg finished last never drags `latest` and
#     the version tag back behind a newer commit.
# `docker` and `gh` are stubs; no registry is touched.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0

A=sha256:$(printf 'a%.0s' {1..64})   # amd64 manifest
B=sha256:$(printf 'b%.0s' {1..64})   # arm64 manifest
C=sha256:$(printf 'c%.0s' {1..64})   # an older amd64 manifest
D=sha256:$(printf 'd%.0s' {1..64})   # a rebuilt, non-identical arm64 manifest
IMG=ghcr.io/org/engram
NEW=1111111111111111111111111111111111111111
OLD=0000000000000000000000000000000000000000

mkdir -p "$T/bin"
# Registry state lives in files under $T/reg named after the ref:
#   <ref>.raw     raw manifest JSON   <ref>.digest  top-level digest
#   <ref>.image   `--format {{json .Image}}` output
# Each digest's platform is in $T/arch/<digest>.
cat > "$T/bin/docker" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
key() { printf '%s' "$1" | tr '/:@' '___'; }
[ "$1 $2" = "buildx imagetools" ] || { echo "stub: unexpected docker $*" >&2; exit 2; }
shift 2
case "$1" in
  inspect)
    ref="$2"; f="$REG/$(key "$ref")"
    [ -f "$f.raw" ] || { echo "stub: $ref: not found" >&2; exit 1; }
    case "${3:-}" in
      --raw) cat "$f.raw" ;;
      --format) cat "$f.image" 2>/dev/null || echo '{}' ;;
      "") printf 'Name: %s\nMediaType: x\nDigest: %s\n' "$ref" "$(cat "$f.digest")" ;;
    esac ;;
  create)
    shift; tags=(); srcs=()
    while [ $# -gt 0 ]; do
      case "$1" in --tag) tags+=("$2"); shift 2 ;; *) srcs+=("$1"); shift ;; esac
    done
    echo "create ${tags[*]}" >> "$REG/create.log"
    if [ "${#srcs[@]}" = 1 ] && [ -f "$REG/$(key "${srcs[0]}").raw" ]; then
      # One existing index by tag: copied as-is, like the real imagetools.
      raw=$(cat "$REG/$(key "${srcs[0]}").raw")
    else
      ents=(); for s in "${srcs[@]}"; do
        d="${s##*@}"; ents+=("{\"digest\":\"$d\",\"platform\":{\"os\":\"linux\",\"architecture\":\"$(cat "$ARCH/$d")\"}}")
      done
      raw="{\"manifests\":[$(IFS=,; echo "${ents[*]}")]}"
    fi
    for t in "${tags[@]}"; do
      printf '%s' "$raw" > "$REG/$(key "$t").raw"
      echo sha256:index > "$REG/$(key "$t").digest"
      echo "{\"linux/amd64\":{\"config\":{\"Env\":[\"RELEASE_SHA=$GITHUB_SHA\"]}}}" > "$REG/$(key "$t").image"
    done ;;
esac
EOF
cat > "$T/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$REG/gh.log"
[ -n "${FAKE_COMPARE:-}" ] || exit 1
echo "$FAKE_COMPARE"
EOF
chmod +x "$T/bin/docker" "$T/bin/gh"

key() { printf '%s' "$1" | tr '/:@' '___'; }
single() { # ref digest release-sha
  local f="$REG/$(key "$1")"
  echo '{"mediaType":"application/vnd.oci.image.manifest.v1+json","config":{},"layers":[]}' > "$f.raw"
  echo "$2" > "$f.digest"
  echo "{\"architecture\":\"amd64\",\"config\":{\"Env\":[\"PATH=/x\",\"RELEASE_SHA=$3\"]}}" > "$f.image"
}
index() { # ref release-sha digest:arch...
  local f="$REG/$(key "$1")" sha="$2" list=() p d a; shift 2
  for p in "$@"; do d="${p%:*}"; a="${p##*:}"; list+=("{\"digest\":\"$d\",\"platform\":{\"os\":\"linux\",\"architecture\":\"$a\"}}"); done
  echo "{\"manifests\":[$(IFS=,; echo "${list[*]}")]}" > "$f.raw"
  echo sha256:index > "$f.digest"
  echo "{\"linux/amd64\":{\"config\":{\"Env\":[\"RELEASE_SHA=$sha\"]}}}" > "$f.image"
}
fresh() {
  export REG="$T/reg.$RANDOM$RANDOM" ARCH="$T/arch"
  mkdir -p "$REG" "$ARCH"
  echo amd64 > "$ARCH/$A"; echo arm64 > "$ARCH/$B"; echo amd64 > "$ARCH/$C"
  : > "$REG/create.log"; : > "$REG/gh.log"
}
run() { # amd64-digest arm64-digest -> exit status
  PATH="$T/bin:$PATH" GHCR_IMAGE=$IMG SHA_SHORT=1111111 VERSION=1.2.3 \
    AMD64_DIGEST="$1" ARM64_DIGEST="$2" GITHUB_SHA=$NEW GITHUB_REPOSITORY=org/engram \
    bash "$ROOT/ci/bin/assemble-release-index" > "$REG/out" 2>&1
}
not() { ! "$@"; }
check() { # name condition...
  local name="$1"; shift
  if ! "$@"; then echo "FAIL: $name"; sed 's/^/    /' "$REG/out" "$REG/create.log"; fail=1; fi
}
platforms() { jq -r '[.manifests[] | "\(.platform.architecture)=\(.digest)"] | sort | join(",")' "$REG/$(key "$1").raw"; }
moved() { grep -q "$IMG:latest" "$REG/create.log" && grep -q "$IMG:1.2.3" "$REG/create.log"; }

# 1. Normal first attempt: index under all three tags, latest was the parent.
fresh; single "$IMG:latest" "$C" "$OLD"; export FAKE_COMPARE=ahead
check "normal publish succeeds" run "$A" "$B"
check "normal publish: sha tag is amd64+arm64" [ "$(platforms "$IMG:1111111")" = "amd64=$A,arm64=$B" ]
check "normal publish moves latest + version" moved

# 2. Rerun after the arm64 leg failed: build skipped (no amd64 digest), the
#    sha tag holds attempt 1's single amd64 manifest.
fresh; single "$IMG:1111111" "$A" "$NEW"; single "$IMG:latest" "$A" "$NEW"; export FAKE_COMPARE=identical
check "rerun with skipped build succeeds" run "" "$B"
check "rerun with skipped build: index joins attempt 1's amd64" [ "$(platforms "$IMG:1111111")" = "amd64=$A,arm64=$B" ]

# 3. Rerun after the ECR copy failed: the sha tag is already the index.
fresh; index "$IMG:1111111" "$NEW" "$A:amd64" "$B:arm64"; index "$IMG:latest" "$NEW" "$A:amd64" "$B:arm64"
check "rerun on an existing index succeeds" run "" "$B"
check "rerun on an existing index: same two children" [ "$(platforms "$IMG:1111111")" = "amd64=$A,arm64=$B" ]

# 3b. Full rerun of a run that already published: the arm64 leg rebuilt and
#     pushed a different digest. The sha tag (pinned by digest in prod's task
#     def, mirrored to ECR) must not move to a new, unproven index: the old
#     one would go untagged and ECR expires untagged images after 7 days.
fresh; index "$IMG:1111111" "$NEW" "$A:amd64" "$B:arm64"; index "$IMG:latest" "$NEW" "$A:amd64" "$B:arm64"
check "rerun with a rebuilt arm64 succeeds" run "" "$D"
check "rerun with a rebuilt arm64 keeps the published index" [ "$(platforms "$IMG:1111111")" = "amd64=$A,arm64=$B" ]
check "rerun with a rebuilt arm64 does not rewrite the sha tag" not grep -q "$IMG:1111111" "$REG/create.log"

# 3c. The sha tag is already a complete index but this attempt hands in an
#     amd64 digest anyway (a rebuild after a misread, or a mirror-only rerun).
#     The published index is the one prod resolved; never re-join over it.
fresh; index "$IMG:1111111" "$NEW" "$A:amd64" "$B:arm64"; index "$IMG:latest" "$NEW" "$A:amd64" "$B:arm64"
echo amd64 > "$ARCH/$C"; echo arm64 > "$ARCH/$D"
check "existing index with a fresh amd64 digest succeeds" run "$C" "$D"
check "existing index with a fresh amd64 digest is kept" [ "$(platforms "$IMG:1111111")" = "amd64=$A,arm64=$B" ]

# 4. An older commit's mirror finishing after a newer one's.
fresh; index "$IMG:latest" "$OLD" "$C:amd64" "$B:arm64"; export FAKE_COMPARE=behind
check "older commit still publishes its sha tag" run "$A" "$B"
check "older commit: sha tag is multi-arch" [ "$(platforms "$IMG:1111111")" = "amd64=$A,arm64=$B" ]
check "older commit leaves latest + version alone" not moved

# 5. latest carries no RELEASE_SHA (first multi-arch publish): move it.
fresh; single "$IMG:latest" "$C" ""; unset FAKE_COMPARE
check "unknown latest: publish succeeds" run "$A" "$B"
check "unknown latest is moved" moved

# 6. Input validation.
fresh; check "malformed arm64 digest fails" not run "$A" "sha256:nope"
fresh; check "no amd64 digest and no sha tag fails" not run "" "$B"
fresh; index "$IMG:1111111" "$NEW" "$B:arm64"
check "sha tag index without amd64 fails" not run "" "$B"

# 7. The build job must not tag latest or the version itself: it pushes the
#    amd64 half only, so those tags would be single-arch until (or, if the
#    arm64 leg fails, forever after) the mirror runs, and an older commit
#    whose build lands after a newer one's would move latest back before
#    this script's forward-only check ever sees it.
tags_block=$(awk '/echo "tags<<EOF"/{f=1;next} f&&/echo "EOF"/{exit} f' "$ROOT/.github/workflows/verify.yml")
if [ -z "$tags_block" ] || grep -Eq ':latest|:\$\{VERSION\}' <<<"$tags_block"; then
  echo "FAIL: build-and-publish-image tags latest/VERSION (or block not found):"; echo "$tags_block" | sed 's/^/    /'; fail=1
fi

[ "$fail" = 0 ] && echo "assemble_release_index_test: ok"
exit "$fail"

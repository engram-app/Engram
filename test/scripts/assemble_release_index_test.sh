#!/usr/bin/env bash
# Guards ci/bin/assemble-release-index, the single writer of the GHCR release
# tags (Engram#2867):
#   * the sha tag is written once, from the two digests, and never moved: a
#     rerun with rebuilt digests reuses the published index;
#   * it refuses to overwrite a sha tag that is not amd64+arm64, and refuses
#     to guess when GHCR is unreadable (the two-writer design re-joined over
#     both, orphaning the index prod pinned by digest);
#   * an older commit finishing last never drags `latest` / VERSION back,
#     and reports is_latest=false so bump-staging does not pin staging back
#     to it (an old run's rerun, or arm64 legs finishing out of order).
# `docker` and `gh` are stubs; no registry is touched.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0

A=sha256:$(printf 'a%.0s' {1..64})   # amd64 manifest
B=sha256:$(printf 'b%.0s' {1..64})   # arm64 manifest
C=sha256:$(printf 'c%.0s' {1..64})   # a rebuilt amd64 manifest
D=sha256:$(printf 'd%.0s' {1..64})   # a rebuilt arm64 manifest
IMG=ghcr.io/org/engram
NEW=1111111111111111111111111111111111111111
OLD=0000000000000000000000000000000000000000
NEWER=2222222222222222222222222222222222222222

mkdir -p "$T/bin"
# Registry state lives in files under $T/reg named after the ref:
#   <ref>.raw     raw manifest JSON   <ref>.digest  top-level digest
#   <ref>.image   `--format {{json .Image}}` output
# Each digest's platform is in $T/arch/<digest>.
cat > "$T/bin/docker" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
key() { printf '%s' "$1" | tr '/:@' '___'; }
# GHCR_DOWN fails reads only, so a writer that guesses "absent" still writes.
case "$1 $2 ${3:-}" in "manifest inspect "*|"buildx imagetools inspect")
  [ -z "${GHCR_DOWN:-}" ] || { echo "Get \"https://ghcr.io/v2/\": net/http: TLS handshake timeout" >&2; exit 1; } ;;
esac
if [ "$1 $2" = "manifest inspect" ]; then
  [ -f "$REG/$(key "$3").raw" ] && { cat "$REG/$(key "$3").raw"; exit 0; }
  echo "no such manifest: $3" >&2; exit 1
fi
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
  echo amd64 > "$ARCH/$A"; echo arm64 > "$ARCH/$B"; echo amd64 > "$ARCH/$C"; echo arm64 > "$ARCH/$D"
  : > "$REG/create.log"; : > "$REG/gh.log"
}
run() { # amd64-digest arm64-digest -> exit status
  : > "$REG/gh_output"
  PATH="$T/bin:$PATH" TAG_STATE_RETRY_SLEEP=0 GITHUB_OUTPUT="$REG/gh_output" GHCR_IMAGE=$IMG SHA_SHORT=1111111 VERSION=1.2.3 \
    AMD64_DIGEST="$1" ARM64_DIGEST="$2" GITHUB_SHA=$NEW GITHUB_REPOSITORY=org/engram \
    bash "$ROOT/ci/bin/assemble-release-index" > "$REG/out" 2>&1
}
not() { ! "$@"; }
check() { # name condition...
  local name="$1"; shift
  if ! "$@"; then echo "FAIL: $name"; sed 's/^/    /' "$REG/out" "$REG/create.log"; fail=1; fi
}
platforms() { jq -r '[.manifests[] | "\(.platform.architecture)=\(.digest)"] | sort | join(",")' "$REG/$(key "$1").raw"; }
is_latest() { [ "$(grep '^is_latest=' "$REG/gh_output" | tail -n1)" = "is_latest=$1" ]; }
moved() { grep -q "$IMG:latest" "$REG/create.log" && grep -q "$IMG:1.2.3" "$REG/create.log"; }

# 1. Normal publish: the join writes the sha tag, then latest + version.
fresh; index "$IMG:latest" "$OLD" "$C:amd64" "$D:arm64"; export FAKE_COMPARE=ahead
check "normal publish succeeds" run "$A" "$B"
check "normal publish: sha tag is amd64+arm64" [ "$(platforms "$IMG:1111111")" = "amd64=$A,arm64=$B" ]
check "normal publish moves latest + version" moved
check "normal publish: latest is the same index" [ "$(platforms "$IMG:latest")" = "amd64=$A,arm64=$B" ]
check "normal publish reports is_latest=true" is_latest true

# 2. Rerun after the ECR copy or staging bump failed: build reused (no
#    amd64 digest), the sha tag is already the index.
fresh; index "$IMG:1111111" "$NEW" "$A:amd64" "$B:arm64"; index "$IMG:latest" "$NEW" "$A:amd64" "$B:arm64"
check "reuse of a published index succeeds" run "" "$D"
check "reuse keeps the published index" [ "$(platforms "$IMG:1111111")" = "amd64=$A,arm64=$B" ]
check "reuse while still latest reports is_latest=true" is_latest true

# 3. Rerun that rebuilt both halves to new digests: the sha tag (pinned by
#    digest in prod's task def, mirrored to ECR) must not move.
fresh; index "$IMG:1111111" "$NEW" "$A:amd64" "$B:arm64"; index "$IMG:latest" "$NEW" "$A:amd64" "$B:arm64"
check "rebuilt digests succeed" run "$C" "$D"
check "rebuilt digests keep the published index" [ "$(platforms "$IMG:1111111")" = "amd64=$A,arm64=$B" ]
check "rebuilt digests never rewrite the sha tag" not grep -q "$IMG:1111111" "$REG/create.log"

# 4. A sha tag that is not amd64+arm64 is refused, not overwritten.
fresh; single "$IMG:1111111" "$A" "$NEW"
check "single-arch sha tag fails" not run "$A" "$B"
check "single-arch sha tag is not overwritten" [ ! -s "$REG/create.log" ]

# 5. GHCR unreadable: fail, never guess "absent" and write.
fresh; export GHCR_DOWN=1
check "unreadable GHCR fails" not run "$A" "$B"
check "unreadable GHCR writes nothing" [ ! -s "$REG/create.log" ]
unset GHCR_DOWN

# 6. An older commit's join finishing after a newer one's.
fresh; index "$IMG:latest" "$OLD" "$C:amd64" "$D:arm64"; export FAKE_COMPARE=behind
check "older commit still publishes its sha tag" run "$A" "$B"
check "older commit: sha tag is multi-arch" [ "$(platforms "$IMG:1111111")" = "amd64=$A,arm64=$B" ]
check "older commit leaves latest + version alone" not moved
check "older commit reports is_latest=false (no staging bump)" is_latest false

# 6b. Rerun of an old, fully published commit after newer ones moved latest:
#     must not pin staging back to it.
fresh; index "$IMG:1111111" "$NEW" "$A:amd64" "$B:arm64"; index "$IMG:latest" "$NEWER" "$C:amd64" "$D:arm64"
export FAKE_COMPARE=behind
check "old rerun succeeds" run "" "$D"
check "old rerun reports is_latest=false" is_latest false

# 7. latest carries no RELEASE_SHA (first multi-arch publish): move it.
fresh; single "$IMG:latest" "$C" ""; unset FAKE_COMPARE
check "unknown latest: publish succeeds" run "$A" "$B"
check "unknown latest is moved" moved
check "unknown latest reports is_latest=true" is_latest true

# 8. Input validation.
fresh; check "malformed arm64 digest fails" not run "$A" "sha256:nope"
fresh; check "no amd64 digest and no sha tag fails" not run "" "$B"

# 9. bump-staging re-reads `latest` right before it writes the bump PR
#    (ci/bin/owns-latest). The join's is_latest can be stale: "Re-run failed
#    jobs" on bump-staging reuses the join's old output after newer commits
#    moved latest, and an older join that won can still bump after a newer
#    one. Shares the RELEASE_SHA read with assemble-release-index.
owns() { # -> exit status; owns=... in $REG/gh_output
  : > "$REG/gh_output"
  PATH="$T/bin:$PATH" TAG_STATE_RETRY_SLEEP=0 GITHUB_OUTPUT="$REG/gh_output" GHCR_IMAGE=$IMG GITHUB_SHA=$NEW \
    bash "$ROOT/ci/bin/owns-latest" > "$REG/out" 2>&1
}
owns_is() { [ "$(grep '^owns=' "$REG/gh_output" | tail -n1)" = "owns=$1" ]; }
fresh; index "$IMG:latest" "$NEW" "$A:amd64" "$B:arm64"
check "owns-latest: this commit on latest succeeds" owns
check "owns-latest: this commit on latest reports owns=true" owns_is true
fresh; index "$IMG:latest" "$NEWER" "$C:amd64" "$D:arm64"
check "owns-latest: newer commit on latest succeeds" owns
check "owns-latest: newer commit on latest reports owns=false" owns_is false
fresh; index "$IMG:latest" "$NEW" "$A:amd64" "$B:arm64"; export GHCR_DOWN=1
check "owns-latest: unreadable GHCR fails, never guesses" not owns
check "owns-latest: unreadable GHCR writes no owns" not owns_is true
unset GHCR_DOWN
fresh; single "$IMG:latest" "$C" ""
check "owns-latest: latest without RELEASE_SHA fails" not owns

# 10. One GHCR read-retry loop (ci/bin/ghcr-retry.sh), shared by every
#     registry reader, so the try count, sleep knob and warning cannot drift.
fresh
flaky() { # fails until the 3rd call
  local n; n=$(( $(cat "$REG/calls" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$REG/calls"
  [ "$n" -ge 3 ] && echo answer
}
down() { echo x >> "$REG/calls"; return 1; }
retry_ok() {
  ( TAG_STATE_RETRY_SLEEP=0; . "$ROOT/ci/bin/ghcr-retry.sh" && ghcr_retry ref flaky ) > "$REG/out" 2>&1 \
    && [ "$(cat "$REG/calls")" = 3 ] && grep -qx answer "$REG/out"
}
retry_gives_up() {
  rm -f "$REG/calls"
  ! ( TAG_STATE_RETRY_SLEEP=0; . "$ROOT/ci/bin/ghcr-retry.sh" && ghcr_retry ref down ) > "$REG/out" 2>&1 \
    && [ "$(wc -l < "$REG/calls")" = 3 ] && [ "$(grep -c '::warning::reading ref failed' "$REG/out")" = 3 ]
}
check "ghcr_retry succeeds on the 3rd try and prints the answer" retry_ok
check "ghcr_retry gives up after 3 tries, warning each time" retry_gives_up
for s in ghcr-tag-state latest-release-sha; do
  check "$s uses the shared ghcr_retry loop" grep -q 'ghcr_retry ' "$ROOT/ci/bin/$s"
  check "$s has no retry loop of its own" not grep -q 'for i in 1 2 3' "$ROOT/ci/bin/$s"
done

[ "$fail" = 0 ] && echo "assemble_release_index_test: ok"
exit "$fail"

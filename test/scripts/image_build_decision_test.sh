#!/usr/bin/env bash
# Guards the single-writer release publish (Engram#2867):
#   * ci/bin/image-build-decision: a published sha tag is reused on ANY
#     attempt, a CI/docs-only merge skips, an unreadable GHCR only fails when
#     it would turn a needed publish into a skip;
#   * verify.yml shape: the amd64 build pushes by digest with no tags, and
#     the staging bump runs after the join, never inside the build job.
# The shape checks fail on the two-writer design this replaced.
# `docker` is a stub; no registry is touched.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WF="$ROOT/.github/workflows/verify.yml"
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
check() { # name want deployable existing-refs [ghcr-down]
  local got
  got=$(PATH="$T/bin:$PATH" TAG_STATE_RETRY_SLEEP=0 GHCR_DOWN="${5:-}" GHCR_IMAGE=$IMG SHA_SHORT=abc1234 \
    DEPLOYABLE="$3" EXISTING="$4" bash "$ROOT/ci/bin/image-build-decision" 2>/dev/null) || got="error"
  if [ "$got" = "$2" ]; then echo "ok   $1"; else echo "FAIL $1: got '$got', want '$2'"; fail=1; fi
}

check "deployable, nothing published"                build lib/x.ex ""
check "deployable, VERSION tag already published"    build lib/x.ex "$IMG:1.6.0"
check "sha tag published: reuse, never rebuild"      reuse lib/x.ex "$IMG:abc1234"
check "sha tag published, nothing deployable: reuse" reuse ""       "$IMG:abc1234"
check "docs-only"                                    skip  ""       "$IMG:1.6.0"
check "GHCR down, deployable: build (join guards)"   build lib/x.ex "$IMG:abc1234" down
check "GHCR down, nothing deployable: fail"          error ""       "$IMG:abc1234" down

# ---- verify.yml shape -------------------------------------------------------
job() { awk -v j="  $1:" '$0==j{f=1;next} f&&/^  [a-z0-9-]+:$/{exit} f' "$WF"; }
build_job=$(job build-and-publish-image)
step=$(awk '/- name: Build and push image/{f=1} f&&/build-args:/{exit} f' <<<"$build_job")

if grep -q 'push-by-digest=true' <<<"$step" && ! grep -qE '^\s+tags:' <<<"$step"; then
  echo "ok   amd64 build pushes by digest, no tags"
else
  echo "FAIL amd64 build step must push by digest with no tags:"; sed 's/^/    /' <<<"$step"; fail=1
fi

if grep -qE 'create-pull-request|bump-engram-staging' <<<"$build_job"; then
  echo "FAIL staging bump is still inside build-and-publish-image (it would pin a tag the join has not written)"; fail=1
else
  echo "ok   no staging bump in the build job"
fi

bump_job=$(job bump-staging)
if grep -q 'needs: \[build-and-publish-image, mirror-image-to-ecr\]' <<<"$bump_job"; then
  echo "ok   bump-staging runs after the join"
else
  echo "FAIL bump-staging must need mirror-image-to-ecr"; fail=1
fi

# Joins finish out of order and old runs get rerun; the bump PR is one
# branch, so an older commit bumping last would pin staging backwards.
mirror_job=$(job mirror-image-to-ecr)
if grep -q "is_latest: \${{ steps.assemble.outputs.is_latest }}" <<<"$mirror_job" \
  && grep -q "id: assemble" <<<"$mirror_job" \
  && grep -q "needs.mirror-image-to-ecr.outputs.is_latest == 'true'" <<<"$bump_job"; then
  echo "ok   bump-staging only for the commit that owns latest"
else
  echo "FAIL bump-staging must gate on mirror-image-to-ecr's is_latest output"; fail=1
fi

# is_latest is decided at join time; a rerun of only bump-staging reuses
# it, and an older join's bump can land after a newer one's. bump-staging
# re-reads latest (ci/bin/owns-latest) after the rewrite and before it opens
# the PR, and opens it only when this commit still owns latest.
owner_line=$(grep -n 'bash ci/bin/owns-latest' <<<"$bump_job" | head -n1 | cut -d: -f1 || true)
openpr_line=$(grep -n 'id: open-pr' <<<"$bump_job" | head -n1 | cut -d: -f1 || true)
if [ -n "$owner_line" ] && [ -n "$openpr_line" ] && [ "$owner_line" -lt "$openpr_line" ] \
  && grep -q "id: owner" <<<"$bump_job" \
  && grep -q "steps.owner.outputs.owns == 'true'" <<<"$bump_job"; then
  echo "ok   bump-staging re-checks latest right before opening the PR"
else
  echo "FAIL bump-staging must re-check latest (ci/bin/owns-latest) before open-pr"; fail=1
fi

# mirror-image-to-ecr keys on the decision (build or reuse): a reuse with
# an empty diff can still owe ECR the copy and staging the bump.
gate=$(job mirror-image-to-ecr | awk '/^    if:/{g=1;next} g&&/^    [a-z-]+:/{exit} g')
if grep -q "needs.build-and-publish-image.outputs.publish == 'true'" <<<"$gate"; then
  echo "ok   mirror gate keys on outputs.publish"
else
  echo "FAIL mirror-image-to-ecr gate does not key on outputs.publish"; fail=1
fi

# The only GHCR tag writer is ci/bin/assemble-release-index.
if grep -nE 'imagetools create.*GHCR_IMAGE|--tag "\$\{\{ ?(needs|steps)\.[a-z-]+\.outputs\.ghcr_image' "$WF"; then
  echo "FAIL verify.yml writes a GHCR tag outside ci/bin/assemble-release-index"; fail=1
else
  echo "ok   no GHCR tag writes in verify.yml"
fi

# One source for the GHCR image name: the amd64 and arm64 halves push by
# digest into it and the join reads both digests back from it, so two
# spellings that drift apart break every release join.
ACTION="$ROOT/.github/actions/arm64-image/action.yml"
got=$(GITHUB_REPOSITORY_OWNER=Engram-App bash "$ROOT/ci/bin/ghcr-image" 2>/dev/null || true)
if [ "$got" = "ghcr.io/engram-app/engram" ]; then
  echo "ok   ci/bin/ghcr-image lowercases the owner"
else
  echo "FAIL ci/bin/ghcr-image printed '$got', want ghcr.io/engram-app/engram"; fail=1
fi
if grep -nE 'ghcr\.io/\$' "$WF" "$ACTION"; then
  echo "FAIL GHCR image name spelled inline; use ci/bin/ghcr-image"; fail=1
elif grep -q 'ci/bin/ghcr-image' <<<"$build_job" && grep -q 'ci/bin/ghcr-image' "$ACTION"; then
  echo "ok   both image halves name GHCR via ci/bin/ghcr-image"
else
  echo "FAIL build-and-publish-image and the arm64 action must both call ci/bin/ghcr-image"; fail=1
fi

exit "$fail"

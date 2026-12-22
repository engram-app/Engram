#!/usr/bin/env bash
# Pull or build the mix-builder image and put ci/bin (the containerized `mix`) first
# on PATH for the rest of the job. Usage: setup.sh <base-image>
# One rootless dockerd per runner VM, so after the first job on a VM this is
# a layer-cache hit.
#
# The tag is per base image and Dockerfile (`engram-mix-builder:ci-<hash>`),
# not one shared `:ci`: runners on one VM share its dockerd, so a job on a
# branch with another base (an OTP or Elixir bump) retagged `:ci` between
# this job's build and its `mix` calls, and the job compiled with that
# branch's Elixir (2026-12-04: Elixir 1.20's type warnings failed lint on an
# unrelated PR). The tag is printed on stdout and exported as
# MIX_BUILDER_TAG, which ci/bin/mix and the workflow's `docker run`s use.
#
# Env: MIX_BUILDER_REPO, set by GitHub-hosted jobs (no layer cache there):
# pull <repo>:mix-builder-<cpu>-<hash> and build only if that fails. Unset on
# our own runners. MIX_BUILDER_PUBLISH=1 (publish-mix-builder): push the
# image when the registry has no such tag.
set -euo pipefail
base="${1:?usage: setup.sh <base-image>}"
root="$(cd "$(dirname "$0")/../.." && pwd)"
hash="$( (echo "$base"; echo "${HEX_MIRROR:-}"; cat "$root/ci/mix-builder/Dockerfile") | sha256sum | cut -c1-16)"
tag="engram-mix-builder:ci-$hash"
remote="${MIX_BUILDER_REPO:+$MIX_BUILDER_REPO:mix-builder-$(uname -m)-$hash}"

# The network steps (base and Rust images, apt, hex) fail transiently; finished
# layers are cached, so a retry resumes.
retry() {
  local try
  for try in 1 2 3; do
    "$@" && return 0
    [ "$try" = 3 ] || sleep $((try * 5))
  done
  return 1
}

build() {
  retry docker build -q -t "$tag" \
    --build-arg "BASE=$base" \
    --build-arg "HEX_MIRROR=${HEX_MIRROR:-}" \
    "$root/ci/mix-builder" >/dev/null
}

if [ -n "${MIX_BUILDER_PUBLISH:-}" ]; then
  : "${remote:?publishing needs MIX_BUILDER_REPO}"
  if docker manifest inspect "$remote" >/dev/null 2>&1; then
    echo "already published: $remote" >&2
    exit 0
  fi
  build
  docker tag "$tag" "$remote"
  # Readers build when the tag is missing, so a failed push only costs time.
  retry docker push -q "$remote" >/dev/null || echo "::warning::could not publish $remote" >&2
elif [ -n "$remote" ] && timeout 120 docker pull -q "$remote" >/dev/null; then
  docker tag "$remote" "$tag"
else
  build
fi
if [ -n "${GITHUB_PATH:-}" ]; then
  echo "$root/ci/bin" >> "$GITHUB_PATH"
fi
if [ -n "${GITHUB_ENV:-}" ]; then
  echo "MIX_BUILDER_TAG=$tag" >> "$GITHUB_ENV"
fi
echo "$tag"

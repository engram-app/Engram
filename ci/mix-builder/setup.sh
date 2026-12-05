#!/usr/bin/env bash
# Build the mix-builder image and put ci/bin (the containerized `mix`) first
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
set -euo pipefail
base="${1:?usage: setup.sh <base-image>}"
root="$(cd "$(dirname "$0")/../.." && pwd)"
hash="$( (echo "$base"; echo "${HEX_MIRROR:-}"; cat "$root/ci/mix-builder/Dockerfile") | sha256sum | cut -c1-16)"
tag="engram-mix-builder:ci-$hash"
docker build -q -t "$tag" \
  --build-arg "BASE=$base" \
  --build-arg "HEX_MIRROR=${HEX_MIRROR:-}" \
  "$root/ci/mix-builder" >/dev/null
if [ -n "${GITHUB_PATH:-}" ]; then
  echo "$root/ci/bin" >> "$GITHUB_PATH"
fi
if [ -n "${GITHUB_ENV:-}" ]; then
  echo "MIX_BUILDER_TAG=$tag" >> "$GITHUB_ENV"
fi
echo "$tag"

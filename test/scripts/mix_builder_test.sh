#!/usr/bin/env bash
# test/scripts/mix_builder_test.sh
#
# ci/mix-builder/setup.sh with a fake `docker`: hosted jobs pull the published
# builder image, and nothing about GHCR may fail a job that can still build.
# Also pins who publishes it (verify.yml publish-mix-builder).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $1"; exit 1; }

mkdir "$TMP/bin"
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/sleep"
cat > "$TMP/bin/docker" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
case "$1" in
  pull) [ "$PULL" = ok ] || { echo "pull: $PULL" >&2; exit 1; } ;;
  manifest) [ "$PULL" = ok ] || { echo "$PULL" >&2; exit 1; } ;;
  push) exit "${PUSH_RC:-0}" ;;
  build) [ "$(grep -c '^build ' "$CALLS")" -gt "${BUILD_FAILS:-0}" ] || exit 1 ;;
esac
SH
chmod +x "$TMP/bin/sleep" "$TMP/bin/docker"
builder() { # [VAR=value...]
  : > "$TMP/calls"; rc=0
  out=$(env PATH="$TMP/bin:$PATH" CALLS="$TMP/calls" GITHUB_ENV=/dev/null GITHUB_PATH=/dev/null PULL=ok \
    MIX_BUILDER_REPO=ghcr.io/o/engram "$@" bash "$ROOT/ci/mix-builder/setup.sh" base@sha256:1 2>"$TMP/err") || rc=$?
}
called() { grep -c "^$1 " "$TMP/calls" || true; }
is() { # <label> <exit 0|fail> <pulls> <builds> <pushes>
  got="$([ "$rc" = 0 ] && echo 0 || echo fail) $(called pull) $(called build) $(called push)"
  [ "$got" = "$2 $3 $4 $5" ] || fail "$1: want '$2 $3 $4 $5' (exit pulls builds pushes), got '$got': $(cat "$TMP/err")"
  echo "ok: $1"
}

builder; is "a published builder image is pulled, not built" 0 1 0 0
[[ "$out" =~ ^engram-mix-builder:ci-[0-9a-f]{16}$ ]] || fail "stdout is the local tag alone: $out"
grep -qx "tag ghcr.io/o/engram:mix-builder-$(uname -m)-${out##*ci-} $out" "$TMP/calls" ||
  fail "the pulled image (tag per CPU and content hash) takes the local tag: $(cat "$TMP/calls")"
builder PULL="manifest unknown"; is "a missing image is built" 0 1 1 0
builder PULL=denied; is "a private package or a GHCR outage still builds" 0 1 1 0
builder PULL=missing BUILD_FAILS=2; is "a build that fails twice works on the third try" 0 1 3 0
builder PULL=missing BUILD_FAILS=99; is "a build that always fails fails the job after 3 tries" fail 1 3 0
builder MIX_BUILDER_REPO=; is "without MIX_BUILDER_REPO (our runners) it only builds" 0 0 1 0
builder MIX_BUILDER_PUBLISH=1; is "publishing leaves an existing tag alone" 0 0 0 0
builder MIX_BUILDER_PUBLISH=1 PULL="503 Service Unavailable"; is "a registry outage never replaces a published tag" 0 0 0 0
builder MIX_BUILDER_PUBLISH=1 PULL="manifest unknown"; is "publishing builds and pushes a missing tag" 0 0 1 1
builder MIX_BUILDER_PUBLISH=1 PULL="manifest unknown" PUSH_RC=1; is "a failed push does not fail the job, after 3 tries" 0 0 1 3
grep -q '::warning::' "$TMP/err" || fail "a failed push must leave a warning"

# Who publishes, and that hosted jobs ask for the same tag.
python3 - "$ROOT/.github/workflows/verify.yml" "$ROOT/.github/actions/hosted-mix/action.yml" <<'PY'
import sys, yaml
wf, action = (yaml.safe_load(open(p)) for p in sys.argv[1:3])
def check(ok, msg):
    print(("ok: " if ok else "FAIL: ") + msg)
    if not ok:
        sys.exit(1)
jobs = wf["jobs"]
job = jobs.get("publish-mix-builder", {})
check(job.get("if") == "(github.event_name == 'push' && github.ref == 'refs/heads/main') || github.event_name == 'schedule'",
      "only main and the nightly publish the builder image")
check(job.get("permissions") == {"contents": "read", "packages": "write"}, "the publisher may write packages")
check(sorted(job["strategy"]["matrix"]["arch"]) == ["arm64", "x86"], "both CPUs are published")
# The token is job-wide: the publisher compiles no dependency.
check(not [s for s in job["steps"] if "hosted-mix" in s.get("uses", "") or "mix " in s.get("run", "")], "the publisher runs no dependency code")
check("publish-mix-builder" not in jobs["ci"]["needs"], "publishing gates nothing")
mix = next(s for s in action["runs"]["steps"] if s.get("id") == "mix")
pub = next(s for s in job["steps"] if "setup.sh" in s.get("run", ""))
for what, step in (("hosted-mix", mix), ("the publisher", pub)):
    check(step["env"]["HEX_MIRROR"] == "https://repo.hex.pm" and "ci/bin/mix-builder-image" in step["run"]
          and "MIX_BUILDER_REPO=$(bash ci/bin/ghcr-image)" in step["run"], f"{what} names the same tag")
check("docker pull" not in mix["run"], "the base image is fetched only by a build")
check('echo "beam=hosted-$(uname -m)-$( (echo "$IMG"; cat ci/mix-builder/Dockerfile) | sha256sum | cut -c1-16)"' in mix["run"],
      "the beam cache namespace keeps its value")
PY
[ "$(bash "$ROOT/ci/bin/mix-builder-image")" = "$(sed -n 's/^ *MIX_BUILDER_IMAGE: "\(.*\)"$/\1/p' "$ROOT/.github/workflows/verify.yml")" ] ||
  fail "ci/bin/mix-builder-image prints prebuild-mix's pin"
echo "ok: one builder base pin"

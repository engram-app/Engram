#!/usr/bin/env bash
# Guards ci/bin/ci-postgres-run: it raises /dev/shm above docker's 64MB
# default (#2780), and no workflow starts Postgres around it.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
printf '#!/bin/sh\necho "$*" >> "%s/calls"\n' "$tmp" > "$tmp/docker"
chmod +x "$tmp/docker"

PATH="$tmp:$PATH" "$ROOT/ci/bin/ci-postgres-run" -d --name pg postgres:test -c fsync=off
grep -qE '^run .*--shm-size=1g .*--name pg postgres:test -c fsync=off$' "$tmp/calls" ||
  fail "no --shm-size before the image: $(cat "$tmp/calls")"

# Join continued lines, then look for a Postgres start that skips the wrapper:
# the retry helper, ci/bin/ci-docker run or plain docker run.
find_bypass() {
  sed -e ':a' -e '/\\$/{N;s/\\\n//;ba' -e '}' "$@" |
    grep -E '(ci-docker-run-retry|docker run) .*-d .*(POSTGRES_|PG_IMAGE|postgres)' || true
}

# The guard itself: every way to start a container is caught.
for start in 'ci/bin/ci-docker-run-retry' 'ci/bin/ci-docker run' 'docker run'; do
  printf '          %s -d --name pg \\\n            -e POSTGRES_USER=a "$PG_IMAGE"\n' "$start" > "$tmp/wf.yml"
  [ -n "$(find_bypass "$tmp/wf.yml")" ] || fail "guard misses a Postgres start via '$start'"
done

bypass="$(find_bypass "$ROOT"/.github/workflows/*.yml)"
[ -z "$bypass" ] || fail "start Postgres with ci/bin/ci-postgres-run:
$bypass"

echo "OK: ci-postgres-run"

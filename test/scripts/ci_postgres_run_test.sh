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

# Join continued lines, then look for a Postgres start on the bare retry helper.
bypass="$(sed -e ':a' -e '/\\$/{N;s/\\\n//;ba' -e '}' "$ROOT"/.github/workflows/*.yml |
  grep -E 'ci-docker(-run-retry| run) .*(POSTGRES_|PG_IMAGE|postgres)' |
  grep -E 'ci-docker-run-retry .*-d ' || true)"
[ -z "$bypass" ] || fail "start Postgres with ci/bin/ci-postgres-run:
$bypass"

echo "OK: ci-postgres-run"

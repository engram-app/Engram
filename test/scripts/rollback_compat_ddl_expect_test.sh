#!/usr/bin/env bash
# test/scripts/rollback_compat_ddl_expect_test.sh
#
# Guards ddl_log_expect in ci/rollback-compat/ddl-log.sh: NEW's boot DDL
# must be exactly the named lines plus the boot baseline. A pair whose NEW
# ships no DDL calls it with no lines and must pass on a baseline-only log.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
. "$ROOT/ci/rollback-compat/ddl-log.sh"

RUNNER_TEMP=$(mktemp -d)
trap 'rm -rf "$RUNNER_TEMP"' EXIT
export RUNNER_TEMP

fail() { echo "fail: $*" >&2; return 1; }
die() { echo "FAIL: $*" >&2; exit 1; }

# Writes ddl.txt as ddl_log_read would: the given lines plus the baseline.
got() {
  { printf '%s\n' "$@"
    for _ in 1 2 3 4; do echo 'ALTER DEFAULT PRIVILEGES -'; done
    for _ in 1 2 3 4 5; do echo 'GRANT -'; done; } | grep -v '^$' | sort > "$RUNNER_TEMP/ddl.txt"
}
pass() { ( "$@" ) >/dev/null 2>&1 || die "want pass: $*"; echo "ok: pass $*"; }
reject() { if ( "$@" ) >/dev/null 2>&1; then die "want fail: $*"; fi; echo "ok: reject $*"; }

got 'CREATE INDEX public.x'
pass ddl_log_expect "one index" 'CREATE INDEX public.x'
reject ddl_log_expect "nothing"
reject ddl_log_expect "another index" 'CREATE INDEX public.y'

got
pass ddl_log_expect "no DDL"
reject ddl_log_expect "one index" 'CREATE INDEX public.x'

got 'GRANT -'
reject ddl_log_expect "no DDL"

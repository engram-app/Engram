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
    ddl_boot_baseline; } | grep -v '^$' | sort > "$RUNNER_TEMP/ddl.txt"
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

# The baseline is NEW's own: boot-ddl.txt at NEW_REF, the legacy 4 ALTER
# DEFAULT PRIVILEGES and 5 GRANTs when NEW_REF predates the file. A pair
# dispatched from main may name an older release as NEW (5 GRANTs) or one
# whose prepare_database grants more (one extra GRANT here).
# legacy: what a pre-boot-ddl.txt NEW logs (got with no NEW_REF).
legacy() { NEW_REF='' got "$@"; }
REPO="$RUNNER_TEMP/repo"
git init -q "$REPO"
git -C "$REPO" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false \
  commit -q --allow-empty -m old
OLD_NEW=$(git -C "$REPO" rev-parse HEAD)
mkdir -p "$REPO/ci/rollback-compat"
{ echo '# comment'; echo
  for _ in 1 2 3 4; do echo 'ALTER DEFAULT PRIVILEGES -'; done
  for _ in 1 2 3 4 5 6; do echo 'GRANT -'; done; } > "$REPO/ci/rollback-compat/boot-ddl.txt"
git -C "$REPO" add ci
git -C "$REPO" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false \
  commit -q -m new
SIX_NEW=$(git -C "$REPO" rev-parse HEAD)
cd "$REPO"

export NEW_REF=$OLD_NEW
legacy 'CREATE INDEX public.x'
pass ddl_log_expect "one index, NEW before boot-ddl.txt" 'CREATE INDEX public.x'

export NEW_REF=$SIX_NEW
reject ddl_log_expect "one index, NEW with six baseline GRANTs, five logged" 'CREATE INDEX public.x'
legacy 'CREATE INDEX public.x' 'GRANT -'
pass ddl_log_expect "one index, NEW with six baseline GRANTs" 'CREATE INDEX public.x'
reject ddl_log_expect "one index and a GRANT, NEW with six baseline GRANTs" 'CREATE INDEX public.x' 'GRANT -'

# The real tree's file parses to baseline lines only.
cd "$ROOT"
export NEW_REF=HEAD
if git cat-file -e "HEAD:$ddl_boot_baseline_path" 2>/dev/null; then
  bad=$(ddl_boot_baseline | grep -vxE '(GRANT|REVOKE|ALTER DEFAULT PRIVILEGES) -' || true)
  [ -z "$bad" ] || die "boot-ddl.txt has a line that is not a baseline GRANT, REVOKE or ALTER DEFAULT PRIVILEGES: $bad"
  echo "ok: the real boot-ddl.txt parses"
fi

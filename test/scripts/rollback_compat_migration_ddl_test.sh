#!/usr/bin/env bash
# test/scripts/rollback_compat_migration_ddl_test.sh
#
# Guards ci/rollback-compat/check-migration-ddl.sh: a migration from the
# map's "# from:" version on with no migration-ddl.txt line fails the PR (R4's
# rollback-compat run 48513961757 found #2902's two only at release time), a
# listed version with no file fails, older migrations are not asked for.
# Then the real tree must pass.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CHECK="$ROOT/ci/rollback-compat/check-migration-ddl.sh"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

die() { echo "FAIL: $*" >&2; exit 1; }
pass() { "$CHECK" "$T/m" "$T/map.txt" >/dev/null 2>&1 || die "want pass: $1"; echo "ok: $1"; }
reject() { if "$CHECK" "$T/m" "$T/map.txt" >/dev/null 2>&1; then die "want fail: $1"; fi; echo "ok: $1"; }
files() { rm -rf "$T/m"; mkdir -p "$T/m"; for v in "$@"; do : > "$T/m/${v}_x.exs"; done; }
map() { printf '%s\n' "# header" "$@" > "$T/map.txt"; }

files 20260101000000 20261204120000 20261209120000
map "# from: 20261204120000" "20261204120000 CREATE INDEX public.a" "20261209120000 -"
pass "every migration from the cutoff listed, an older one not"

files 20260101000000 20261204120000 20261209120000 20261210000000
reject "a new migration with no line"

# Ecto runs any "<digits>_*.exs" at boot, not just 14-digit versions, so
# a mistyped version must not slip past the check (the release run would
# then find a migration it never expected).
files 20261204120000 2026121012000
map "# from: 20261204120000" "20261204120000 -"
reject "a migration whose version is not 14 digits, with no line"

files 20261204120000
map "# from: 20261204120000" "20261204120000 ALTER TABLE public.a" "20261209999999 -"
reject "a listed version with no migration file"

files 20261204120000
map "20261204120000 -"
reject "no '# from:' line"

map "# from: 20261204120000" "# from: 20261209120000" "20261204120000 -"
reject "two '# from:' lines"

"$CHECK" >/dev/null || die "the real tree: a migration is missing from ci/rollback-compat/migration-ddl.txt"
echo "ok: the real tree lists every migration from its cutoff"

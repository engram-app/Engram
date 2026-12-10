#!/usr/bin/env bash
# test/scripts/rollback_compat_old_refs_test.sh
#
# Guards old_refs in ci/rollback-compat/old-refs.sh, which picks the OLD
# releases one rollback-compat dispatch runs against: latest-release must
# follow the newest release tag in NEW's history (in version order, so
# 0.110 beats 0.109 and 0.11), never NEW's own tag; a targets file runs
# each commit once; a target that does not resolve fails the dispatch.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
. "$ROOT/ci/rollback-compat/old-refs.sh"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
die() { echo "FAIL: $*" >&2; exit 1; }

cd "$TMP"
git init -q -b main repo
cd repo
git config user.email t@example.invalid
git config user.name t
git config commit.gpgsign false
git config tag.gpgsign false
c() { git commit -q --allow-empty -m "$1"; git rev-parse HEAD; }
c0=$(c floor); git tag release-v0.107.1
c1=$(c r1); git tag release-v0.108.0
c2=$(c r2); git tag release-v0.109.0
c old-minor >/dev/null; git tag release-v0.11.0
new=$(c r4)
git checkout -q -b side "$c2"
c unmerged >/dev/null; git tag release-v0.200.0
git checkout -q main

got=$(old_refs "$new" latest-release)
[ "$got" = "release-v0.109.0 $c2" ] || die "latest-release gave '$got', want release-v0.109.0 (version order, merged into NEW only)"
echo "ok: latest-release is the newest merged release tag in version order"

c4=$(c r3); git tag release-v0.110.0
new=$(c r4-rebased)
got=$(old_refs "$new" latest-release)
[ "$got" = "release-v0.110.0 $c4" ] || die "latest-release gave '$got' after the next tag, want release-v0.110.0"
echo "ok: latest-release follows a new release tag with no file change"

git tag release-v0.111.0 "$new"
got=$(old_refs "$new" latest-release)
[ "$got" = "release-v0.110.0 $c4" ] || die "latest-release gave '$got' when NEW is tagged, want the tag before NEW"
echo "ok: latest-release skips NEW's own tag"

printf '%s\n' '# comment' 'latest-release' '' '  release-v0.110.0  # same commit, runs once' 'release-v0.108.0' 'release-v0.107.1' > "$TMP/refs.txt"
got=$(old_refs "$new" targets "$TMP/refs.txt")
want=$(printf '%s\n' "release-v0.110.0 $c4" "release-v0.108.0 $c1" "release-v0.107.1 $c0")
[ "$got" = "$want" ] || die "targets gave '$got', want '$want'"
echo "ok: targets lists each commit once, in file order, comments skipped"

got=$(old_refs "$new" "$c0")
[ "$got" = "$c0 $c0" ] || die "a plain sha gave '$got'"
echo "ok: a plain ref is one target"

reject() { if ( "$@" ) >/dev/null 2>&1; then die "want fail: $*"; fi; echo "ok: reject $*"; }
reject old_refs "$new" release-v9.9.9
printf '%s\n' release-v0.108.0 release-v9.9.9 > "$TMP/bad.txt"
reject old_refs "$new" targets "$TMP/bad.txt"
printf '%s\n' '# only a comment' > "$TMP/empty.txt"
reject old_refs "$new" targets "$TMP/empty.txt"
reject old_refs "$new" targets "$TMP/missing.txt"
reject old_refs "$new" "$new"
reject old_refs "$c0" latest-release

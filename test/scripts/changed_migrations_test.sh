#!/usr/bin/env bash
# test/scripts/changed_migrations_test.sh
#
# ci/bin/changed-migrations decides whether a run compiles for the migration
# checks at all. A wrong "none" would run them without a compiled mix, so:
# every added or edited migration is listed, main's own newer ones are not,
# and a checkout with no merge-base is an error instead of an empty answer.
set -euo pipefail

SCRIPT="$(cd "$(dirname "$0")/../.." && pwd)/ci/bin/changed-migrations"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
DIR=priv/repo/migrations

fail() { echo "FAIL: $*" >&2; exit 1; }
g() { git -C "$1" -c user.name=t -c user.email=t@t -c commit.gpgsign=false -c core.hooksPath=/dev/null "${@:2}"; }
commit() { mkdir -p "$1/$(dirname "$2")"; echo "$3" > "$1/$2"; g "$1" add -A; g "$1" commit -qm "$2"; }
check() { # <repo> <filter> <want> <name>
  got=$(cd "$1" && "$SCRIPT" "$2" | xargs)
  [ "$got" = "$3" ] || fail "$4: got '$got', want '$3'"
  echo "ok: $4"
}

git init -q -b main "$TMP/origin"
commit "$TMP/origin" "$DIR/1_a.exs" one
git clone -q "$TMP/origin" "$TMP/work"
g "$TMP/work" checkout -q -b feat
commit "$TMP/work" lib/x.ex code
check "$TMP/work" ACMR "" "a branch with no migration lists none"

commit "$TMP/origin" "$DIR/2_main.exs" newer
check "$TMP/work" ACMR "" "a migration that landed on main is not this branch's"

commit "$TMP/work" "$DIR/3_b.exs" new
commit "$TMP/work" "$DIR/1_a.exs" edited
check "$TMP/work" ACMR "$DIR/1_a.exs $DIR/3_b.exs" "added and edited migrations are listed"
check "$TMP/work" A "$DIR/3_b.exs" "filter A lists added ones only"

# A squash merge of the same file: main has it too, but it is still listed,
# as migration-gates counts it.
commit "$TMP/origin" "$DIR/3_b.exs" new
check "$TMP/work" A "$DIR/3_b.exs" "a migration main also has is still listed"

g "$TMP/work" push -q origin feat
git clone -q --depth 1 -b feat "file://$TMP/origin" "$TMP/shallow"
g "$TMP/origin" checkout -q --orphan unrelated
commit "$TMP/origin" README unrelated
g "$TMP/origin" branch -f main unrelated
if (cd "$TMP/shallow" && "$SCRIPT" ACMR) >/dev/null 2>&1; then fail "no merge-base must be an error"; fi
echo "ok: no merge-base is an error"
echo "changed_migrations: all tests passed"

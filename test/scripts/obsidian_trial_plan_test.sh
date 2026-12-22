#!/usr/bin/env bash
# test/scripts/obsidian_trial_plan_test.sh
#
# ci/bin/obsidian-trial-plan in a throwaway repo, with a fake registry.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $1"; exit 1; }

REPO="$TMP/repo"
g() { git -C "$REPO" -c user.name=t -c user.email=t@t -c commit.gpgsign=false -c core.hooksPath=/dev/null "$@"; }
commit() { # <file>: change it, commit, print the short sha
  mkdir -p "$REPO/$(dirname "$1")"
  echo x >> "$REPO/$1"
  g add -A
  g commit -qm "$1"
  g rev-parse HEAD | cut -c1-7
}
mkdir -p "$REPO/ci" "$TMP/bin"
g init -q -b main
cp -r "$ROOT/ci/bin" "$REPO/ci/"
first=$(commit lib/a.ex)
deploy=$(commit lib/a.ex)
docs=$(commit docs/a.md)
cat > "$TMP/bin/docker" <<'SH'
#!/bin/sh
[ "$PUBLISHED" = down ] && { echo "connection refused" >&2; exit 1; }
case " $PUBLISHED " in *" ${3##*:} "*) exit 0 ;; esac
echo "manifest unknown" >&2
exit 1
SH
chmod +x "$TMP/bin/docker"
plan() { # <end date> <published tags>
  : > "$TMP/out"
  (cd "$REPO" && PATH="$TMP/bin:$PATH" GITHUB_OUTPUT="$TMP/out" END_DATE="$1" PUBLISHED="$2" \
    TAG_STATE_RETRY_SLEEP=0 DEPLOYABLE_PATHS="lib priv" GITHUB_REPOSITORY_OWNER=Engram-App \
    bash ci/bin/obsidian-trial-plan > "$TMP/plan.log" 2>&1) || fail "the plan script exits 0: $(cat "$TMP/plan.log")"
}
has() { # <output line> <what it proves>
  grep -qxF "$1" "$TMP/out" || fail "$2 (got: $(tr '\n' ' ' < "$TMP/out"))"
  echo "ok: $2"
}

plan 2999-01-01 "$deploy"
has run=true "a published image starts a run"
has "image=ghcr.io/engram-app/engram:$deploy" "a commit that changes no image bytes uses the last image"
plan 2999-01-01 "$docs $deploy"
has "image=ghcr.io/engram-app/engram:$docs" "the newest image wins"
plan 2000-01-01 "$deploy"
has run=false "nothing runs after the end date"
plan 2999-01-01 "$first"
has run=false "an older image with other bytes is never used"
plan 2999-01-01 down
has run=false "an unreadable registry skips the run"

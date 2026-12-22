#!/usr/bin/env bash
# .githooks/pre-push with a fake `mix`: what it checks, and when it blocks.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $1"; exit 1; }

mkdir "$TMP/bin" "$TMP/repo"
printf '#!/bin/sh\necho "$MIX_ENV $*" >> "%s/calls"\n[ "$1" != "${FAIL_TASK:-}" ]\n' "$TMP" > "$TMP/bin/mix"
printf '#!/bin/sh\nshift 2\nexec "$@"\n' > "$TMP/bin/mise"
chmod +x "$TMP/bin/"*
cd "$TMP/repo"
git init -q -b feat/x
g() { git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false -c core.hooksPath=/dev/null "$@"; }
printf 'deps\n_build\n' > .gitignore; echo a > gone.ex; g add -A; g commit -qm base
git update-ref refs/remotes/origin/main HEAD
push() { # <remote_ref> [sha]
  : > "$TMP/calls"
  echo "refs/heads/feat/x ${2:-$(git rev-parse HEAD)} $1 0" |
    PATH="$TMP/bin:$PATH" bash "$ROOT/.githooks/pre-push" > "$TMP/out" 2>&1
}

echo d > a.md; g add -A; g commit -qm docs
push refs/heads/feat/x && [ ! -s "$TMP/calls" ] || fail "a docs-only push runs nothing"
echo 'x' > "b.ex"; rm gone.ex; g add -A; g commit -qm code
push refs/heads/feat/x && [ ! -s "$TMP/calls" ] && grep -q 'not checked' "$TMP/out" ||
  fail "no compiled deps: let through, and say so"
mkdir -p deps/credo _build/test/lib/credo/ebin
push refs/heads/feat/x || fail "clean code pushes"
[ "$(cat "$TMP/calls")" = "$(printf 'test format --check-formatted b.ex\ntest credo --strict b.ex')" ] ||
  fail "checks the changed files that still exist: $(cat "$TMP/calls")"
for t in format credo; do
  if FAIL_TASK=$t push refs/heads/feat/x; then fail "a $t finding blocks the push"; fi
done
push refs/tags/v1 && [ ! -s "$TMP/calls" ] || fail "a tag push runs nothing"
push refs/heads/other "$(git rev-parse HEAD~1)" && [ ! -s "$TMP/calls" ] || fail "a push of another commit runs nothing"
echo "ok: pre-push checks changed Elixir files, blocks on findings only"

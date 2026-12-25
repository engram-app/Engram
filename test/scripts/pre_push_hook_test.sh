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
    PATH="$TMP/bin:$PATH" ENGRAM_WARM_CHECKOUT="$TMP/warm" bash "$ROOT/.githooks/pre-push" > "$TMP/out" 2>&1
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

# With the shared checkout: same findings, from a worktree with nothing built.
# The fakes for mix live on PATH, so only git and the files are real.
rm -rf "${TMP:?}/repo/deps" "${TMP:?}/repo/_build"
g worktree add -q --detach "$TMP/warm" HEAD
mkdir -p priv/repo/migrations; echo '{}' > mcp-tools.json
echo 'y' > c.ex; g add -A; g commit -qm more
cat > "$TMP/bin/mix" <<MIX
#!/bin/sh
echo "\$(git rev-parse HEAD) \$*" >> "$TMP/calls"
[ "\$1" = engram.mcp.tools_json ] && echo "\${TOOLS:-{\}}" > "\$2"
[ "\$1" = "\${SLOW_TASK:-}" ] && sleep 5
if [ "\$1" = "\${FAIL_TASK:-}" ]; then echo "\${FAIL_TEXT:-lib/x.ex:3 bad}"; exit "\${FAIL_CODE:-1}"; fi
exit 0
MIX
push refs/heads/feat/x || fail "clean code pushes: $(cat "$TMP/out")"
for t in "compile --warnings-as-errors" "format --check-formatted b.ex c.ex" "credo --strict b.ex c.ex" \
  "sobelow --exit low --skip" "engram.lint.limit_keys" "engram.mcp.tools_json"; do
  grep -q "^$(git rev-parse HEAD) $t" "$TMP/calls" || fail "runs '$t' on the pushed commit: $(cat "$TMP/calls")"
done
for t in compile format credo sobelow engram.lint.limit_keys; do
  if FAIL_TASK=$t push refs/heads/feat/x; then fail "a $t finding blocks the push"; fi
  grep -q 'lib/x.ex:3 bad' "$TMP/out" || fail "a $t finding is shown"
done
if grep -q dialyzer "$TMP/calls"; then fail "dialyzer is opt-in"; fi
if ENGRAM_DIALYZER=1 FAIL_TASK=dialyzer push refs/heads/feat/x; then fail "a dialyzer finding blocks when asked for"; fi
if TOOLS='{"a":1}' push refs/heads/feat/x; then fail "a stale mcp-tools.json blocks the push"; fi
FAIL_TASK=compile FAIL_TEXT='could not fetch dep' push refs/heads/feat/x && grep -q 'did not finish' "$TMP/out" ||
  fail "a broken shared checkout lets the push through, and says so"
FAIL_TASK=credo FAIL_CODE=137 push refs/heads/feat/x && grep -q 'credo could not run' "$TMP/out" ||
  fail "a killed check lets the push through, and says so"
SLOW_TASK=credo ENGRAM_PUSH_LIMIT=2 push refs/heads/feat/x && grep -q 'did not finish' "$TMP/out" ||
  fail "a time-out lets the push through, and says so"
g reset -q --hard HEAD~2; echo e > a.md; g commit -qam docs2
push refs/heads/feat/x && [ ! -s "$TMP/calls" ] || fail "a docs-only push runs no mix"
echo "ok: pre-push checks the pushed commit, blocks on findings only"

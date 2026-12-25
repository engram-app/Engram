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
printf 'deps\n_build\n' > .gitignore; echo a > gone.ex; mkdir lib; echo x > lib/x.ex; g add -A; g commit -qm base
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
push refs/heads/feat/x && grep -q 'no compiled deps' "$TMP/out" || fail "a half-built shared checkout is not used"
mkdir -p "$TMP/warm/_build"; touch "$TMP/warm/_build/.hooks-ready"
mkdir scripts; cp "$ROOT/scripts/check_mcp_tools_snapshot.py" scripts/; echo '{}' > mcp-tools.json
echo 'y' > c.ex; g add -A; g commit -qm more
cat > "$TMP/bin/mix" <<MIX
#!/bin/sh
echo "\$(git rev-parse HEAD) \$*" >> "$TMP/calls"
[ "\$1" = --version ] && exit "\${BROKEN_MIX:-0}"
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
FAIL_TASK=credo FAIL_CODE=137 push refs/heads/feat/x && grep -q 'credo did not finish' "$TMP/out" ||
  fail "a killed check lets the push through, and says so"
FAIL_TASK=compile FAIL_TEXT='    (elixir 1.17.3) lib/file.ex:1385: File.write!/3' push refs/heads/feat/x || fail "a crash inside Elixir is not a finding"
FAIL_TASK=compile FAIL_CODE=137 push refs/heads/feat/x || fail "a killed compile is not a finding"
BROKEN_MIX=1 FAIL_TASK=credo push refs/heads/feat/x || fail "a finding from a mix that does not work is not one"
if FAIL_TASK=credo SLOW_TASK=sobelow ENGRAM_PUSH_LIMIT=3 push refs/heads/feat/x; then fail "a finding made before the time-out still blocks"; fi
SLOW_TASK=credo ENGRAM_PUSH_LIMIT=2 push refs/heads/feat/x && grep -q 'did not finish' "$TMP/out" ||
  fail "a time-out lets the push through, and says so"

# A failed install or deps fetch skips its own checks, not the others.
printf '#!/bin/sh\n[ "$1" = "${BUN_FAIL:-}" ] && exit 1\n[ "$2" != "${BUN_FINDING:-}" ]\n' > "$TMP/bin/bun"; chmod +x "$TMP/bin/bun"
mkdir -p frontend; echo 1 > frontend/bun.lock; mkdir -p "$TMP/warm/frontend/node_modules"; echo node_modules >> .gitignore
g add -A; g commit -qm frontend
echo old > "$TMP/warm/frontend/node_modules/.bun.lock"
if BUN_FAIL=install FAIL_TASK=credo push refs/heads/feat/x; then fail "Elixir findings block when bun install fails"; fi
grep -q 'frontend-install did not finish' "$TMP/out" || fail "says that the frontend was not checked"
[ ! -e "$TMP/warm/frontend/node_modules/.bun.lock" ] || fail "a failed install is tried again"
for t in tsc ci; do
  if BUN_FINDING=$t FAIL_TASK=deps.get push refs/heads/feat/x; then fail "a frontend finding ($t) blocks when deps.get fails"; fi
done
push refs/heads/feat/x || fail "a clean frontend change pushes: $(cat "$TMP/out")"

# native/ pins its own toolchain, so rustfmt is judged there.
mkdir -p native; echo 'fn a() {}' > native/a.rs; g add -A; g commit -qm rust
printf '#!/bin/sh\ncase $PWD in */native) [ "$2" = --version ] ;; *) exit 1 ;; esac\n' > "$TMP/bin/cargo"; chmod +x "$TMP/bin/cargo"
if push refs/heads/feat/x; then fail "a cargo fmt finding blocks"; fi
printf '#!/bin/sh\ncase $PWD in */native) exit 1 ;; esac\n' > "$TMP/bin/cargo"
push refs/heads/feat/x || fail "a pinned toolchain without rustfmt does not block"
g reset -q --hard HEAD~1

# As installed: the shim runs origin/main's copy.
mkdir .githooks; cp "$ROOT/.githooks/"{lib.sh,pre-push} .githooks/; g add -A; g commit -qm hooks
git update-ref refs/remotes/origin/main HEAD; echo z > z.ex; g add -A; g commit -qm z
bash "$ROOT/scripts/install-hooks.sh" pre-push > /dev/null
if echo "x $(git rev-parse HEAD) refs/heads/x 0" | FAIL_TASK=credo PATH="$TMP/bin:$PATH" ENGRAM_WARM_CHECKOUT="$TMP/warm" .git/hooks/pre-push > "$TMP/out" 2>&1; then
  fail "the installed hook blocks on a finding: $(cat "$TMP/out")"; fi
grep -q 'lib/x.ex:3 bad' "$TMP/out" || fail "the installed hook shows the finding: $(cat "$TMP/out")"

g reset -q --hard HEAD~4; git update-ref refs/remotes/origin/main HEAD; echo e > a.md; g commit -qam docs2
push refs/heads/feat/x && [ ! -s "$TMP/calls" ] || fail "a docs-only push runs no mix"
echo "ok: pre-push checks the pushed commit, blocks on findings only"

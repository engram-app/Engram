#!/usr/bin/env bash
# .githooks/pre-commit with fake tools: formats staged files, wherever it runs.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP:?}"' EXIT
fail() { echo "FAIL: $1"; cat "$TMP/out"; exit 1; }

mkdir -p "$TMP/bin" "$TMP/repo/frontend" "$TMP/repo/native" "$TMP/warm/deps/ecto_sql" "$TMP/warm/frontend/node_modules/.bin"
# Each fake formatter turns "bad" into "good".
printf '#!/bin/sh\n[ -z "${GIT_INDEX_FILE:-}" ] || exit 9\npwd > "%s/mix-cwd"\nshift\nsed -i s/bad/good/ "$@"\n' "$TMP" > "$TMP/bin/mix"
printf '#!/bin/sh\nshift 2\nexec "$@"\n' > "$TMP/bin/mise"
printf '#!/bin/sh\nsed s/bad/good/\n' > "$TMP/bin/rustfmt"
printf '#!/bin/sh\nfor f; do :; done\nsed -i s/bad/good/ "$f"\n! grep -q lint "$f"\n' > "$TMP/warm/frontend/node_modules/.bin/biome"
chmod +x "$TMP/bin/"* "$TMP/warm/frontend/node_modules/.bin/biome"
cd "$TMP/repo"
git init -q
g() { git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "$@"; }
mkdir hooks; cp "$ROOT/.githooks/pre-commit" hooks/; git config core.hooksPath "$TMP/repo/hooks"
commit() { PATH="$TMP/bin:$PATH" ENGRAM_WARM_CHECKOUT="$TMP/warm" g commit -qm x > "$TMP/out" 2>&1; }

echo bad > a.ex; echo bad > frontend/a.ts; echo bad > native/a.rs; echo bad > a.md
g add a.ex a.md frontend native
commit || fail "a commit with fixable files goes through"
for f in a.ex frontend/a.ts native/a.rs; do
  [ "$(git show "HEAD:$f")" = good ] || fail "$f is committed formatted"
done
[ "$(git show HEAD:a.md)" = bad ] || fail "other files are left alone"
[ "$(cat "$TMP/mix-cwd")" = "$TMP/warm" ] || fail "mix runs in the shared checkout when this one has no deps"

echo 'bad 2' > a.ex; g add a.ex; echo 'bad 3' > a.ex
commit || fail "a partly staged file does not block"
[ "$(git show HEAD:a.ex)" = 'bad 2' ] && [ "$(cat a.ex)" = 'bad 3' ] || fail "unstaged edits are not committed"

echo lint > frontend/a.ts; g add frontend
if commit; then fail "a Biome finding blocks the commit"; fi
echo ok > frontend/a.ts; g add frontend; rm -r "$TMP/warm"; echo 'bad 4' > a.ex; g add a.ex
commit || fail "missing tools let the commit through"
echo "ok: pre-commit formats staged files and blocks on Biome findings"

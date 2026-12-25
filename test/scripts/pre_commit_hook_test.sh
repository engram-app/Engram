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
printf '#!/bin/sh\n[ "$1" = --version ] && exit 0\nfor f; do :; done\nsed -i s/bad/good/ "$f"\n! grep -q lint "$f"\n' > "$TMP/warm/frontend/node_modules/.bin/biome"
chmod +x "$TMP/bin/"* "$TMP/warm/frontend/node_modules/.bin/biome"
cd "$TMP/repo"
git init -q
g() { git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "$@"; }
mkdir hooks; cp "$ROOT/.githooks/"{lib.sh,pre-commit} hooks/; git config core.hooksPath "$TMP/repo/hooks"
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

echo bad > 'é b.ex'; g add 'é b.ex'; commit || fail "an odd file name commits"
[ "$(git show 'HEAD:é b.ex')" = good ] || fail "an odd file name is formatted"
echo v1 > frontend/i.ts; g add frontend/i.ts; commit || fail setup; echo wip > frontend/i.ts
echo ok > 'frontend/[id].ts'; g --literal-pathspecs add 'frontend/[id].ts'; commit || fail setup
[ "$(git show HEAD:frontend/i.ts)" = v1 ] || fail "a bracket name does not stage other files"
g checkout -q frontend/i.ts; g checkout -q a.ex
echo bad > a.ex; PATH="$TMP/bin:$PATH" ENGRAM_WARM_CHECKOUT="$TMP/warm" g commit -qam all > "$TMP/out" 2>&1 || fail "commit -a goes through"
[ "$(git show HEAD:a.ex)" = good ] && [ -z "$(git status --porcelain -uno)" ] || fail "commit -a commits formatted and leaves nothing behind"
echo bad > a.ex; PATH="$TMP/bin:$PATH" ENGRAM_WARM_CHECKOUT="$TMP/warm" g commit -qm part a.ex > "$TMP/out" 2>&1 || fail "a partial commit goes through"
[ -z "$(git status --porcelain -uno)" ] || fail "a partial commit leaves the index as committed: $(git status --porcelain -uno)"

biome="$TMP/warm/frontend/node_modules/.bin/biome"; cp "$biome" "$TMP/biome"
printf '#!/usr/bin/env no-such-node\n' > "$biome"; echo z > frontend/z.ts; g add frontend/z.ts
commit || fail "a Biome that cannot start does not block"
cp "$TMP/biome" "$biome"
printf '#!/bin/sh\nexit 1\n' > "$TMP/bin/rustfmt"; echo z > native/z.rs; g add native
commit || fail "a rustfmt that does not work does not block"
printf '#!/bin/sh\ncase $PWD in */native) exit 1 ;; esac\n' > "$TMP/bin/rustfmt"; echo y > native/y.rs; g add native
commit || fail "a pinned toolchain without rustfmt does not block"

echo lint > frontend/a.ts; g add frontend
if commit; then fail "a Biome finding blocks the commit"; fi
echo ok > frontend/a.ts; g add frontend; rm -r "$TMP/warm"; echo 'bad 4' > a.ex; g add a.ex
commit || fail "missing tools let the commit through"
echo "ok: pre-commit formats staged files and blocks on Biome findings"

#!/usr/bin/env bash
# Guards ci/bin/source-mtimes, run by prebuild-mix before a _build restore.
#
# Mix 1.17 skips a source whose size is unchanged unless its mtime is newer
# than the one recorded in the restored manifest. With lib/ set to commit
# time, a cached _build from a newer commit (main fallback, #2827) hid a
# same-size edit (forget_copied -> forget_points). lib/ and test/support/
# must be newer than any cached compile; project and config files keep
# their last-commit time.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$ROOT/ci/bin/source-mtimes"
fail=0
repo="$(mktemp -d)"
trap 'rm -rf "$repo"' EXIT

cd "$repo"
git init -q .
mkdir -p lib test/support config
for f in lib/a.ex test/support/s.ex config/config.exs mix.exs mix.lock; do
  echo "# $f" > "$f"
done
OLD=1577836800 # 2020-01-01, older than any cached compile
GIT_COMMITTER_DATE="@$OLD" GIT_AUTHOR_DATE="@$OLD" \
  git -c user.name=t -c user.email=t@t add -A
GIT_COMMITTER_DATE="@$OLD" GIT_AUTHOR_DATE="@$OLD" \
  git -c user.name=t -c user.email=t@t commit -qm init
# A fresh checkout leaves mtimes at "now"; the script must decide them.
touch -d '2021-06-01' lib/a.ex test/support/s.ex config/config.exs mix.exs mix.lock

start="$(date +%s)"
"$SCRIPT"

for f in lib/a.ex test/support/s.ex; do
  m="$(stat -c %Y "$f")"
  [ "$m" -ge "$start" ] || { echo "FAIL: $f mtime $m older than run start $start"; fail=1; }
done
for f in config/config.exs mix.exs mix.lock; do
  m="$(stat -c %Y "$f")"
  [ "$m" = "$OLD" ] || { echo "FAIL: $f mtime $m, want last-commit time $OLD"; fail=1; }
done

[ "$fail" = 0 ] && echo "source_mtimes_test: ok"
exit "$fail"

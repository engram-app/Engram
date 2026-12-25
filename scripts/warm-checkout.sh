#!/usr/bin/env bash
# Makes the shared, compiled checkout the git hooks run their checks in (see
# .githooks/pre-push). Run once per machine: about 15 minutes, then every
# worktree uses it. Safe to run again. Remove it with `git worktree remove`.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
. .githooks/lib.sh
[ -e "$WARM/.git" ] || git -c core.hooksPath=/dev/null worktree add --detach "$WARM" origin/main
exec 9> "$WARM.lock"
flock 9
cd "$WARM"
rm -f "$WARM_READY"
git checkout -q --detach --force origin/main
renice -n 19 $$ > /dev/null
export MIX_ENV=dev CARGO_BUILD_JOBS=2
mixp deps.get
mixp compile
mixp dialyzer --plt
frontend_install
touch "$WARM_READY"
echo "Ready: $WARM"

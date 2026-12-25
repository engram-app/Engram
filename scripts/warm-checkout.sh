#!/usr/bin/env bash
# Makes the shared, compiled checkout the git hooks run their checks in (see
# .githooks/pre-push). Run once per machine: about 15 minutes, then every
# worktree uses it. Safe to run again. Remove it with `git worktree remove`.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
warm="${ENGRAM_WARM_CHECKOUT:-$HOME/.cache/engram-typecheck}"
[ -e "$warm/.git" ] || git -c core.hooksPath=/dev/null worktree add --detach "$warm" origin/main
cd "$warm"
run=(nice -n 19); if command -v mise > /dev/null; then run+=(mise exec --); fi
export MIX_ENV=dev CARGO_BUILD_JOBS=2
"${run[@]}" mix deps.get
"${run[@]}" mix compile
"${run[@]}" mix dialyzer --plt
(cd frontend && nice -n 19 bun install --frozen-lockfile --ignore-scripts && cp bun.lock node_modules/.bun.lock)
echo "Ready: $warm"

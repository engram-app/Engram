# shellcheck shell=bash
# Shared by the hooks here and scripts/warm-checkout.sh. The installed hooks
# prepend origin/main's copy of this file.

# The compiled checkout all worktrees share. scripts/warm-checkout.sh makes it.
WARM="${ENGRAM_WARM_CHECKOUT:-$HOME/.cache/engram-typecheck}"
WARM_READY="$WARM/_build/.hooks-ready"

# The pinned OTP: another one corrupts the rebar deps
# (docs/context/worktree-push-otp-mismatch-rebar-dep.md).
mixp() { if command -v mise > /dev/null; then mise exec -- mix "$@"; else mix "$@"; fi; }

# In a checkout's root. The copied lock marks a finished install.
frontend_install() {
  cmp -s frontend/bun.lock frontend/node_modules/.bun.lock && return 0
  rm -f frontend/node_modules/.bun.lock
  (cd frontend && bun install --frozen-lockfile --ignore-scripts) && cp frontend/bun.lock frontend/node_modules/.bun.lock
}

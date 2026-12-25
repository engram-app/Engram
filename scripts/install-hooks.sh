#!/usr/bin/env bash
# Installs the git hooks for this clone and all its worktrees. Run once after
# cloning; idempotent. Names some hooks to install only those.
#
# Each installed hook runs origin/main's copy of .githooks/<name>, so a worktree
# on an old branch does not run old checks.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
hooks="$(cd "$(git rev-parse --git-common-dir)" && pwd)/hooks"
mkdir -p "$hooks"
[ "$#" -gt 0 ] || set -- pre-commit pre-push post-checkout
for hook in "$@"; do
  cat > "$hooks/$hook" <<SHIM
#!/usr/bin/env bash
# From scripts/install-hooks.sh: runs origin/main's .githooks/$hook.
hook="\$(git show origin/main:.githooks/$hook 2> /dev/null)" || exit 0
lib="\$(git show origin/main:.githooks/lib.sh 2> /dev/null)" || lib=
exec bash -c "\$lib
\$hook" $hook "\$@"
SHIM
  chmod +x "$hooks/$hook"
done
git config core.hooksPath "$hooks"
echo "✓ Git hooks installed in $hooks"

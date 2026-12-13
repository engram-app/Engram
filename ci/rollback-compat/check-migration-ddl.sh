#!/usr/bin/env bash
# Fails unless ci/rollback-compat/migration-ddl.txt lists every migration
# from its "# from: <version>" line on, and lists no version that has no
# migration file. Run by verify.yml on each PR, so a new migration gets its
# boot-DDL lines in its own PR instead of failing the first rollback-compat
# run that includes it (R4, run 48513961757: #2902's two migrations).
#
# Usage: check-migration-ddl.sh [MIGRATIONS_DIR] [MAP]
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
dir=${1:-$root/priv/repo/migrations}
map=${2:-$root/ci/rollback-compat/migration-ddl.txt}

from=$(sed -n 's/^# from: \([0-9]\{14\}\)$/\1/p' "$map")
if [ "$(wc -w <<<"$from")" -ne 1 ]; then
  echo "::error::$map needs exactly one '# from: <14-digit version>' line" >&2
  exit 1
fi

# Same version rules as the release run (ddl_new_migrations, the map lookup).
. "$root/ci/rollback-compat/ddl-log.sh"
files=$(find "$dir" -maxdepth 1 -name '*.exs' -printf '%f\n' | ddl_migration_versions)
listed=$(ddl_map_versions "$map")
bad=0

for v in $files; do
  # Ecto runs any digit count; only 14 compare in order with the cutoff.
  if [ "${#v}" -ne 14 ]; then
    echo "::error::migration version $v is not 14 digits (YYYYMMDDHHMMSS); Ecto still runs it at boot" >&2
    bad=1
    continue
  fi
  [[ "$v" < "$from" ]] && continue
  if ! grep -qx "$v" <<<"$listed"; then
    echo "::error::migration $v has no line in $map; add its boot DDL ('$v <tag> <object>' per command, '$v -' for none)" >&2
    bad=1
  fi
done

for v in $listed; do
  if ! grep -qx "$v" <<<"$files"; then
    echo "::error::$map lists $v, which is no migration in $dir" >&2
    bad=1
  fi
done

[ "$bad" -eq 0 ] && echo "migration-ddl.txt lists every migration from $from on"
exit "$bad"

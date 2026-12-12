# DDL log for NEW's boot, shared by every pair's hooks.sh. Event triggers fire
# for DDL inside DO blocks too; pg_class xmin cannot tell (prepare_database
# re-GRANTs on every boot). ddl_command_end records what was created or
# altered; sql_drop records what was dropped (ddl_command_end does not).
# Needs sql and fail (rbc-lib.sh). Lines: "<tag> <object>" / "DROP <type> <object>".

ddl_log_arm() {
  sql "CREATE TABLE rbc_ddl_log (tag text, obj text);
    CREATE FUNCTION rbc_ddl() RETURNS event_trigger LANGUAGE plpgsql AS \$\$
    DECLARE r record;
    BEGIN
      FOR r IN SELECT * FROM pg_event_trigger_ddl_commands() LOOP
        INSERT INTO rbc_ddl_log VALUES (r.command_tag, r.object_identity);
      END LOOP;
    END \$\$;
    CREATE FUNCTION rbc_drop() RETURNS event_trigger LANGUAGE plpgsql AS \$\$
    DECLARE r record;
    BEGIN
      FOR r IN SELECT * FROM pg_event_trigger_dropped_objects() WHERE original LOOP
        INSERT INTO rbc_ddl_log VALUES ('DROP ' || r.object_type, r.object_identity);
      END LOOP;
    END \$\$;
    CREATE EVENT TRIGGER rbc_ddl ON ddl_command_end EXECUTE FUNCTION rbc_ddl();
    CREATE EVENT TRIGGER rbc_drop ON sql_drop EXECUTE FUNCTION rbc_drop();" >/dev/null
}

# Prints the log (also to $RUNNER_TEMP/ddl.txt, sorted, one "tag obj" per
# line, duplicates kept, the boot's GRANT / ALTER DEFAULT PRIVILEGES baseline
# (ddl_boot_baseline) included so a pair can count it) and drops the triggers.
ddl_log_read() {
  sql "SELECT tag || ' ' || coalesce(obj, '-') FROM rbc_ddl_log" | sort | uniq -c | sed 's/^/DDL during NEW boot: /'
  sql "SELECT tag || ' ' || coalesce(obj, '-') FROM rbc_ddl_log" | sort > "$RUNNER_TEMP/ddl.txt"
  sql "DROP EVENT TRIGGER rbc_ddl; DROP EVENT TRIGGER rbc_drop; DROP FUNCTION rbc_ddl(); DROP FUNCTION rbc_drop(); DROP TABLE rbc_ddl_log" >/dev/null
}

# What every one of NEW's boots logs before its migrations (prepare_database):
# boot-ddl.txt as NEW_REF has it, comments dropped. A NEW_REF without that
# file predates it and has the legacy baseline, 4 ALTER DEFAULT PRIVILEGES
# and 5 GRANTs. Read from NEW_REF, not this checkout: a pair dispatched from
# main may name an older or newer release as NEW.
ddl_boot_baseline_path=ci/rollback-compat/boot-ddl.txt
ddl_boot_baseline() {
  if [ -n "${NEW_REF:-}" ] && git cat-file -e "$NEW_REF:$ddl_boot_baseline_path" 2>/dev/null; then
    git show "$NEW_REF:$ddl_boot_baseline_path" | grep -v -e '^#' -e '^$'
  else
    for _ in 1 2 3 4; do echo 'ALTER DEFAULT PRIVILEGES -'; done
    for _ in 1 2 3 4 5; do echo 'GRANT -'; done
  fi
}

# Fails unless NEW's boot DDL (ddl.txt above) is exactly the given
# "<tag> <object>" lines plus NEW's boot baseline (ddl_boot_baseline; an
# extra GRANT from NEW shows). $1 names the expected change in the failure;
# the rest are the lines, none for a NEW that ships no DDL.
ddl_log_expect() {
  local what=$1
  shift
  { if [ $# -gt 0 ]; then printf '%s\n' "$@"; fi
    ddl_boot_baseline; } | sort > "$RUNNER_TEMP/ddl-want.txt"
  diff "$RUNNER_TEMP/ddl-want.txt" "$RUNNER_TEMP/ddl.txt" \
    || fail "NEW's boot DDL is not exactly $what (diff above: < want, > got)"
}

# What each migration's up/0 logs at NEW's boot: "<version> <tag> <object>"
# lines, "<version> -" for one that runs no DDL.
ddl_migration_map="$(dirname "${BASH_SOURCE[0]}")/migration-ddl.txt"

# Before NEW boots: the migrations OLD ran.
ddl_migrations_arm() {
  sql "SELECT version FROM schema_migrations" | sort -u > "$RUNNER_TEMP/migrations-old.txt"
}

# Migration versions from file names on stdin (any directory prefix), by
# Ecto's own rule: every "<digits>_<name>.exs" runs at boot, whatever the
# digit count. Shared with check-migration-ddl.sh.
ddl_migration_versions() {
  sed -nE 's#^(.*/)?([0-9]+)_[^/]*\.exs$#\2#p' | sort -u
}

# The versions a map (default migration-ddl.txt) has lines for.
ddl_map_versions() {
  awk '$1 ~ /^[0-9]+$/ {print $1}' "${1:-$ddl_migration_map}" | sort -u
}

# NEW's migrations: the numbered files in NEW_REF's priv/repo/migrations.
ddl_new_migrations() {
  git ls-tree --name-only "$NEW_REF" priv/repo/migrations/ | ddl_migration_versions
}

# After ddl_log_read: fails unless NEW's boot ran exactly the migrations NEW
# has and OLD lacks (ddl_migrations_arm), and its DDL is exactly what
# migration-ddl.txt lists for them plus the baseline. Such a migration with
# no line there fails: its DDL is unchecked until someone writes it down.
ddl_log_expect_migrations() {
  local old=$RUNNER_TEMP/migrations-old.txt new pending ran v line
  local want=()
  [ -s "$old" ] || { fail "OLD's schema_migrations was not read before NEW's boot, so NEW's boot DDL is unchecked"; return; }
  new=$(ddl_new_migrations)
  [ -n "$new" ] || { fail "no migrations found in $NEW_REF, so NEW's boot DDL is unchecked"; return; }
  pending=$(comm -13 "$old" <(echo "$new"))
  ran=$(comm -13 "$old" <(sql "SELECT version FROM schema_migrations" | sort -u))
  [ "$ran" = "$pending" ] \
    || fail "NEW's boot ran migrations '$(echo $ran)', want exactly the ones NEW has and OLD lacks: '$(echo $pending)'"
  for v in $pending; do
    if ! grep -qE "^$v( |$)" "$ddl_migration_map"; then
      fail "migration $v (NEW has it, OLD lacks it) has no line in $ddl_migration_map, so its boot DDL is unchecked"
      continue
    fi
    while IFS= read -r line; do
      [ "$line" = - ] || want+=("$line")
    done < <(awk -v v="$v" '$1 == v { sub(/^[^ ]+ /, ""); print }' "$ddl_migration_map")
  done
  ddl_log_expect "the DDL of the migrations OLD lacks ($(echo ${pending:-none}), migration-ddl.txt)" "${want[@]}"
}

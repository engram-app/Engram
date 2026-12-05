#!/usr/bin/env bash
# test/scripts/rollback_compat_job_checks_test.sh
#
# Guards the shared pair checks in ci/rollback-compat/folder-checks.sh that
# read Postgres: index_state (a NEW index OLD must keep) and
# unknown_worker_job (a NEW-only worker's job as OLD left it). Runs their SQL
# against a scratch database, so it needs a psql command for an empty,
# disposable database in RBC_TEST_PSQL, e.g.
#   RBC_TEST_PSQL='docker exec -i pg psql -U postgres -d rbc_scratch'
# The test creates and drops its own tables there.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
: "${RBC_TEST_PSQL:?set RBC_TEST_PSQL to a psql command for a scratch database}"
. "$ROOT/ci/rollback-compat/folder-checks.sh"

sql() { $RBC_TEST_PSQL -v ON_ERROR_STOP=1 -Atqc "$1"; }
die() { echo "FAIL: $*" >&2; exit 1; }
want() { [ "$2" = "$3" ] || die "$1: got '$2', want '$3'"; echo "ok: $1"; }

sql "DROP TABLE IF EXISTS rbc_t, oban_jobs;
  CREATE TABLE rbc_t (id int, deleted_at timestamptz);
  CREATE INDEX rbc_t_partial ON rbc_t (deleted_at) WHERE deleted_at IS NOT NULL;
  CREATE INDEX rbc_t_full ON rbc_t (id);
  CREATE TABLE oban_jobs (id bigint, state text, attempt int, errors jsonb[]);
  INSERT INTO oban_jobs VALUES
    (1, 'discarded', 1, ARRAY['{\"error\": \"** (RuntimeError) unknown worker: X\"}'::jsonb]),
    (2, 'retryable', 2, ARRAY['{\"error\": \"unknown worker: X\"}'::jsonb, '{\"error\": \"unknown worker: X\"}'::jsonb]),
    (3, 'retryable', 2, ARRAY['{\"error\": \"unknown worker: X\"}'::jsonb, '{\"error\": \"** (KeyError) key\"}'::jsonb]),
    (4, 'available', 0, ARRAY[]::jsonb[]),
    (5, 'retryable', 2, ARRAY['{\"error\": \"unknown worker: X\"}'::jsonb])" >/dev/null
trap 'sql "DROP TABLE IF EXISTS rbc_t, oban_jobs" >/dev/null' EXIT

want "partial index" "$(index_state rbc_t_partial)" "valid=true partial=true"
want "full index" "$(index_state rbc_t_full)" "valid=true partial=false"
want "absent index" "$(index_state rbc_t_missing)" "absent"

want "one unknown-worker discard" "$(unknown_worker_job 1)" "discarded attempt=1 errors_per_attempt=true all_unknown_worker=true"
want "retried, every attempt unknown" "$(unknown_worker_job 2)" "retryable attempt=2 errors_per_attempt=true all_unknown_worker=true"
want "one attempt failed otherwise" "$(unknown_worker_job 3)" "retryable attempt=2 errors_per_attempt=true all_unknown_worker=false"
want "never attempted" "$(unknown_worker_job 4)" "available attempt=0 errors_per_attempt=true all_unknown_worker=false"
want "an attempt with no error" "$(unknown_worker_job 5)" "retryable attempt=2 errors_per_attempt=false all_unknown_worker=true"
want "row gone" "$(unknown_worker_job 99)" ""
want "no id" "$(unknown_worker_job "")" ""

#!/usr/bin/env bash
# test/scripts/e2e_job_summary_test.sh
#
# ci/bin/e2e-job-summary: the numbers hosted and own runners are compared on.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $1"; exit 1; }

cat > "$TMP/api.xml" <<'XML'
<testsuites><testsuite name="pytest" time="10.0" timestamp="2026-12-22T00:01:00+00:00"><testcase classname="t.api" name="test_a" time="1.5"/></testsuite></testsuites>
XML
cat > "$TMP/crdt.xml" <<'XML'
<testsuites><testsuite name="pytest" time="200.0" timestamp="2026-12-22T00:01:11+00:00"><testcase classname="t.crdt" name="test_ok" time="2"/><testcase classname="t.crdt" name="test_bad" time="3"><failure message="token=hunter2">x</failure></testcase><testcase classname="t.crdt" name="test_skip" time="0"><skipped/></testcase></testsuite></testsuites>
XML
summary() {
  : > "$TMP/sum"
  TESTS_OUTCOME="${OUTCOME-success}" E2E_JOB_START=$(date -ud 2026-12-22T00:00:00Z +%s) GITHUB_STEP_SUMMARY="$TMP/sum" \
    python3 "$ROOT/ci/bin/e2e-job-summary" "$@" > "$TMP/log"
}
in_file() { grep -qF "$2" "$1" || fail "$3: $(cat "$1")"; }
summary "$TMP/api.xml" "$TMP/crdt.xml"
in_file "$TMP/log" '"result": "fail"' "a failed test is a failed run"
in_file "$TMP/log" '"setup_s": 60' "setup time ends when the first test session starts"
in_file "$TMP/log" '"test_s": 210' "test time is the sum of the sessions"
in_file "$TMP/log" '"cpus": ' "the CPU count is recorded"
in_file "$TMP/sum" '| fail | t.crdt::test_bad |' "failed tests are listed"
in_file "$TMP/sum" '| skip | t.crdt::test_skip |' "skipped tests are listed"
in_file "$TMP/sum" '| pass | t.api::test_a |' "passed tests are listed"
if grep -q hunter2 "$TMP/sum" "$TMP/log"; then fail "failure text stays out of the summary"; fi
summary "$TMP/api.xml"
in_file "$TMP/log" '"result": "pass"' "all tests passed is a pass"
summary "$TMP/api.xml" "$TMP/missing.xml"
in_file "$TMP/log" '"result": "fail"' "a suite that never reported is a fail"
for OUTCOME in failure skipped cancelled ""; do
  summary "$TMP/api.xml"
  in_file "$TMP/log" '"result": "fail"' "passed tests are no pass when the test step was '$OUTCOME'"
done
echo "ok: e2e-job-summary"

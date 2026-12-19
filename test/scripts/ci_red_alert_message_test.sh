#!/usr/bin/env bash
# test/scripts/ci_red_alert_message_test.sh
#
# Tests scripts/ci_red_alert_message.sh with a fake `gh` and fixture JSON.
set -euo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/../../scripts/ci_red_alert_message.sh"
fail() { echo "FAIL: $*" >&2; exit 1; }

work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
URL="https://github.com/o/r/actions/runs/42"

# Fake gh: serves $FIX_JOBS for the jobs endpoint, $FIX_LOG_<id> files for logs.
cat >"$work/gh" <<'GH'
#!/usr/bin/env bash
[ -z "${FIX_FAIL:-}" ] || exit 1
[ -z "${FIX_HANG:-}" ] || exec sleep 30
case "$2" in
  */runs/*/jobs*) cat "$FIX_JOBS" ;;
  */jobs/*/logs) cat "$FIX_DIR/log_$(basename "$(dirname "$2")")" 2>/dev/null || exit 1 ;;
esac
GH
chmod +x "$work/gh"
export GH_BIN="$work/gh" FIX_DIR="$work" FIX_JOBS="$work/jobs.json"

run() { bash "$SCRIPT" main o/r 42 "$URL"; }

# 1. One failed job.
cat >"$FIX_JOBS" <<'J'
{"jobs":[
 {"id":1,"name":"static-checks","conclusion":"failure","steps":[
   {"name":"Set up job","conclusion":"success"},
   {"name":"Run shell tests","conclusion":"failure"}]},
 {"id":2,"name":"unit-tests","conclusion":"success","steps":[]},
 {"id":3,"name":"ci","conclusion":"failure","steps":[{"name":"gate","conclusion":"failure"}]}]}
J
printf '2026-12-18T00:00:00Z ##[group]Run x\n2026-12-18T00:00:01Z ##[error]Process completed with exit code 141.\n' >"$work/log_1"
out=$(run)
grep -q 'CI RED on main' <<<"$out" || fail "header missing"
grep -q 'static-checks. failed at step .Run shell tests.' <<<"$out" || fail "job/step missing: $out"
grep -q 'exit code 141' <<<"$out" || fail "fallback error line missing"
grep -q 'unit-tests' <<<"$out" && fail "green job listed"
grep -q 'deterministic\|not e2e flake' <<<"$out" && fail "old claim still present"
[ "$(tail -n1 <<<"$out")" = "$URL" ] || fail "URL not last"

# 2. Several failed jobs; meaningful error preferred over bare exit code.
cat >"$FIX_JOBS" <<'J'
{"jobs":[
 {"id":1,"name":"lint","conclusion":"failure","steps":[{"name":"mix format","conclusion":"failure"}]},
 {"id":2,"name":"migration-gates","conclusion":"failure","steps":[{"name":"Check versions","conclusion":"failure"}]}]}
J
printf '##[error]Process completed with exit code 1.\n2026-12-18T00:00:01Z ##[error]mix format failed for lib/a.ex\n' >"$work/log_1"
printf '##[error]duplicate migration version\n' >"$work/log_2"
out=$(run)
grep -q 'lint. failed at step .mix format.: mix format failed for lib/a.ex' <<<"$out" || fail "meaningful error not preferred: $out"
grep -q 'migration-gates. failed at step .Check versions.: duplicate migration version' <<<"$out" || fail "second job missing"

# 3. Missing job log: still names job and step.
rm -f "$work/log_2"
out=$(run)
grep -q 'migration-gates. failed at step .Check versions.$' <<<"$out" || fail "no-log case: $out"

# 4. API errors: alert still carries header and URL.
out=$(FIX_FAIL=1 run)
grep -q 'CI RED on main' <<<"$out" || fail "api error: header dropped"
[ "$(tail -n1 <<<"$out")" = "$URL" ] || fail "api error: URL dropped"

# 5. Over-long error line and many jobs stay under 2000 chars, URL kept.
long=$(printf 'x%.0s' $(seq 1 3000))
{
  echo '{"jobs":['
  for i in 1 2 3 4 5 6 7 8 9 10; do
    [ "$i" -gt 1 ] && echo ,
    echo "{\"id\":$i,\"name\":\"job-$i\",\"conclusion\":\"failure\",\"steps\":[{\"name\":\"step $i\",\"conclusion\":\"failure\"}]}"
    printf '##[error]%s\n' "$long" >"$work/log_$i"
  done
  echo ']}'
} >"$FIX_JOBS"
out=$(run)
[ "${#out}" -lt 2000 ] || fail "over cap: ${#out}"
[ "$(tail -n1 <<<"$out")" = "$URL" ] || fail "cap case: URL dropped"
grep -q 'job-1\b' <<<"$out" || fail "cap case: job missing"

# 6. A hung gh call (stalled log download) must not hold the alert: each call
#    is bounded, so header and URL still arrive quickly.
start=$SECONDS
out=$(FIX_HANG=1 CI_RED_GH_TIMEOUT=1 timeout 20 bash "$SCRIPT" main o/r 42 "$URL") || fail "hang: script did not finish (rc $?)"
[ $((SECONDS - start)) -lt 10 ] || fail "hang: took $((SECONDS - start))s"
grep -q 'CI RED on main' <<<"$out" || fail "hang: header dropped"
[ "$(tail -n1 <<<"$out")" = "$URL" ] || fail "hang: URL dropped"

# 7. A gate cancelled by its own timeout-minutes (conclusion cancelled or
#    timed_out) is what turned `ci` red; it must be named, not "could not read".
cat >"$FIX_JOBS" <<'J'
{"jobs":[
 {"id":1,"name":"unit-tests","conclusion":"cancelled","steps":[{"name":"mix test","conclusion":"cancelled"}]},
 {"id":2,"name":"lint","conclusion":"timed_out","steps":[]},
 {"id":3,"name":"ci","conclusion":"failure","steps":[{"name":"Check required jobs","conclusion":"failure"}]}]}
J
rm -f "$work"/log_*
out=$(run)
grep -q 'unit-tests. cancelled at step .mix test.' <<<"$out" || fail "cancelled gate not named: $out"
grep -q 'lint. timed_out at step .unknown step.' <<<"$out" || fail "timed_out gate not named: $out"
grep -q 'Could not read' <<<"$out" && fail "cancelled case claims the API failed: $out"

# 8. Only `ci` itself failed (e.g. its targeted-e2e or fingerprint check):
#    name ci and its error rather than claiming the API failed.
cat >"$FIX_JOBS" <<'J'
{"jobs":[
 {"id":1,"name":"unit-tests","conclusion":"success","steps":[]},
 {"id":3,"name":"ci","conclusion":"failure","steps":[{"name":"Check required jobs","conclusion":"failure"}]}]}
J
printf '##[error]Targeted e2e run is not mergeable\n' >"$work/log_3"
out=$(run)
grep -q 'ci. failed at step .Check required jobs.: Targeted e2e run is not mergeable' <<<"$out" || fail "ci-only failure not named: $out"

# 9. Discord's cap must hold in BYTES under a UTF-8 locale: 4-byte emoji in
#    every error line would pass a code-point count yet exceed 2000 UTF-16
#    units. Bytes >= UTF-16 units, so a byte cap is always safe.
emoji=$(printf '\xf0\x9f\x92\xa5%.0s' $(seq 1 400))
{
  echo '{"jobs":['
  for i in 1 2 3 4 5 6 7 8; do
    [ "$i" -gt 1 ] && echo ,
    echo "{\"id\":$i,\"name\":\"job-$i\",\"conclusion\":\"failure\",\"steps\":[{\"name\":\"s\",\"conclusion\":\"failure\"}]}"
    printf '##[error]%s\n' "$emoji" >"$work/log_$i"
  done
  echo ']}'
} >"$FIX_JOBS"
bytes=$(LC_ALL=C.UTF-8 bash "$SCRIPT" main o/r 42 "$URL" | wc -c)
[ "$bytes" -lt 2000 ] || fail "utf-8 cap: $bytes bytes"

# 10. Workflow wiring: log text is untrusted, so the post must not ping
#     (@everyone in a test log), the builder must be time-boxed, and a
#     rejected rich post must fall back to the plain header + URL.
WF="$(cd "$(dirname "$0")" && pwd)/../../.github/workflows/verify.yml"
job=$(sed -n '/^  alert-ci-failure:/,/^  [a-z0-9_-]*:$/p' "$WF")
grep -q 'allowed_mentions:{parse:\[\]}' <<<"$job" || fail "alert job: allowed_mentions not empty"
grep -q 'timeout .* bash alert-src/scripts/ci_red_alert_message.sh' <<<"$job" || fail "alert job: builder not time-boxed"
grep -q 'timeout-minutes:' <<<"$job" || fail "alert job: no timeout-minutes"
grep -q 'PLAIN' <<<"$job" || fail "alert job: no plain-message retry"

echo "ci_red_alert_message_test: OK"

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

echo "ci_red_alert_message_test: OK"

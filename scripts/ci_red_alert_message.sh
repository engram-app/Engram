#!/usr/bin/env bash
# scripts/ci_red_alert_message.sh
#
# Build the Discord "CI RED" alert text for verify.yml's alert-ci-failure job.
# Prints the message on stdout. ALWAYS exits 0 with at least the header and the
# run URL: a failed lookup must never drop the alert.
#
# Usage: ci_red_alert_message.sh <when> <owner/repo> <run_id> <run_url>
# Env:   GH_BIN  gh binary (default: gh); tests point it at a fake.
#        CI_RED_GH_TIMEOUT  seconds per gh call (default 15). A stalled log
#        download must not hold the alert until the job's 6 h default timeout.
#
# For each failed job (conclusion failure, cancelled, timed_out or
# startup_failure: a gate cancelled by its own timeout-minutes also turns `ci`
# red): its failed step, plus the first meaningful `##[error]`
# line of that job's log (a bare "Process completed with exit code N" is only
# used when nothing better exists). Capped so the post stays under Discord's
# 2000-char limit.
#
# No `| head` / `awk '{exit}'` here: under pipefail the early close SIGPIPEs
# the writer (exit 141), which is what turned a green gate red before.
set -uo pipefail
# Count and slice in bytes. Discord's 2000 cap is not a code-point count, and
# UTF-8 bytes >= UTF-16 units for every character, so a byte cap always fits.
export LC_ALL=C

WHEN="${1:?when}"
REPO="${2:?repo}"
RUN_ID="${3:?run id}"
RUN_URL="${4:?run url}"
GH="${GH_BIN:-gh}"
GH_TIMEOUT="${CI_RED_GH_TIMEOUT:-15}"
gh_api() { timeout -k 5 "$GH_TIMEOUT" "$GH" api "$@"; }

MAX_TOTAL=1900   # Discord content cap is 2000
MAX_ERR=200      # per error line
MAX_JOBS=8

msg="**CI RED on ${WHEN}** \`${REPO}\`"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Failed jobs as TSV: id, job name, conclusion, failed step name. The `ci`
# aggregate only restates a gate's failure, so it is listed only when no gate
# failed (its own checks, e.g. targeted e2e or fingerprint, are then the cause).
details=""
if gh_api "repos/${REPO}/actions/runs/${RUN_ID}/jobs?per_page=100&filter=latest" >"$tmp/jobs.json" 2>/dev/null \
  && jq -r --argjson max "$MAX_JOBS" '
      def bad: .conclusion as $c
        | ["failure", "cancelled", "timed_out", "startup_failure"] | index($c);
      [.jobs[]? | select(bad) | select(.name != "alert-ci-failure")] as $all
      | ([$all[] | select(.name != "ci")] | if length > 0 then . else $all end)[:$max][]
      | [(.id | tostring), .name, .conclusion,
         ([.steps[]? | select(bad) | .name][0] // "unknown step")]
      | @tsv' "$tmp/jobs.json" >"$tmp/failed.tsv" 2>/dev/null \
  && [ -s "$tmp/failed.tsv" ]; then
  while IFS=$'\t' read -r id name concl step; do
    err=""
    if gh_api "repos/${REPO}/actions/jobs/${id}/logs" >"$tmp/log.txt" 2>/dev/null; then
      # Strip the timestamp prefix and the ##[error] marker.
      sed -n 's/^[^#]*##\[error\]//p' "$tmp/log.txt" | tr -d '\r' >"$tmp/errs.txt" || true
      if grep -v '^Process completed with exit code' "$tmp/errs.txt" >"$tmp/good.txt" && [ -s "$tmp/good.txt" ]; then
        IFS= read -r err <"$tmp/good.txt" || true
      elif [ -s "$tmp/errs.txt" ]; then
        IFS= read -r err <"$tmp/errs.txt" || true
      fi
    fi
    err="${err:0:$MAX_ERR}"
    [ "$concl" = failure ] && concl=failed
    line="- \`${name}\` ${concl} at step \`${step}\`"
    [ -n "$err" ] && line="${line}: ${err}"
    details="${details}${line}"$'\n'
  done <"$tmp/failed.tsv"
fi

if [ -n "$details" ]; then
  msg="${msg}"$'\n'"${details}"
else
  msg="${msg}"$'\n'"Could not read the failed jobs; open the run."$'\n'
fi

# Whole-message cap, leaving room for the URL line, which must survive.
room=$((MAX_TOTAL - ${#RUN_URL} - 1))
if [ "${#msg}" -gt "$room" ]; then
  msg="${msg:0:$((room - 4))}..."$'\n'
fi
printf '%s%s\n' "$msg" "$RUN_URL"

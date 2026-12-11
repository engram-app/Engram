#!/usr/bin/env bash
# test/scripts/main_push_e2e_test.sh
#
# The e2e suites gate nothing on a main push, so verify.yml does not re-run
# them after a merge. They must still run everywhere they count: branch
# pushes, the nightly, plugin dispatches, and the release gate's
# workflow_dispatch (deploy-prod.yml).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WF="${VERIFY_WF:-$ROOT/.github/workflows/verify.yml}"

PYTHONPATH="$ROOT/test/scripts" python3 - "$WF" <<'PY'
import sys, yaml
from verify_wf import context, job_runs

jobs = yaml.safe_load(open(sys.argv[1]))["jobs"]
errs = []

def expect(ok, msg):
    print(("ok: " if ok else "FAIL: ") + msg)
    if not ok:
        errs.append(msg)

# (label, event, ref, suites should run). schedule and repository_dispatch
# report refs/heads/main too, so the skip must key on the event as well.
CASES = [
    ("main push", "push", "refs/heads/main", False),
    ("branch push", "push", "refs/heads/feat/example", True),
    ("nightly", "schedule", "refs/heads/main", True),
    ("plugin dispatch", "repository_dispatch", "refs/heads/main", True),
    ("release gate dispatch", "workflow_dispatch", "refs/tags/release-v1.2.3", True),
    ("manual dispatch on main", "workflow_dispatch", "refs/heads/main", True),
]
for label, event, ref, want in CASES:
    ctx = context(jobs, event, ref)
    for job in ("e2e-clerk", "e2e-crdt", "e2e-browser"):
        # e2e-browser has always skipped plugin dispatches.
        runs = want and not (job == "e2e-browser" and event == "repository_dispatch")
        expect(job_runs(job, ctx) == runs, f"{job} {'runs' if runs else 'skips'} on {label}")

# The deploy waits on the image the main push publishes; skipped e2e must not
# take it down with them.
expect(job_runs("build-and-publish-image", context(jobs, "push", "refs/heads/main")),
       "build-and-publish-image still runs on main push")

if errs:
    sys.exit(f"main-push-e2e: {len(errs)} failure(s)")
print("main-push-e2e: all tests passed")
PY

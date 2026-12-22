#!/usr/bin/env bash
# test/scripts/obsidian_hosted_trial_test.sh
#
# The hosted trial of one Obsidian group must stay a measurement: nothing
# waits for it, it cannot record a pass, it runs the same tests as the real
# job on a hosted machine, and it stops by itself. Its compose settings are
# checked in obsidian_hosted_settings_test.sh.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TRIAL="${TRIAL_WF:-$ROOT/.github/workflows/obsidian-hosted-trial.yml}"

PYTHONPATH="$ROOT/test/scripts" python3 - "$TRIAL" "$ROOT" <<'PY'
import glob, os, re, sys, yaml
from verify_wf import ev, expect, finish, truthy

path, root = sys.argv[1:3]
expect(os.path.exists(path), "the trial workflow exists")
if not os.path.exists(path):
    finish("obsidian-hosted-trial")
text = open(path).read()
trial = yaml.safe_load(text)
verify = yaml.safe_load(open(f"{root}/.github/workflows/verify.yml"))
jobs, real = trial["jobs"], verify["jobs"]["e2e-crdt-shard"]
job = jobs["e2e-crdt"]

# Nothing waits for it. PyYAML reads the key `on` as True.
on = trial[True]
expect(set(on) == {"schedule", "workflow_dispatch"}, f"it never runs for a push, PR or queue commit (got {sorted(on)})")
for wf in sorted(glob.glob(f"{root}/.github/workflows/*.yml")):
    if os.path.basename(wf) != "obsidian-hosted-trial.yml":
        other = yaml.safe_load(open(wf))
        expect(trial["name"] not in str(other.get(True)) and "obsidian-hosted-trial.yml" not in str(other),
               f"{os.path.basename(wf)} does not wait for it")
names = {j.get("name", k) for k, j in jobs.items()}
taken = {j.get("name", k) for k, j in verify["jobs"].items()} | set(verify["jobs"])
expect(not names & taken, f"no job carries the name of a verify.yml check (got {sorted(names & taken)})")

# It cannot turn a commit red or record a pass.
expect(all(j.get("continue-on-error") is True for j in jobs.values()), "a failed job leaves the run green")
steps = {s.get("id") or s.get("name") or s["uses"]: s for s in job["steps"]}
for step in ("prep", "stack", "tests"):
    expect(steps[step].get("continue-on-error") is True, f"a failed `{step}` step leaves the job green")
expect(trial["permissions"] == {"contents": "read"} and not any("permissions" in j for j in jobs.values()),
       "the token can only read the repo")
expect("record.sh" not in text and "marker_put" not in text, "it never writes a pass marker")
expect(not re.search(r"\$\{\{[^}]*\bsecrets\b", text), "it is given no secret: its files are public")

# A step that failed after its tests passed is no pass, in both jobs.
for name, j in (("trial", job), ("real job", real)):
    summary = next(s for s in j["steps"] if s.get("name") == "Job summary")
    ran = next(s for s in j["steps"] if s.get("uses") == "./.github/actions/obsidian-crdt-tests")
    expect(ran.get("id") == "tests" and summary.get("env") == {"TESTS_OUTCOME": "${{ steps.tests.outcome }}"},
           f"the {name}'s summary knows how the test step ended")

# Hosted, and off our network.
expect(all(j["runs-on"] == "ubuntu-24.04" for j in jobs.values()), "every job is GitHub-hosted")
code = "\n".join(l for l in text.splitlines() if not l.lstrip().startswith("#"))
expect("10.0." not in code, "no LAN address in the trial")

# The same tests with the same settings: both jobs call the same actions.
for action in ("./.github/actions/obsidian-stack", "./.github/actions/obsidian-crdt-tests"):
    expect(all(any(s.get("uses") == action for s in j["steps"]) for j in (job, real)), f"both jobs run {action}")
expect(job["env"]["E2E_SHARD"] == "1" and job["env"]["E2E_SHARDS"] == real["env"]["E2E_SHARDS"],
       "it runs group 1 of the same split")
args = steps["tests"]["with"]
expect(args["run-api-tests"] == "true" and args["run-crdt-tests"] == "true" and not args.get("pattern"),
       "it runs all of the group's tests")

# It stops by itself, and one run at a time.
expect(trial["concurrency"] == {"group": "obsidian-hosted-trial", "cancel-in-progress": False}, "one trial at a time")
expect(all(j.get("timeout-minutes", 999) <= 45 for j in jobs.values()), "every job has a timeout")
# A job that times out is cancelled: a red check on main and no summary.
limits = sum(s.get("timeout-minutes", 0) for s in job["steps"])
expect(limits + 5 <= job["timeout-minutes"], f"the step limits ({limits} min) end before the job's")
def plan_runs(n):
    return truthy(ev(jobs["plan"]["if"], {"github": {"run_number": n}}))
expect(plan_runs(1) and plan_runs(40) and not plan_runs(41), "run 40 is the last one")
expect(job["needs"] == "plan" and job["if"] == "needs.plan.outputs.run == 'true'",
       "the tests run only when the plan says so")
plan = next(s for s in jobs["plan"]["steps"] if s.get("id") == "plan")
expect(plan["run"].strip().endswith("ci/bin/obsidian-trial-plan")
       and re.fullmatch(r"\d{4}-\d\d-\d\d", str(plan["env"]["END_DATE"])), "the plan has an end date")
finish("obsidian-hosted-trial")
PY

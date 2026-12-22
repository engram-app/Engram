#!/usr/bin/env bash
# test/scripts/merge_group_test.sh
#
# Guards verify.yml under the GitHub merge queue (`merge_group` event).
# The queue only merges a PR once every required check (lint, unit-tests,
# ci) reports on the queue commit. A workflow that never fires on
# merge_group, or a required job whose `if:` skips there for the wrong
# reason, stalls or wrongly passes the queue. Nothing else exercises the
# merge_group path until the queue is live, so this evaluates the
# workflow's real expressions against a merge_group context.
#
# The evaluator translates GitHub expression syntax to Python. That is
# sound here because GitHub's && and || return an operand, exactly like
# Python's `and` / `or`.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WF="${VERIFY_WF:-$ROOT/.github/workflows/verify.yml}"

PYTHONPATH="$ROOT/test/scripts" python3 - "$WF" <<'PY'
import re, sys, yaml
from verify_wf import context, expect, finish, gate_args, ev, job_runs, render

wf_path = sys.argv[1]
wf = yaml.safe_load(open(wf_path))
on = wf.get("on", wf.get(True))  # PyYAML reads a bare `on:` key as True
jobs = wf["jobs"]

QUEUE_REF = "refs/heads/gh-readonly-queue/main/pr-2800-0123456789abcdef0123456789abcdef01234567"
QUEUE = context(jobs, "merge_group", QUEUE_REF)
BRANCH = context(jobs, "push", "refs/heads/feat/example")
MAIN = context(jobs, "push", "refs/heads/main")

# 1. The workflow fires on merge_group's only activity type.
mg = (on or {}).get("merge_group")
expect(isinstance(mg, dict) and mg.get("types") == ["checks_requested"],
       "on.merge_group.types is [checks_requested]")

# 2. Every required check is emitted by a job that RUNS on the queue commit.
#    A fingerprint-intended skip would also pass, but the queue tree is new
#    content far more often than not, and a skip for the wrong reason (an
#    event filter) would let the queue merge with nothing verified.
REQUIRED = ["lint", "unit-tests", "ci"]
for check in REQUIRED:
    name = next((j for j, d in jobs.items() if d.get("name", j) == check), None)
    expect(name is not None, f"required check '{check}' is a job in verify.yml")
    if name:
        expect(job_runs(name, QUEUE), f"required check '{check}' runs on merge_group")

# 3. Everything `ci` aggregates also runs on the queue commit, so the queue
#    verdict matches what strict up-to-date used to prove on the branch.
#    version-check is the one exception: it checks the branch's mix.exs bump
#    and `ci` already accepts its skip.
for need in jobs["ci"]["needs"]:
    if need == "version-check":
        continue
    expect(job_runs(need, QUEUE), f"ci dependency '{need}' runs on merge_group")

# A collector in `ci.needs` proves nothing unless its parts run there too.
for part in jobs["native"]["needs"]:
    expect(job_runs(part, QUEUE), f"native's part '{part}' runs on merge_group")

# 4. ...and `ci` treats none of those as an intended skip there.
for gate, expr in gate_args(jobs):
    expect(ev(expr, QUEUE) is False, f"ci does not count a merge_group skip of '{gate}' as intended")

# 5. Report-only e2e and every publish/deploy/alert job stay out of the queue.
#    e2e uses the heavy runners and gates nothing (main_push_e2e_test.sh
#    covers the main push that follows).
for name in ["e2e-clerk-shard", "e2e-clerk", "e2e-crdt-shard", "e2e-crdt", "headless-protocol", "e2e-browser-shard", "e2e-browser", "version-check",
             "huge-notes", "pg-repack", "build-and-publish-image", "mirror-image-to-ecr",
             "submit-dep-graph", "deploy-frontend", "alert-ci-failure", "ledger-append",
             "report-e2e-to-plugin"]:
    expect(not job_runs(name, QUEUE), f"'{name}' does not run on merge_group")

# 6. Concurrency: a queue run is never cancelled by another queue run.
#    Each one gets its own group (run_id), like main.
group = render(wf["concurrency"]["group"], QUEUE)
expect(group == "verify-merge_group-4242", f"merge_group concurrency group is per run (got {group})")
expect(render(wf["concurrency"]["group"], BRANCH) == "verify-push-refs/heads/feat/example",
       "branch push concurrency group is unchanged")
expect(render(wf["concurrency"]["group"], MAIN) == "verify-push-4242",
       "main push concurrency group is unchanged")

# 7. Branch and main pushes are unchanged where this PR touched them.
expect(job_runs("migration-gates", BRANCH), "migration-gates still runs on branch pushes")
expect(not job_runs("migration-gates", MAIN), "migration-gates still skips on main")
expect(job_runs("e2e-clerk", BRANCH), "e2e still runs on branch pushes")

# 8. A [e2e: suite/pattern] tag in the squash message must not make the queue
#    commit a targeted (non-mergeable) run, as on main.
skips = next(s["run"] for s in jobs["fingerprint"]["steps"] if s.get("id") == "skips")
expect(re.search(r'\[ "\$\{\{ github\.event_name \}\}" = "merge_group" \] && IS_QUEUE=true', skips) is not None
       and '[ "$IS_QUEUE" != true ]' in skips,
       "targeted [e2e: ...] tags are ignored on merge_group")

# 9. The open-PR migration-version scan identifies itself by branch name, and
#    the queue branch matches no PR, so it must not run in the queue.
mg_steps = jobs["migration-gates"]["steps"]
vstep = next(s for s in mg_steps if s.get("name", "").startswith("Migration versions unique"))
def open_prs_guarded(run):
    # The shell `if` that wraps the open-prs call, comments ignored, must
    # itself exclude merge_group.
    code = [l for l in run.splitlines() if l.strip() and not l.lstrip().startswith("#")]
    i = next((k for k, l in enumerate(code) if "check_migration_versions.sh open-prs" in l), None)
    guard = next((l for l in reversed(code[:i]) if l.lstrip().startswith("if ")), "") if i else ""
    return '"${{ github.event_name }}" != "merge_group"' in guard
expect(open_prs_guarded(vstep["run"]),
       "open-PR migration-version scan is skipped on merge_group")

# 10. prebuild-mix compiles on our own runners, so it runs only for a branch
#     that changed a migration (plus its rarer users). migration-gates still
#     runs either way: skipped, `ci` would eject every queue entry.
import copy
def migration_run(jobs, event, ref, migrations):
    # `context` answers "false" for every fingerprint output; patch the one
    # job output that decides this, through the expression that exposes it.
    j = copy.deepcopy(jobs)
    for d in j.values():
        for key in ("if", "runs-on"):
            if isinstance(d.get(key), str):
                d[key] = d[key].replace("needs.fingerprint.outputs.migrations", f"'{migrations}'")
    return j, context(j, event, ref)

for event, ref in (("merge_group", QUEUE_REF), ("push", "refs/heads/feat/example")):
    for migrations, prebuild, hosted in (("false", False, True), ("true", True, False), ("", True, False)):
        j, ctx = migration_run(jobs, event, ref, migrations)
        what = f"{event}, migrations={migrations!r}"
        expect(job_runs("prebuild-mix", ctx) == prebuild, f"prebuild-mix {'runs' if prebuild else 'skips'} on {what}")
        expect(job_runs("migration-gates", ctx), f"migration-gates runs on {what}")
        labels = ev(j["migration-gates"]["runs-on"], ctx)
        expect(("ubuntu-24.04" in labels) == hosted and ("self-hosted" in labels) != hosted,
               f"migration-gates runner on {what}: {labels}")

# A failed or cancelled compile is never read as a skip.
for bad in ("failure", "cancelled"):
    for migrations in ("true", "false"):
        j, ctx = migration_run(jobs, "merge_group", QUEUE_REF, migrations)
        ctx["needs"]["prebuild-mix"]["result"] = bad
        expect(not ev(j["migration-gates"]["if"], ctx), f"migration-gates waits on a {bad} prebuild-mix (migrations={migrations})")

# Its other users still get it.
expect(job_runs("prebuild-mix", migration_run(jobs, "schedule", "refs/heads/main", "false")[1]), "prebuild-mix runs on the nightly")

# After a merge nothing that staging waits for may queue for our own runners,
# and `ci` (which every publish needs) must not wait for a LAN compile.
main_ctx = migration_run(jobs, "push", "refs/heads/main", "false")[1]
expect(not job_runs("prebuild-mix", main_ctx), "prebuild-mix does not run on a main push")
for name in ("build-and-publish-image", "publish-image-arm64", "mirror-image-to-ecr", "bump-staging", "kwsearch-arm64-main"):
    expect("self-hosted" not in jobs[name]["runs-on"], f"{name} is GitHub-hosted")

# 11. Check 9 must read code, not prose: a comment that mentions
#     merge_group cannot stand in for the guard itself.
unguarded = vstep["run"].replace(' && [ "${{ github.event_name }}" != "merge_group" ]', "")
expect(not open_prs_guarded(unguarded),
       "self-test: check 9 fails when only a comment mentions merge_group")

finish("merge_group")
PY

# 12. Immutable-migrations check (static checks) on a queue commit. The
#     queue stacks one squash commit per PR: main <- A <- B. A edits an
#     applied migration under [allow-migration-edit]; B is unrelated. B's
#     run must not inherit A's edit while reading only B's message, or every
#     PR queued behind A is ejected. B editing one itself still fails.
STEP_RUN=$(python3 - "$WF" <<'PY'
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
print(next(s["run"] for s in wf["jobs"]["static-checks"]["steps"]
           if s.get("name") == "Check migrations are not modified in place"))
PY
)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
queue_case() { # $1 = commit B's change: "unrelated" | "edit"
  local d="$TMP/$1" mig=priv/repo/migrations/20260101000000_a.exs
  git init -q --bare "$d/origin.git"
  git init -q -b main "$d/w"
  (
    cd "$d/w"
    git config user.email t@t; git config user.name t; git config commit.gpgsign false
    git remote add origin "$d/origin.git"
    mkdir -p priv/repo/migrations
    echo v1 > "$mig"; git add -A; git commit -qm "feat: base"; git push -q origin main
    echo v2 > "$mig"; git commit -qam "fix: amend [allow-migration-edit]"
    if [ "$1" = edit ]; then echo v3 > "$mig"; else echo b > other.txt; git add other.txt; fi
    git commit -qam "feat: b"
    GITHUB_REF=refs/heads/gh-readonly-queue/main/pr-2-abc GITHUB_EVENT_NAME=merge_group \
      PR_LABELS=null bash -c "$STEP_RUN" >/dev/null 2>&1
  )
}
if queue_case unrelated; then echo "ok: queue entry behind an [allow-migration-edit] PR is not blamed for its edit"
else echo "FAIL: queue entry behind an [allow-migration-edit] PR fails the immutable-migrations check" >&2; exit 1; fi
if queue_case edit; then echo "FAIL: a queue entry that edits an applied migration itself passes" >&2; exit 1
else echo "ok: a queue entry that edits an applied migration itself still fails"; fi
echo "merge_group: immutable-migrations queue cases passed"

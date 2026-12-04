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

python3 - "$WF" <<'PY'
import re, sys, yaml

wf_path = sys.argv[1]
wf = yaml.safe_load(open(wf_path))
on = wf.get("on", wf.get(True))  # PyYAML reads a bare `on:` key as True
jobs = wf["jobs"]
errs = []

TOKEN = re.compile(r"""
    (?P<str>'(?:[^']|'')*')
  | (?P<op>==|!=|&&|\|\||!|\(|\)|,)
  | (?P<num>\d+(?:\.\d+)?)
  | (?P<id>[A-Za-z_][\w.\-*]*)
  | (?P<ws>\s+)
""", re.X)

def lookup(ctx, path):
    cur = ctx
    for part in path.split("."):
        if isinstance(cur, dict) and part in cur:
            cur = cur[part]
        else:
            return None
    return cur

def to_py(expr, ctx):
    out, pos, toks = [], 0, []
    while pos < len(expr):
        m = TOKEN.match(expr, pos)
        if not m:
            raise ValueError(f"cannot tokenize at {expr[pos:]!r}")
        pos = m.end()
        if m.lastgroup != "ws":
            toks.append((m.lastgroup, m.group()))
    for i, (kind, val) in enumerate(toks):
        nxt = toks[i + 1][1] if i + 1 < len(toks) else None
        if kind == "str":
            out.append(repr(val[1:-1].replace("''", "'")))
        elif kind == "num":
            out.append(val)
        elif kind == "op":
            out.append({"&&": " and ", "||": " or ", "!": " not "}.get(val, val))
        elif val in ("true", "false", "null"):
            out.append({"true": "True", "false": "False", "null": "None"}[val])
        elif nxt == "(":
            out.append("fn_" + val)
        else:
            out.append(repr(lookup(ctx, val)))
    return "".join(out)

FNS = {
    "fn_startsWith": lambda s, p: str(s or "").lower().startswith(str(p).lower()),
    "fn_contains": lambda h, n: (n in h) if isinstance(h, list) else str(n).lower() in str(h or "").lower(),
    "fn_fromJSON": lambda s: __import__("json").loads(s),
    "fn_cancelled": lambda: False,
    "fn_always": lambda: True,
    "fn_success": lambda: True,
    "fn_failure": lambda: False,
}

def strip(expr):
    expr = str(expr).strip()
    m = re.fullmatch(r"\$\{\{(.*)\}\}", expr, re.S)
    return m.group(1) if m else expr

def ev(expr, ctx, fns=None):
    return eval(to_py(strip(expr), ctx), dict(FNS, **(fns or {})))

def render(template, ctx):
    return re.sub(r"\$\{\{(.*?)\}\}", lambda m: str(ev(m.group(1), ctx)), template)

def truthy(v):
    return bool(v) and v != "false"

STATUS_FN = re.compile(r"\b(always|cancelled|success|failure)\s*\(")

def needs_of(d):
    n = d.get("needs", [])
    return [n] if isinstance(n, str) else n

def job_result(d, ctx):
    # GitHub prefixes an `if:` that calls no status function with an
    # implicit success(): every job in `needs` must have succeeded, so a
    # skipped dependency skips this job too, whatever its own `if:` says.
    deps_ok = all(ctx["needs"][n]["result"] == "success" for n in needs_of(d))
    cond = d.get("if")
    if cond is None:
        return "success" if deps_ok else "skipped"
    if not STATUS_FN.search(str(cond)) and not deps_ok:
        return "skipped"
    fns = {"fn_success": lambda: deps_ok,
           "fn_failure": lambda: any(ctx["needs"][n]["result"] == "failure" for n in needs_of(d))}
    return "success" if truthy(ev(cond, ctx, fns)) else "skipped"

def context(event, ref, actor="Rasbandit", J=None):
    J = jobs if J is None else J
    ctx = {"github": {
        "event_name": event, "ref": ref, "ref_name": ref.removeprefix("refs/heads/"),
        "actor": actor, "run_id": "4242", "repository": "engram-app/Engram",
        "event": {"inputs": {}, "client_payload": {}},
    }, "inputs": {}}
    fp_outputs = {k: "false" for k in J["fingerprint"]["outputs"]}
    fp_outputs.update({"e2e-target-suite": "", "e2e-target-pattern": ""})
    fp_outputs["bot-pr"] = str(ev(J["fingerprint"]["outputs"]["bot-pr"], ctx)).lower()
    ctx["needs"] = {name: {"result": "success", "outputs": {}} for name in J}
    ctx["needs"]["fingerprint"]["outputs"] = fp_outputs
    # A job that does not run reports `skipped` to its dependents. Settle
    # that to a fixed point so chained `needs.X.result` reads are honest.
    for _ in range(len(J) + 1):
        changed = False
        for name, d in J.items():
            res = job_result(d, ctx)
            if ctx["needs"][name]["result"] != res:
                ctx["needs"][name]["result"], changed = res, True
        if not changed:
            break
    return ctx

QUEUE_REF = "refs/heads/gh-readonly-queue/main/pr-2800-0123456789abcdef0123456789abcdef01234567"
QUEUE = context("merge_group", QUEUE_REF)
BRANCH = context("push", "refs/heads/feat/example")
MAIN = context("push", "refs/heads/main")

def job_runs(name, ctx):
    return ctx["needs"][name]["result"] == "success"

def expect(ok, msg):
    if not ok:
        errs.append(msg)
    else:
        print(f"ok: {msg}")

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

# 4. ...and `ci` treats none of those as an intended skip there.
run = next(s["run"] for s in jobs["ci"]["steps"] if s.get("name") == "Check required jobs")
for gate, expr in re.findall(r'"([\w-]+):\$\{\{ needs\.[\w-]+\.result \}\}:\$\{\{ (.*?) \}\}"', run):
    expect(ev(expr, QUEUE) is False, f"ci does not count a merge_group skip of '{gate}' as intended")

# 5. Report-only e2e and every publish/deploy/alert job stay out of the queue.
#    e2e uses the heavy runners and gates nothing; the main push that follows
#    the merge runs it exactly as before.
for name in ["e2e-clerk", "e2e-crdt", "headless-protocol", "e2e-browser", "version-check",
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

# 10. The evaluator itself must model GitHub's implicit success(): a job
#     whose `if:` has no status function is skipped when any job it needs
#     did not succeed. Without that, a change that skips prebuild-mix on
#     merge_group would read as "lint runs" here while GitHub skips lint,
#     unit-tests and migration-gates, and `ci` ejects every queue entry.
import copy
mutant = copy.deepcopy(jobs)
mutant["prebuild-mix"]["if"] = "github.event_name != 'merge_group'"
mq = context("merge_group", QUEUE_REF, J=mutant)
for name in ["lint", "unit-tests", "migration-gates"]:
    expect(mq["needs"][name]["result"] == "skipped",
           f"self-test: '{name}' skips when the prebuild-mix it needs skips (implicit success())")

# 11. Check 9 must read code, not prose: a comment that mentions
#     merge_group cannot stand in for the guard itself.
unguarded = vstep["run"].replace(' && [ "${{ github.event_name }}" != "merge_group" ]', "")
expect(not open_prs_guarded(unguarded),
       "self-test: check 9 fails when only a comment mentions merge_group")

if errs:
    print("\n".join("FAIL: " + e for e in errs), file=sys.stderr)
    sys.exit(1)
print("merge_group: all checks passed")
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

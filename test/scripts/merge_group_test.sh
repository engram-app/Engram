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

def ev(expr, ctx):
    return eval(to_py(strip(expr), ctx), dict(FNS))

def render(template, ctx):
    return re.sub(r"\$\{\{(.*?)\}\}", lambda m: str(ev(m.group(1), ctx)), template)

def truthy(v):
    return bool(v) and v != "false"

def context(event, ref, actor="Rasbandit"):
    ctx = {"github": {
        "event_name": event, "ref": ref, "ref_name": ref.removeprefix("refs/heads/"),
        "actor": actor, "run_id": "4242", "repository": "engram-app/Engram",
        "event": {"inputs": {}, "client_payload": {}},
    }, "inputs": {}}
    fp_outputs = {k: "false" for k in jobs["fingerprint"]["outputs"]}
    fp_outputs.update({"e2e-target-suite": "", "e2e-target-pattern": ""})
    fp_outputs["bot-pr"] = str(ev(jobs["fingerprint"]["outputs"]["bot-pr"], ctx)).lower()
    ctx["needs"] = {name: {"result": "success", "outputs": {}} for name in jobs}
    ctx["needs"]["fingerprint"]["outputs"] = fp_outputs
    # A job that does not run reports `skipped` to its dependents. Settle
    # that to a fixed point so chained `needs.X.result` reads are honest.
    for _ in range(len(jobs)):
        changed = False
        for name, d in jobs.items():
            cond = d.get("if")
            res = "success" if cond is None or truthy(ev(cond, ctx)) else "skipped"
            if ctx["needs"][name]["result"] != res:
                ctx["needs"][name]["result"], changed = res, True
        if not changed:
            break
    return ctx

QUEUE = context("merge_group", "refs/heads/gh-readonly-queue/main/pr-2800-0123456789abcdef0123456789abcdef01234567")
BRANCH = context("push", "refs/heads/feat/example")
MAIN = context("push", "refs/heads/main")

def job_runs(name, ctx):
    cond = jobs[name].get("if")
    return True if cond is None else truthy(ev(cond, ctx))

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
expect("merge_group" in vstep["run"] and "open-prs" in vstep["run"],
       "open-PR migration-version scan is skipped on merge_group")

if errs:
    print("\n".join("FAIL: " + e for e in errs), file=sys.stderr)
    sys.exit(1)
print("merge_group: all checks passed")
PY

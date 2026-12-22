"""Shared parsing of .github/workflows/verify.yml for the CI self-check scripts
(check_gates_test.sh, merge_group_test.sh, runner_pool_test.sh,
main_push_e2e_test.sh). One source of
truth for how the `ci` job's check-gates call is read and how GitHub
expressions are evaluated, so the checks cannot drift apart.
"""
import json
import re
import sys

_failures = []

def expect(ok, msg):
    print(("ok: " if ok else "FAIL: ") + msg)
    if not ok:
        _failures.append(msg)

def finish(name):
    if _failures:
        sys.exit(f"{name}: {len(_failures)} failure(s)")
    print(f"{name}: all tests passed")

GATE_ARG = re.compile(r'"([\w-]+):\$\{\{ needs\.[\w-]+\.result \}\}:\$\{\{ (.*?) \}\}"')


def gate_args(jobs):
    """[(gate, SKIP_INTENDED expression)] from `ci`'s check-gates call."""
    run = next(s["run"] for s in jobs["ci"]["steps"] if s.get("name") == "Check required jobs")
    return GATE_ARG.findall(run)


# GitHub expression evaluator. Translates expression syntax to Python, which
# is sound because GitHub's && and || return an operand, exactly like
# Python's `and` / `or`.
TOKEN = re.compile(r"""
    (?P<str>'(?:[^']|'')*')
  | (?P<op>==|!=|<=|>=|<|>|&&|\|\||!|\(|\)|,)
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
    "fn_fromJSON": lambda s: json.loads(s),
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

def context(J, event, ref, actor="Rasbandit"):
    """Evaluate every job's `if:` for one trigger; ctx["needs"] holds results."""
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

def job_runs(name, ctx):
    return ctx["needs"][name]["result"] == "success"

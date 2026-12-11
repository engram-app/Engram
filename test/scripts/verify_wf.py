"""Shared parsing of .github/workflows/verify.yml for the CI self-check scripts
(check_gates_test.sh, merge_group_test.sh, runner_pool_test.sh). One source of
truth for how the `ci` job's check-gates call is read and how GitHub
expressions are evaluated, so the checks cannot drift apart.
"""
import json
import re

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

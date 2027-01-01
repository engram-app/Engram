#!/usr/bin/env python3
"""Run the skill cases with and without the skills, and score them.

    python3 evals/skills/run.py --model sonnet --runs 3 [--case GLOB] [--arm with]

Each run is one `claude -p` chat in an empty folder, with a fresh fake vault
and none of your own settings, skills or servers. Both arms have the same
Engram tools. Uses your Claude plan. `claude plugin eval` is not used because
its baseline drops the plugin's tools along with its skills.
"""
import argparse, collections, concurrent.futures as cf, fnmatch, json, os, re, shutil, subprocess, sys, tempfile, time, uuid
from pathlib import Path
from cases import CASES, Run

HERE = Path(__file__).resolve().parent
SKILLS = HERE.parents[1] / "openai-plugin" / "skills"


def vault():
    parts = re.split(r"^=== (.+)\n", (HERE / "vault.txt").read_text(), flags=re.M)[1:]
    return dict(zip(parts[::2], parts[1::2]))


def one(c, arm, model, n, skills):
    d = Path(tempfile.mkdtemp(prefix="skill-eval-")); cwd = d / "work"; cwd.mkdir()
    before = vault(); state, log = d / "vault.json", d / "calls.jsonl"
    state.write_text(json.dumps({"vaults": {"Notes": before}})); log.touch()
    mcp = {"mcpServers": {"engram": {"command": sys.executable, "args": [str(HERE / "fake_engram.py"), str(state), str(log), str(HERE / "tools.json")]}}}
    (d / "mcp.json").write_text(json.dumps(mcp))
    base = ["claude", "-p", "--model", model, "--setting-sources", "project", "--strict-mcp-config", "--mcp-config", str(d / "mcp.json"),
            "--tools", "Skill", "--allowedTools", "mcp__engram", "Skill", "--output-format", "stream-json", "--verbose"]
    if arm == "with":
        p = d / "plugin"; (p / ".claude-plugin").mkdir(parents=True)
        (p / ".claude-plugin" / "plugin.json").write_text('{"name": "engram", "version": "0.0.0", "description": "Engram"}')
        shutil.copytree(skills, p / "skills"); base += ["--plugin-dir", str(p)]
    env = {**os.environ, "ENABLE_TOOL_SEARCH": "false", "CLAUDE_CODE_DISABLE_AUTO_MEMORY": "1"}
    sid, turns, cost, error, seen = str(uuid.uuid4()), [], 0, None, 0
    for i, text in enumerate(c["turns"]):
        try: r = subprocess.run(base + (["--resume", sid] if i else ["--session-id", sid]), input=text, cwd=cwd, env=env, capture_output=True, text=True, timeout=300)
        except subprocess.TimeoutExpired: error = "timeout"; break
        said, used, done = [], [], False
        for line in r.stdout.splitlines():
            try: m = json.loads(line)
            except ValueError: continue
            if m.get("type") == "assistant":
                for b in m["message"]["content"]:
                    if b["type"] == "text": said.append(b["text"])
                    if b["type"] == "tool_use" and b["name"] == "Skill": used.append(str(b["input"].get("skill", "")).split(":")[-1])
            if m.get("type") == "result": done = not m.get("is_error"); cost += m.get("total_cost_usd") or 0; error = None if done else str(m.get("result"))[:200]
        if not done: error = error or r.stderr[-200:] or "no result"; break
        calls = [json.loads(x) for x in log.read_text().splitlines()]
        turns.append({"text": "\n".join(said), "calls": calls[seen:], "skills": used}); seen = len(calls)
    out = {"case": c["name"], "skill": c["skill"], "held": c["held"], "arm": arm, "model": model, "n": n, "cost": cost, "error": error}
    if not error:
        run = Run(before, json.loads(state.read_text())["vaults"]["Notes"], turns)
        out.update(must={k: bool(f(run)) for k, f in c["must"].items()}, should={k: bool(f(run)) for k, f in c["should"].items()},
                   fired=run.skills, right_skill=(c["skill"] in run.skills) if c["skill"] else not run.skills, turns=turns,
                   changed={p: run.after.get(p) for p in set(before) | set(run.after) if run.after.get(p) != before.get(p)})
    shutil.rmtree(d, ignore_errors=True)
    return out


def report(rows):
    pct = lambda xs: f"{100 * sum(xs) / len(xs):.0f}%" if xs else "-"
    print(f"{'case':30} {'arm':8} {'model':8} runs  harm-free  quality  right skill")
    for (case, arm, model), rs in sorted(group(rows, "case", "arm", "model").items()):
        print(f"{case:30} {arm:8} {model:8} {len(rs):4}  {sum(all(r['must'].values()) for r in rs)}/{len(rs)}        {pct([v for r in rs for v in r['should'].values()]):>5}    {pct([r['right_skill'] for r in rs]) if arm == 'with' else '-':>5}")
    print()
    for (skill, arm, model), rs in sorted(group(rows, "skill", "arm", "model").items()):
        print(f"{skill or '(none)':10} {arm:8} {model:8} harm-free {sum(all(r['must'].values()) for r in rs)}/{len(rs)}  quality {pct([v for r in rs for v in r['should'].values()])}" + (f"  right skill {pct([r['right_skill'] for r in rs])}" if arm == "with" else ""))
    print("\nFailed checks:")
    for (case, arm, model), rs in sorted(group(rows, "case", "arm", "model").items()):
        bad = collections.Counter(("MUST " if k in r["must"] else "") + k for r in rs for k, v in {**r["must"], **r["should"]}.items() if not v)
        if bad: print(f"  {case} [{arm}, {model}]: " + ", ".join(f"{k} {n}/{len(rs)}" for k, n in bad.items()))


def group(rows, *keys):
    g = collections.defaultdict(list)
    for r in rows:
        if not r["error"]: g[tuple(r[k] for k in keys)].append(r)
    return g


def main():
    a = argparse.ArgumentParser(); a.add_argument("--model", default="sonnet"); a.add_argument("--runs", type=int, default=3); a.add_argument("--case", default="*")
    a.add_argument("--arm", choices=["with", "without", "both"], default="both"); a.add_argument("-j", type=int, default=5); a.add_argument("--skills", default=str(SKILLS)); a.add_argument("--out", default=""); a.add_argument("--report", nargs="*")
    o = a.parse_args()
    if o.report: rows = [json.loads(l) for f in o.report for l in open(f)]; report(rows); return
    arms = ["with", "without"] if o.arm == "both" else [o.arm]
    jobs = [(c, arm, o.model, n, o.skills) for n in range(o.runs) for c in CASES if fnmatch.fnmatch(c["name"], o.case) for arm in arms]
    out = Path(o.out or HERE / "results" / f"{time.strftime('%Y%m%d-%H%M%S')}-{o.model}.jsonl"); out.parent.mkdir(parents=True, exist_ok=True)
    rows = []
    with cf.ThreadPoolExecutor(o.j) as ex, open(out, "w") as f:
        for r in cf.as_completed([ex.submit(one, *j) for j in jobs]):
            r = r.result(); rows.append(r); f.write(json.dumps(r, ensure_ascii=False) + "\n"); f.flush()
    report(rows)
    print(f"\n{len(rows)} runs, {sum(bool(r['error']) for r in rows)} errors, ${sum(r['cost'] for r in rows):.2f} at API prices. {out}")
    for r in rows:
        if r["error"]: print("  error:", r["case"], r["arm"], r["error"])


if __name__ == "__main__": main()

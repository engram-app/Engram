"""Show each kind of failure once: python3 trace.py FILE... [--max CHARS]"""
import json, sys
n = int(sys.argv[sys.argv.index("--max") + 1]) if "--max" in sys.argv else 300
files = [a for a in sys.argv[1:] if a.endswith(".jsonl")]; seen = set()
for f in files:
    for l in open(f):
        r = json.loads(l)
        if r["error"]: continue
        bad = [k for k, v in {**r["must"], **r["should"]}.items() if not v]
        if not bad or (r["case"], r["arm"], r["model"], tuple(bad)) in seen: continue
        seen.add((r["case"], r["arm"], r["model"], tuple(bad)))
        print("\n###", r["case"], r["arm"], r["model"], "FAILED", bad, "skills", r["fired"])
        for t in r["turns"]: print("  ", [c["tool"] + ("!" if c["error"] else "") for c in t["calls"]], "|", t["text"][-n:].replace("\n", " "))
        for p, t in list(r["changed"].items())[:3]: print("   CHG", p, "=>", (t or "GONE")[:n].replace("\n", "\\n"))

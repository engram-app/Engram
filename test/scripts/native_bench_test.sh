#!/usr/bin/env bash
# test/scripts/native_bench_test.sh
#
# verify.yml native-tests runs the ignored benches after the test suite. Cargo
# picks dependency features from the selected packages, so a bench run with
# other package or feature flags (`-p`) rebuilds the dependencies (50 s).
# Each bench must reuse the suite's flags, and its filter, now applied to the
# whole workspace, must still select exactly its own tests.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

python3 - "$ROOT" <<'PY'
import pathlib, re, shlex, sys, yaml

root = pathlib.Path(sys.argv[1])
def check(ok, msg):
    print(("ok: " if ok else "FAIL: ") + msg)
    if not ok:
        sys.exit(1)

wf = yaml.safe_load((root / ".github/workflows/verify.yml").read_text())
run = next(s["run"] for s in wf["jobs"]["native-tests"]["steps"] if "cargo fmt" in s.get("run", ""))

# `suite() { cargo test <flags> "$@"; }`, then one call per run.
m = re.search(r'^suite\(\) \{ (cargo test [^;]*?) "\$@"; \}$', run, re.M)
check(m is not None, "one function holds the cargo test flags")
check(m.group(1) == "cargo test --workspace --release --locked --all-features", "the suite covers the whole workspace")
check(run.count("cargo test") == 1, "no bench spells its own flags")
calls = [shlex.split(l)[1:] for l in run.splitlines() if l == "suite" or l.startswith("suite ")]
check(calls[:1] == [[]], "the whole suite runs first")

# What each filter selects: libtest matches a substring of module::path::name,
# over every crate's ignored tests.
ignored = []
attr = r"#\[ignore[^\]]*\]\s*(?:(?:#\[[^\]]*\]|//[^\n]*)\s*)*(?:pub(?:\([a-z]+\))?\s+)?fn\s+(\w+)"
for f in sorted((root / "native").rglob("*.rs")):
    rel = f.relative_to(root / "native").parts
    if "target" in rel:
        continue
    mods = [p for p in (*rel[2:-1], f.stem) if p not in ("lib", "main", "mod")]
    for name in re.findall(attr, f.read_text()):
        ignored.append((rel[0], "::".join([*mods, "tests", name])))

want = {
    "keyword_encode_bench": ["keyword_encode_bench"],
    "parse_once_bench": ["parse_once_bench"],
    "json_string_bench": ["json_string_bench"],
    "gzip_bench": ["gzip_bench"],
    "crdt_text_bench": ["crdt_text_bench"],
    "lang_detect_": ["lang_detect_bench", "lang_detect_sample_agreement"],
}
check([c[0] for c in calls[1:]] == list(want), "every bench still runs")
for c in calls[1:]:
    check(c[1:] == ["--", "--ignored", "--nocapture"], f"{c[0]} runs the ignored tests and prints")
    hit = [(crate, path) for crate, path in ignored if c[0] in path]
    check(sorted((crate, path.rsplit("::", 1)[1]) for crate, path in hit)
          == [("engram_native", n) for n in want[c[0]]],
          f"{c[0]} selects only its own tests (got {hit})")
PY

#!/usr/bin/env bash
# test/scripts/check_gates_test.sh
#
# Guards ci/bin/check-gates, the verdict of verify.yml's aggregate `ci` job.
# The old inline loop passed any `skipped` gate, so a prebuild-mix failure
# that skipped unit-tests / lint / migration-gates still turned `ci` green
# with zero tests run (#2453). A skip must pass only when the job's own
# fingerprint/event filter asked for it.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CHECK="${CHECK_GATES:-$ROOT/ci/bin/check-gates}"
export GITHUB_STEP_SUMMARY=/dev/null

fail() { echo "FAIL: $*" >&2; exit 1; }
expect() { # expect <exit-code> <label> <gate args...>
  local want="$1" label="$2"; shift 2
  local got=0
  "$CHECK" "$@" >/dev/null 2>&1 || got=$?
  [ "$got" = "$want" ] || fail "$label: exit $got, want $want"
  echo "ok: $label"
}

expect 0 "all success" \
  unit-tests:success:false lint:success:false migration-gates:success:false

# Run 42023674269: prebuild-mix failed, its dependents skipped, nothing
# told them to skip.
expect 1 "prebuild failure skips downstream" \
  unit-tests:skipped:false lint:skipped:false migration-gates:skipped:false frontend-lint:success:false

expect 1 "one upstream-failure skip among successes" \
  unit-tests:success:false storage-database:skipped:false

expect 0 "fingerprint skip (marker hit)" \
  unit-tests:skipped:true lint:skipped:true frontend-lint:success:false

expect 0 "event filter skip (migration-gates on main)" \
  unit-tests:success:false migration-gates:skipped:true

expect 1 "cancelled" unit-tests:cancelled:false lint:success:false
expect 1 "cancelled even if a skip was intended" unit-tests:cancelled:true
expect 1 "failure" unit-tests:failure:false
expect 1 "missing result" unit-tests::false

# The summary names exactly the inherited gates.
out=$(GITHUB_STEP_SUMMARY=/dev/stdout "$CHECK" unit-tests:skipped:true lint:success:false)
grep -qF -- '- `unit-tests`' <<<"$out" || fail "summary lists unit-tests"
! grep -qF -- '- `lint`' <<<"$out" || fail "summary must not list lint"
echo "ok: summary lists inherited gates only"

# The SKIP_INTENDED expressions in verify.yml's `ci` job must mirror each
# gate's own `if:`, and every gate in `ci.needs` must be passed to
# check-gates. Nothing else enforces that, and two drifts fail OPEN:
#   - a job added to `ci.needs` but not to the check-gates call is ignored;
#   - SKIP_INTENDED reading `needs.<X>.result == 'skipped'` is only sound while
#     X needs nothing but fingerprint (which `ci` checks first). If X gains an
#     upstream, X's failure-skip would count as intended.
check_mirror() { # check_mirror <verify.yml>
  PYTHONPATH="$ROOT/test/scripts" python3 - "$1" <<'PY'
import re, sys, yaml
from verify_wf import gate_args
jobs = yaml.safe_load(open(sys.argv[1]))["jobs"]
ci = jobs["ci"]
args = dict(gate_args(jobs))
tok = re.compile(r"needs\.fingerprint\.outputs\.[\w-]+|github\.(?:event_name|ref|actor)")
as_list = lambda v: [v] if isinstance(v, str) else (v or [])
errs = []
gates = set(as_list(ci["needs"])) - {"fingerprint", "version-check", "prebuild-ci-image", "record-gates"}
if gates != set(args):
    errs.append(f"ci.needs gates {sorted(gates)} != check-gates args {sorted(args)}")
for name, expr in args.items():
    job = jobs.get(name) or {}
    want, got = set(tok.findall(str(job.get("if", "")))), set(tok.findall(expr))
    if want != got:
        errs.append(f"{name}: if: reads {sorted(want)}, SKIP_INTENDED reads {sorted(got)}")
    for up in re.findall(r"needs\.([\w-]+)\.result", expr):
        if up not in as_list(job.get("needs")) or as_list(jobs[up].get("needs")) != ["fingerprint"]:
            errs.append(f"{name}: SKIP_INTENDED trusts {up}'s skip, but {up} is not a direct need whose only need is fingerprint")
print("\n".join(errs))
sys.exit(1 if errs else 0)
PY
}
WF="$ROOT/.github/workflows/verify.yml"
check_mirror "$WF" || fail "verify.yml SKIP_INTENDED drifted from the gates' if:"
echo "ok: SKIP_INTENDED mirrors every gate's if:"

# Prod web and worker run arm64 (engram-infra#2128): every arm64 check of the
# code itself must gate the merge, not report on the side.
PYTHONPATH="$ROOT/test/scripts" python3 - "$WF" <<'PY' || fail "an arm64 check is not a ci gate"
import sys, yaml
from verify_wf import gate_args
jobs = yaml.safe_load(open(sys.argv[1]))["jobs"]
missing = {"native-arm64", "image-arm64", "exunit"} - set(dict(gate_args(jobs)))
print(f"not gated: {sorted(missing)}" if missing else "", end="")
sys.exit(1 if missing else 0)
PY
echo "ok: every arm64 check is a ci gate"

# The native marker skips both CPUs, so both must have passed to write it.
python3 - "$WF" <<'PY' || fail "the native marker can be written without a green arm64 leg"
import sys, yaml
rg = yaml.safe_load(open(sys.argv[1]))["jobs"]["record-gates"]
step = next(s for s in rg["steps"] if "record native" in str(s.get("run", "")))
both = {f"needs.{j}.result == 'success'" for j in ("native", "native-arm64")}
sys.exit(0 if set(step["if"].split(" && ")) == both and "native-arm64" in rg["needs"] else 1)
PY
echo "ok: the native marker needs both CPUs green"

# cargo skips a crate whose sources are older than its cached build.
python3 - "$ROOT/.github/actions/native-rust/action.yml" <<'PY' || fail "native-rust can test a cached build of older sources"
import sys, yaml
steps = yaml.safe_load(open(sys.argv[1]))["runs"]["steps"]
restore = next(i for i, s in enumerate(steps) if "cache/restore" in s.get("uses", ""))
touch = "git ls-files -z native test/support/fixtures | xargs -0 touch"
sys.exit(0 if any(s.get("run") == touch and "if" not in s for s in steps[restore + 1:]) else 1)
PY
echo "ok: native-rust rebuilds the workspace crates after a restore"

# `native` collects the x86 Rust jobs: `ci` and the pass marker read only it,
# so it must be red unless every part succeeded.
PYTHONPATH="$ROOT/test/scripts" python3 - "$WF" <<'PY' || fail "the native collector can pass without every part"
import itertools, re, subprocess, sys, yaml
from verify_wf import expect, finish
jobs = yaml.safe_load(open(sys.argv[1]))["jobs"]
parts = ["native-tests", "native-cross"]
gate = jobs["native"]
expect(gate["needs"] == ["fingerprint", *parts], "native needs both parts")
skip = "github.event_name != 'repository_dispatch' && needs.fingerprint.outputs.skip-native != 'true'"
for part in parts:
    expect(jobs.get(part, {}).get("if") == skip, f"{part} skips exactly when native does")
    expect(not any(s.get("continue-on-error") for s in jobs.get(part, {}).get("steps", [])), f"{part} hides no step failure")
expect(gate.get("if") == "${{ !cancelled() && " + skip + " }}", "native still reports when a part fails")
run = "\n".join(s.get("run", "") for s in gate["steps"])
results = ["success", "failure", "cancelled", "skipped"]
for combo in itertools.product(results, repeat=len(parts)):
    by = dict(zip(parts, combo))
    script = re.sub(r"\$\{\{ needs\.([\w-]+)\.result \}\}", lambda m: by[m.group(1)], run)
    green = subprocess.run(["bash", "-eo", "pipefail", "-c", script], capture_output=True).returncode == 0
    if green != (set(combo) == {"success"}):
        expect(False, f"native is {'green' if green else 'red'} for {by}")

# The cross job builds what ships: the committed wasm and the prod kwsearch
# binary are LTO builds, so it must not take the test profile overrides.
cross = jobs.get("native-cross", {})
text = yaml.safe_dump(cross)
expect(bool(cross) and "CARGO_PROFILE_" not in text and "actions/native-rust" not in text,
       "native-cross keeps the release profile")

# It reads main's kwsearch cache, under the same key and paths, and never saves.
def cache(job):
    return next((s for s in jobs.get(job, {}).get("steps", []) if "runs-on/cache" in s.get("uses", "")), {})
mine, main = cache("native-cross"), cache("kwsearch-arm64-main")
expect("cache/restore@" in mine.get("uses", ""), "native-cross only restores")
expect({k: mine.get("with", {}).get(k) for k in ("path", "key")} == {k: main["with"][k] for k in ("path", "key")},
       "native-cross restores what kwsearch-arm64-main saves")

# Artifact names are unique per run: on a main push that does not skip native,
# both jobs uploading one name fails whichever comes second.
up = next(s for s in cross["steps"] if s.get("with", {}).get("name") == "kwsearch-aarch64-linux-gnu")
expect("refs/heads/main" in up.get("if", "") and "!(" in up["if"],
       "native-cross leaves the kwsearch artifact to kwsearch-arm64-main on main")
finish("native-collector")
PY

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mutant() { # mutant <label> <python replace-expr on s>
  python3 -c "import sys; s=open(sys.argv[1]).read(); n=$2; assert n!=s, 'mutation did not apply'; open(sys.argv[2],'w').write(n)" "$WF" "$TMP/m.yml"
  ! check_mirror "$TMP/m.yml" >/dev/null || fail "mirror check missed: $1"
  echo "ok: mirror check catches $1"
}
mutant "prebuild-ci-image gaining an upstream" \
  "s.replace('  prebuild-ci-image:\n    needs: fingerprint\n', '  prebuild-ci-image:\n    needs: [fingerprint, prebuild-mix]\n', 1)"
mutant "a needed gate missing from the check-gates call" \
  "'\n'.join(l for l in s.split('\n') if not l.lstrip().startswith('\"static-checks:\${{'))"
mutant "a skip dropped from a gate's if:" \
  "s.replace(\"if: github.event_name != 'repository_dispatch' && needs.fingerprint.outputs.skip-lint != 'true'\", \"if: github.event_name != 'repository_dispatch'\", 1)"

echo "check-gates: all tests passed"

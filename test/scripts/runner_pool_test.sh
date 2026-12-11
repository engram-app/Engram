#!/usr/bin/env bash
# test/scripts/runner_pool_test.sh
#
# Guards which runner pool verify.yml's jobs land on. Only 4 heavy slots are
# always on (runner-1..3, minipc-1), so a short job pinned to `heavy` queues
# behind unit-tests and e2e and delays everything after it. Pins:
#   - prebuild-mix and lint follow fingerprint's mix-pool: `light` when the
#     Rust NIF has a passing marker (warm cache), `heavy` when it may need a
#     cold release build or on a full run.
#   - the CPU hogs (unit-tests, e2e suites, native) stay on `heavy`.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WF="${VERIFY_WF:-$ROOT/.github/workflows/verify.yml}"

PYTHONPATH="$ROOT/test/scripts" python3 - "$WF" <<'PY'
import sys, yaml
from verify_wf import render

jobs = yaml.safe_load(open(sys.argv[1]))["jobs"]
errs = []

def expect(ok, msg):
    print(("ok: " if ok else "FAIL: ") + msg)
    if not ok:
        errs.append(msg)

def pool(job, mix_pool):
    """The weight label a job's runs-on resolves to, given fingerprint's mix-pool."""
    ctx = {"needs": {"fingerprint": {"outputs": {"mix-pool": mix_pool}}}}
    labels = [render(str(l), ctx) for l in jobs[job]["runs-on"]]
    weights = [l for l in labels if l in ("heavy", "light")]
    return weights[0] if weights else None

mp = jobs["fingerprint"]["outputs"].get("mix-pool")
expect(mp is not None, "fingerprint exposes a mix-pool output")
if mp:
    for skip_native, want in (("true", "light"), ("false", "heavy"), ("", "heavy")):
        got = render(mp, {"steps": {"skips": {"outputs": {"skip-native": skip_native}}}})
        expect(got == want, f"mix-pool is {want} when skip-native={skip_native!r} (got {got})")

for job in ("prebuild-mix", "lint"):
    for mix_pool in ("light", "heavy"):
        got = pool(job, mix_pool)
        expect(got == mix_pool, f"{job} runs on mix-pool={mix_pool} (got {got})")

for job in ("unit-tests", "e2e-clerk", "e2e-crdt", "e2e-browser", "native"):
    for mix_pool in ("light", "heavy"):
        expect(pool(job, mix_pool) == "heavy", f"{job} stays on heavy (mix-pool={mix_pool})")

if errs:
    sys.exit(f"runner-pool: {len(errs)} failure(s)")
print("runner-pool: all tests passed")
PY

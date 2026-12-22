#!/usr/bin/env bash
# test/scripts/runner_pool_test.sh
#
# Guards which runner pool verify.yml's jobs land on. Only 4 heavy slots are
# always on (runner-1..3, minipc-1), so a short job pinned to `heavy` queues
# behind the e2e suites and delays everything after it. Pins:
#   - prebuild-mix follows fingerprint's mix-pool: `light` when the
#     _build cache is warm (ci/bin/mix-pool), `heavy` when it may compile
#     cold: NIF without a passing marker, changed mix.lock, full run.
#   - the e2e suites stay on `heavy`.
#   - every other LAN job takes any idle runner, `light` or `heavy`.
#   - the gates e2e would starve (lint, db-gates, frontend-lint; the ExUnit
#     shards, see ci_shards_test.sh), the x86 Rust jobs, fingerprint and the
#     marker jobs run on GitHub-hosted VMs.
#   - LAN jobs a PR or the merge queue waits for have a time limit, and the
#     web build in the Dockerfile has its own (#3219).
#   - LAN jobs that compile a throwaway NIF use hosted-mix's Rust profile.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WF="${VERIFY_WF:-$ROOT/.github/workflows/verify.yml}"

PYTHONPATH="$ROOT/test/scripts" python3 - "$WF" "$ROOT" <<'PY'
import os, subprocess, sys, tempfile, yaml
from verify_wf import context, expect, finish, job_result, render

jobs = yaml.safe_load(open(sys.argv[1]))["jobs"]
root = sys.argv[2]

def pool(job, mix_pool):
    """The weight label a job's runs-on resolves to, given fingerprint's mix-pool."""
    ctx = {"needs": {"fingerprint": {"outputs": {"mix-pool": mix_pool}}}}
    labels = [render(str(l), ctx) for l in jobs[job]["runs-on"]]
    weights = [l for l in labels if l in ("heavy", "light")]
    return weights[0] if weights else None

mp = jobs["fingerprint"]["outputs"].get("mix-pool")
expect(mp == "${{ steps.mix-pool.outputs.mix-pool }}", "fingerprint exposes ci/bin/mix-pool's verdict")
step = next((s for s in jobs["fingerprint"]["steps"] if s.get("id") == "mix-pool"), {})
expect(step.get("run") == "ci/bin/mix-pool", "the mix-pool step runs ci/bin/mix-pool")
env = step.get("env", {})
expect(env.get("SKIP_NATIVE") == "${{ steps.skips.outputs.skip-native }}", "mix-pool reads skip-native")
for event, ref, want in (("push", "refs/heads/main", "abc123"),
                         ("push", "refs/heads/feat/x", "main"),
                         ("merge_group", "refs/heads/gh-readonly-queue/main/pr-1", "main"),
                         ("schedule", "refs/heads/main", "main")):
    gh = {"github": {"event_name": event, "ref": ref, "event": {"before": "abc123"}}}
    got = render(env.get("BASE_REF", ""), gh)
    expect(got == want, f"mix-pool compares against {want} on {event} {ref} (got {got})")

# ci/bin/mix-pool against a real repo. A marker for native/ says nothing about
# the _build cache: its key holds the mix.lock hash with no fallback, so a lock
# bump compiles deps and the Rust NIF cold.
def sh(cwd, *cmd, **env):
    return subprocess.run(cmd, cwd=cwd, check=True, capture_output=True, text=True,
                          env={**os.environ, **env}).stdout

def git(cwd, *args):
    return sh(cwd, "git", "-c", "user.name=t", "-c", "user.email=t@t",
              "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", *args)

def commit(cwd, path, text):
    full = os.path.join(cwd, path)
    os.makedirs(os.path.dirname(full), exist_ok=True)
    open(full, "w").write(text)
    git(cwd, "add", "-A")
    git(cwd, "commit", "-qm", path)

script = os.path.join(root, "ci/bin/mix-pool")
if os.path.exists(script):
    for changed, skip_native, base, want in (
            ("lib/a.ex", "true", "main", "light"),
            ("lib/a.ex", "false", "main", "heavy"),
            ("lib/a.ex", "", "main", "heavy"),
            ("mix.lock", "true", "main", "heavy"),
            ("ci/mix-builder/Dockerfile", "true", "main", "heavy"),
            ("lib/a.ex", "true", "no-such-ref", "heavy")):
        with tempfile.TemporaryDirectory() as tmp:
            origin, work = os.path.join(tmp, "origin"), os.path.join(tmp, "work")
            git(tmp, "init", "-q", "-b", "main", origin)
            commit(origin, "mix.lock", "1")
            git(tmp, "clone", "-q", origin, work)
            commit(work, changed, "2")
            out = sh(work, script, SKIP_NATIVE=skip_native, BASE_REF=base, GITHUB_OUTPUT="/dev/stdout")
            expect(f"mix-pool={want}" in out.split(),
                   f"{want} when {changed} changed, skip-native={skip_native!r}, base={base}")
else:
    expect(False, "ci/bin/mix-pool exists")

for job in ("prebuild-mix",):
    for mix_pool in ("light", "heavy"):
        got = pool(job, mix_pool)
        expect(got == mix_pool, f"{job} runs on mix-pool={mix_pool} (got {got})")

for job in ("e2e-clerk-shard", "e2e-crdt-shard"):
    for mix_pool in ("light", "heavy"):
        expect(pool(job, mix_pool) == "heavy", f"{job} stays on heavy (mix-pool={mix_pool})")

for job in ("lint", "db-gates", "frontend-shard", "frontend-lint", "unit-tests", "version-check", "e2e-lint", "ci", "static-checks",
            "native-tests", "native-cross", "native"):
    expect(jobs[job]["runs-on"] == "ubuntu-24.04", f"{job} is GitHub-hosted, off the pool e2e fills")
    expect("prebuild-mix" not in jobs[job].get("needs", []), f"{job} does not wait for the LAN prebuild")

# Every run waits for `fingerprint`: on our runners it queued up to 22 min
# (2026-12-22). The pass markers it reads are on GHCR for that reason.
for job in ("fingerprint", "record-gates", "record-pass", "e2e-clerk", "e2e-crdt", "e2e-browser", "e2e-browser-shard"):
    expect(jobs[job]["runs-on"] == "ubuntu-24.04", f"{job} is GitHub-hosted")
for job in ("storage-database", "headless-protocol"):
    expect(jobs[job]["runs-on"] == ["self-hosted", "linux", "x64", "isolated"], f"{job} takes any idle LAN runner")
expect(jobs["fingerprint"].get("permissions", {}).get("packages") == "read", "fingerprint can read the markers")
# The token is job-wide: a job that also runs build scripts or npm packages
# would hand them the right to overwrite the published image or a marker.
writers = {j for j, d in jobs.items() if any("record.sh record" in str(st.get("run", "")) for st in d.get("steps", []))}
expect(writers == {"record-gates", "e2e-clerk", "e2e-crdt", "e2e-browser"}, f"only the small jobs record markers (got {sorted(writers)})")
for job, d in jobs.items():
    # A write without either only warns, and then nothing is ever skipped.
    writes = [st for st in d.get("steps", []) if "record.sh record" in str(st.get("run", "")) or "marker_put" in str(st.get("run", ""))]
    if writes:
        expect(d.get("permissions", {}).get("packages") == "write", f"{job} may write markers")
        expect(all("MARKER_TOKEN" in st.get("env", {}) for st in writes), f"{job} passes the token to every marker write")
expect(not [j for j, d in jobs.items() if "light" in d["runs-on"]], "no job is pinned to `light` (prebuild-mix may choose it)")

# GitHub's default limit is 6 h: a hung build held the queue for 28 min (#3219).
for job in ("prebuild-ci-image", "prebuild-mix", "e2e-clerk-shard", "e2e-crdt-shard",
            "headless-protocol", "storage-database", "migration-gates"):
    limit = jobs[job].get("timeout-minutes")
    expect(isinstance(limit, int) and limit <= 45, f"{job} has a time limit of at most 45 min (got {limit})")
# A job cut by its limit reports `cancelled`, not `failure` (run 51064526605).
# With no image the e2e suites must not take the heavy runners, and their skip
# must not reach the plugin PR as a green backend/e2e status.
report = jobs["report-e2e-to-plugin"]
results = next(st["env"]["RESULTS"] for st in report["steps"] if "RESULTS" in st.get("env", {}))
for bad in ("failure", "cancelled"):
    ctx = context(jobs, "repository_dispatch", "refs/heads/main")
    ctx["needs"]["prebuild-ci-image"]["result"] = bad
    for job in ("e2e-clerk-shard", "e2e-clerk", "e2e-crdt-shard", "e2e-crdt", "headless-protocol"):
        ctx["needs"][job]["result"] = job_result(jobs[job], ctx)
        expect(ctx["needs"][job]["result"] == "skipped", f"{job} skips when the CI image build is {bad}")
    expect("prebuild-ci-image" in report["needs"] and bad in render(results, ctx).split(),
           f"the plugin status is red when the CI image build is {bad}")
# Builds on one daemon share a running step, so the step needs its own limit.
builds = [l for l in open(os.path.join(root, "Dockerfile")) if "bun run build:" in l and not l.startswith("#")]
expect(builds and all(l.count("bun run build:") == l.count("timeout -k 10 300 bun run build:") for l in builds),
       "every web build in the Dockerfile has a time limit")

hosted = yaml.safe_load(open(os.path.join(root, ".github/actions/hosted-mix/action.yml")))
hosted_env = next(s["env"] for s in hosted["runs"]["steps"] if s.get("id") == "compile")
profile = {k: v for k, v in hosted_env.items() if k.startswith("CARGO_PROFILE_")}
expect(len(profile) == 2, f"hosted-mix sets the Rust profile (got {profile})")
for job in ("prebuild-mix", "migration-gates"):
    got = {k: v for k, v in jobs[job].get("env", {}).items() if k.startswith("CARGO_PROFILE_")}
    expect(got == profile, f"{job} builds the NIF with hosted-mix's profile (got {got})")
run = next(s["run"] for s in jobs["prebuild-mix"]["steps"] if "run_mix()" in str(s.get("run", "")))
expect(all(f"-e {k} " in run for k in profile), "prebuild-mix passes the profile into its container")

finish("runner-pool")
PY

#!/usr/bin/env bash
# test/scripts/ci_shards_test.sh
#
# Every ExUnit partition must run exactly once, on both CPUs, and the required
# `unit-tests` check must go red when a shard does. A shard missing from the
# matrix would otherwise drop its tests with every check green. The same for
# the e2e shards, whose collectors keep the names the prod release gate reads,
# and the vitest shards behind `frontend-lint`.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WF="${VERIFY_WF:-$ROOT/.github/workflows/verify.yml}"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

PYTHONPATH="$ROOT/test/scripts" python3 - "$WF" "$ROOT" <<'PY'
import re, sys, yaml
from verify_wf import expect, finish

jobs = yaml.safe_load(open(sys.argv[1]))["jobs"]
ex, unit = jobs["exunit"], jobs["unit-tests"]
matrix = ex["strategy"]["matrix"]
shards = int(ex["env"]["SHARDS"])
expect(matrix["shard"] == list(range(1, shards + 1)), f"matrix.shard is 1..SHARDS ({shards})")
expect(sorted(matrix["arch"]) == ["arm64", "x86"], "the suite runs on x86 and arm64")
expect(not {"include", "exclude"} & set(matrix), "no matrix include/exclude changes the shard set")
skip = "github.event_name != 'repository_dispatch' && needs.fingerprint.outputs.skip-unit-tests != 'true'"
for job in ("exunit", "db-gates"):
    expect(jobs[job]["if"] == skip, f"{job} skips exactly when unit-tests does")
    expect(job in unit["needs"], f"unit-tests needs {job}")
expect(unit["if"] == "${{ !cancelled() && " + skip + " }}",
       "unit-tests runs (and fails) when a shard failed, instead of skipping")
verdict = unit["steps"][0]["run"]
for job in ("exunit", "db-gates"):
    expect('"${{ needs.%s.result }}" = success' % job in verdict, f"unit-tests fails unless {job} succeeded")
recorders = [j for j, d in jobs.items()
             if any("record.sh record unit-tests" in str(s.get("run", "")) for s in d.get("steps", []))]
expect(recorders == ["record-gates"], f"only record-gates records the unit-tests marker (got {recorders})")
rec = next(s for s in jobs["record-gates"]["steps"] if "record unit-tests" in str(s.get("run", "")))
expect(rec["if"] == "needs.unit-tests.result == 'success'", "the unit-tests marker needs a green unit-tests")
rg = jobs["record-gates"]
expect({"unit-tests", "lint", "frontend-lint"} <= set(rg["needs"]), "record-gates needs every gate it records")
for part in ("!cancelled()", "github.event_name != 'schedule'", "e2e-target-suite == ''", "needs.unit-tests.result == 'success'",
             "needs.lint.result == 'success'"):
    expect(part in rg["if"], f"record-gates' if: keeps {part}")
expect("record-gates" in jobs["ci"]["needs"], "ci waits for the markers, so a merge never beats them")
for job in ("exunit", "lint"):
    save = next(s for s in jobs[job]["steps"] if str(s.get("name", "")).startswith("Save deps"))
    expect("steps.mix.outcome == 'success'" in save["if"], f"{job} never caches a failed compile")

# The SPA suite: `frontend-lint` collects the `frontend-shard` matrix.
fe, fec = jobs["frontend-shard"], jobs["frontend-lint"]
n = int(fe["env"]["SHARDS"])
expect(fe["strategy"]["matrix"] == {"shard": list(range(1, n + 1))}, f"frontend matrix is 1..SHARDS ({n})")
vitest = [s for s in fe["steps"] if "bun run test" in str(s.get("run", ""))]
expect(len(vitest) == 1 and '"--shard=${{ matrix.shard }}/$SHARDS"' in vitest[0]["run"],
       "vitest splits by matrix.shard over SHARDS")
expect("matrix.shard" not in vitest[0]["if"], "every frontend shard runs vitest")
fe_skip = "github.event_name != 'repository_dispatch' && needs.fingerprint.outputs.skip-frontend-lint != 'true'"
expect(fe["if"] == fe_skip, "frontend-shard skips only on dispatch or a marker hit")
expect(fec["if"] == "${{ !cancelled() && " + fe_skip + " }}",
       "frontend-lint runs (and fails) when a shard failed, instead of skipping")
expect('"${{ needs.frontend-shard.result }}" = success' in fec["steps"][0]["run"],
       "frontend-lint fails unless every shard succeeded")
expect(fec["outputs"]["ran"] == "${{ " + " && ".join(
    f"needs.frontend-shard.outputs.ran{i} == 'true'" for i in range(1, n + 1)) + " }}",
    "the frontend-lint marker needs every shard to have run")
guard = next(s for s in fe["steps"] if s.get("id") == "guard")["run"]
expect(sorted(fe["outputs"]) == [f"ran{i}" for i in range(1, n + 1)]
       and 'echo "ran${{ matrix.shard }}=true"' in guard, "each shard reports its own `ran`")

for suite in ("e2e-clerk", "e2e-crdt"):
    shard, collect = jobs[suite + "-shard"], jobs[suite]
    n = int(shard["env"]["E2E_SHARDS"])
    expect(shard["strategy"]["matrix"] == {"shard": list(range(1, n + 1))}, f"{suite} matrix is 1..E2E_SHARDS ({n})")
    expect(collect["if"] == shard["if"], f"{suite} skips exactly when its shards do")
    expect('"${{ needs.%s-shard.result }}" = success' % suite in collect["steps"][0]["run"],
           f"{suite} fails unless every shard succeeded")
    expect(set(shard["needs"]) <= set(collect["needs"]), f"{suite} can read every result its if: names")
    for var in ("CI_PROJECT", "MARKER_PREFIX", "E2E_VAULT_PREFIX", "E2E_CONFIG_PREFIX", "QDRANT_COLLECTION"):
        expect("matrix.shard" in shard["env"][var], f"{suite} shards on one host do not share {var}")
    recorders = [j for j, d in jobs.items()
                 if any(f"record.sh record {suite}" in str(s.get("run", "")) for s in d.get("steps", []))]
    expect(recorders == [suite], f"only {suite} records its marker (got {recorders})")

shard, collect = jobs["e2e-browser-shard"], jobs["e2e-browser"]
args = [row["args"].split() for row in shard["strategy"]["matrix"]["include"]]
ran = {}
for row in args:
    part = next((a.split("=")[1] for a in row if a.startswith("--shard=")), "1/1")
    for a in row:
        if a.startswith("--project="):
            ran.setdefault(a.split("=")[1], []).append(part)
config = open(sys.argv[2] + "/frontend/playwright.config.ts").read()
projects = set(re.findall(r'^\t\t\tname: "([^"]+)"', config, re.M))
expect(projects and set(ran) == projects, f"the browser shards run every Playwright project {sorted(projects)} (got {sorted(ran)})")
for project, parts in ran.items():
    n = int(parts[0].split("/")[1])
    expect(sorted(parts) == [f"{i}/{n}" for i in range(1, n + 1)], f"[{project}] runs parts 1..{n} once each (got {parts})")
expect(collect["if"] == shard["if"], "e2e-browser skips exactly when its shards do")
# Without credentials the [clerk] tests skip themselves and the job is green.
clerk = next(r["suite"] for r in shard["strategy"]["matrix"]["include"] if "--project=clerk" in r["args"])
run = next(s for s in shard["steps"] if s.get("name") == "Run Playwright tests")
expect(f'[ "$SUITE" = {clerk} ]' in run["run"], "missing Clerk credentials fail the job that runs the [clerk] tests")
expect(all(f"matrix.suite == '{clerk}' &&" in run["env"][k] for k in ("VITE_CLERK_PUBLISHABLE_KEY", "E2E_CLERK_SECRET_KEY", "CLERK_JWKS_URL", "CLERK_ISSUER")),
       "Clerk settings reach only that job")
expect('"${{ needs.e2e-browser-shard.result }}" = success' in collect["steps"][0]["run"], "e2e-browser fails unless every shard succeeded")

plt = next((s for s in jobs["lint"]["steps"] if s.get("name") == "Save Dialyzer PLT"), {"if": ""})
expect("!cancelled()" in plt["if"] and "steps.dialyzer-result.outcome == 'success'" in plt["if"],
       "a red lint check does not throw away the Dialyzer PLT")


# What a new branch starts from. A push to main skips the jobs that save these,
# so its own job must, under the exact paths and keys the gate jobs restore.
warm = jobs["warm-hosted-caches"]
expect(warm["if"] == "github.event_name == 'push' && github.ref == 'refs/heads/main'", "caches are warmed on every push to main")
expect(sorted((r["env"], r["arch"]) for r in warm["strategy"]["matrix"]["include"]) == [("dev", "x86"), ("test", "arm64"), ("test", "x86")],
       "every build the gate restores is warmed")
step = lambda job, name: next((s.get("with", {}) for s in jobs[job]["steps"] if s.get("name") == name), None)
expect(step("lint", "Restore Dialyzer PLT") and step("warm-hosted-caches", "Restore Dialyzer PLT") == step("lint", "Restore Dialyzer PLT"),
       "lint restores the PLT that main warmed")
expect(step("warm-hosted-caches", "Save deps + _build")["path"].replace("${{ matrix.env }}", "dev") == step("lint", "Save deps + _build/dev")["path"],
       "the warmed build holds what lint saves")
expect("warm-hosted-caches" not in jobs["ci"]["needs"], "warming gates nothing")
finish("shards")
PY

# hosted-mix's save rule: once per ref, again after a big recompile, always on
# the nightly, never where no other ref can read the cache.
python3 - "$ROOT/.github/actions/hosted-mix/action.yml" > "$TMP/save.sh" <<'PY'
import sys, yaml
steps = yaml.safe_load(open(sys.argv[1]))["runs"]["steps"]
ids = [s.get("id") for s in steps]
assert ids.index("compile") < ids.index("save"), "the save rule needs the compile's file count"
print(next(s for s in steps if s.get("id") == "save")["run"])
PY
# The count it reads: the compile step's own last three lines on compiler output.
python3 - "$ROOT/.github/actions/hosted-mix/action.yml" > "$TMP/count.sh" <<'PY'
import sys, yaml
run = next(s for s in yaml.safe_load(open(sys.argv[1]))["runs"]["steps"] if s.get("id") == "compile")["run"]
print("\n".join(run.splitlines()[-3:]))
PY
count() {
  printf '%s\n' "$1" > "$TMP/compile.log"
  got=$(RUNNER_TEMP=$TMP GITHUB_OUTPUT=/dev/stdout bash -eo pipefail "$TMP/count.sh")
  [ "$got" = "files=$2
rust=$3" ] || { echo "FAIL: '$1' should give files=$2 rust=$3, got: $got"; exit 1; }
  echo "ok: counts $2 compiled files, rust=$3"
}
count "Compiling 799 files (.ex)
Compiling lib/engram/a.ex (it's taking more than 10s)" 799 false
count "Compiling 77 files (.ex)
Compiling crate engram_native in release mode (native/engram_native)" 77 true
count "Compiling 1 file (.ex)" 1 false
count "" 0 false
while read -r event matched key compiled rust want; do
  [ "$matched" = none ] && matched=""
  got=$(GITHUB_EVENT_NAME=$event MATCHED=$matched KEY=$key COMPILED=$compiled RUST=$rust GITHUB_OUTPUT=/dev/null bash -eo pipefail "$TMP/save.sh")
  case "$got" in
    *"save=$want") echo "ok: $event after '${matched}', $compiled files, rust=$rust, saves=$want" ;;
    *) echo "FAIL: $event after '${matched}' should give save=$want, got: $got"; exit 1 ;;
  esac
done <<'CASES'
push none k-b1-2 799 false true
push k-main-1 k-b1-2 5 false true
push k-b1-1 k-b1-2 38 false false
push k-b1-1 k-b1-2 796 false true
push k-main-1 k-main-2 38 false false
push k-main-1 k-main-2 799 false true
push k-main-1 k-main-2 77 true true
schedule k-main-1 k-main-2 0 false true
merge_group none k-b2-1 799 true false
workflow_dispatch none k-b3-1 799 true false
CASES

# exunit-shard with a fake `mix`: the partitions it runs, and its exit code.
mkdir "$TMP/bin"
cat > "$TMP/bin/mix" <<'SH'
#!/usr/bin/env bash
[ "$1" = test ] || exit 0
for f in "$@"; do case "$f" in *_test.exs) echo "$MIX_TEST_PARTITION $f" >> "$RAN" ;; esac; done
[ "$MIX_TEST_PARTITION" != "${FAIL_PARTITION:-}" ]
SH
printf '#!/bin/sh\necho "$*" >> "$RAN.db"\n' > "$TMP/bin/docker"
chmod +x "$TMP/bin/mix" "$TMP/bin/docker"
shard() { # <shard>
  (cd "$TMP" && PATH="$TMP/bin:$PATH" RAN="$TMP/ran" SHARDS=5 PER_SHARD=3 PARTITION_MEMORY=2g \
    DATABASE_URL=postgresql://h/engram_test PG_CONTAINER=pg GITHUB_STEP_SUMMARY=/dev/null "$ROOT/ci/bin/exunit-shard" "$1" > /dev/null 2>&1)
}
fail() { echo "FAIL: $1"; exit 1; }

for s in 1 2 3 4 5; do shard "$s" || fail "shard $s exits 0 when its partitions pass"; done
# The files come from the tree, so nothing can drop out of the plan unseen.
[ "$(cut -d' ' -f2 "$TMP/ran" | sort)" = "$(cd "$ROOT" && find test -name '*_test.exs' | sort)" ] ||
  fail "shards 1-5 together run every test file exactly once"
[ "$(cut -d' ' -f1 "$TMP/ran" | sort -un | wc -l)" = 15 ] || fail "all 15 partitions run"
echo "ok: shards 1-5 run every test file exactly once"
[ "$(grep -c 'CREATE DATABASE' "$TMP/ran.db")" = 10 ] && grep -q '"engram_test6" TEMPLATE "engram_test4"' "$TMP/ran.db" ||
  fail "each shard copies its first partition's database to its other two"
echo "ok: a shard migrates once and copies"

"$ROOT/ci/bin/exunit-plan" --summary 24 | awk '{ n = $4; if (min == "" || n < min) min = n; if (n > max) max = n } END { exit !(min > 0 && max <= 2 * min) }' ||
  fail "the real timings parse, and no partition gets over twice the files of another"
echo "ok: the 24 real partitions are alike in file count"

# The plan over a tree of its own: unknown and deleted files, and bad input.
mkdir -p "$TMP/tree/ci/bin" "$TMP/tree/test/a"; cp "$ROOT/ci/bin/exunit-plan" "$TMP/tree/ci/bin/"
plan() { python3 "$TMP/tree/ci/bin/exunit-plan" "$@"; }
for f in slow mid fast new; do : > "$TMP/tree/test/a/${f}_test.exs"; done
printf '900\ttest/a/slow_test.exs\n500\ttest/a/mid_test.exs\n300\ttest/a/fast_test.exs\n999\ttest/a/gone_test.exs\n' > "$TMP/tree/ci/exunit-timings.tsv"
[ "$(plan 1 2) $(plan 2 2)" = "$(printf 'test/a/slow_test.exs\ntest/a/fast_test.exs test/a/new_test.exs\ntest/a/mid_test.exs')" ] ||
  fail "longest first on the emptiest partition; new files run, deleted ones do not: $(plan 1 2) / $(plan 2 2)"
for bad in "0 2" "3 2" "5 5" "x 2"; do
  # shellcheck disable=SC2086
  if plan $bad >/dev/null 2>&1; then fail "exunit-plan $bad must fail: mix test with no files runs everything"; fi
done
printf 'x FILETIME 1000 sync test/a/slow_test.exs\nFILETIME 1000 async test/a/mid_test.exs\nFILETIME 1 sync test/a/fast_test.exs\nFILETIME 1 sync test/a/new_test.exs\n' > "$TMP/log"
plan --refresh "$TMP/log" >/dev/null
[ "$(cut -f1 "$TMP/tree/ci/exunit-timings.tsv" | tr '\n' ' ')" = "1 500 1 1000 " ] || fail "--refresh reads FILETIME lines"
sed 's/ 1000 sync/ 9000 sync/' "$TMP/log" > "$TMP/log2"; sed 's/ 1000 sync/ 2000 sync/' "$TMP/log" > "$TMP/log3"
plan --refresh "$TMP/log" "$TMP/log2" "$TMP/log3" >/dev/null
[ "$(cut -f1 "$TMP/tree/ci/exunit-timings.tsv" | tr '\n' ' ')" = "1 500 1 2000 " ] || fail "--refresh over several runs takes the median"
head -1 "$TMP/log" > "$TMP/log1"
if plan --refresh "$TMP/log1" >/dev/null 2>&1; then fail "--refresh must refuse a log that lacks most files"; fi
echo "ok: exunit-plan places new files, ignores deleted ones, refuses bad input"

if FAIL_PARTITION=5 shard 2; then fail "a failed partition must fail its shard"; fi
echo "ok: a failed partition fails its shard"
FAIL_PARTITION=5 shard 1 || fail "another shard's failed partition must not fail this one"
echo "ok: a shard answers only for its own partitions"
if shard 6; then fail "a shard outside 1..SHARDS must be refused"; fi
echo "ok: a shard outside 1..SHARDS is refused"

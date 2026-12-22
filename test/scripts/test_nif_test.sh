#!/usr/bin/env bash
# Guards ci/bin/test-nif: the :test build's own NIF survives the shared
# priv/native cache, and every job that restores that cache puts it back.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WF="${VERIFY_WF:-$ROOT/.github/workflows/verify.yml}"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fail=0
ok() { if "${@:2}"; then echo "ok: $1"; else echo "FAIL: $1"; fail=1; fi; }

cd "$T"; mkdir -p priv/native priv-test/native _build/test
"$ROOT/ci/bin/test-nif" restore priv >/dev/null
ok "restore without a kept library changes nothing" test ! -e priv/native/engram_native.so
echo dev > priv/native/engram_native.so
echo test > priv-test/native/engram_native.so
touch -d @1700000000 priv-test/native/engram_native.so
"$ROOT/ci/bin/test-nif" save priv-test
rm -rf priv-test
"$ROOT/ci/bin/test-nif" restore priv
ok "restore puts :test's library over :dev's" grep -qx test priv/native/engram_native.so
ok "its mtime is kept" test "$(stat -c %Y priv/native/engram_native.so)" = 1700000000

python3 - "$WF" > "$T/compile.sh" <<'PY' || fail=1
import sys, yaml
jobs = yaml.safe_load(open(sys.argv[1]))["jobs"]
bad = 0
for name, job in jobs.items():
    steps = job.get("steps", [])
    cache = [i for i, s in enumerate(steps) if "prebuild-mix.outputs.build-test-key" in str(s.get("with", {}).get("key"))]
    put = [i for i, s in enumerate(steps) if s.get("run") == "ci/bin/test-nif restore priv"]
    if cache or put:
        good = len(cache) == len(put) == 1 and put[0] > cache[0]
        bad += not good
        print(f"{'ok' if good else 'FAIL'}: {name} puts the :test NIF back after its cache restore", file=sys.stderr)
run = next(s for s in jobs["prebuild-mix"]["steps"] if str(s.get("name", "")).startswith("Compile :dev"))["run"]
print("rc_dev=$1 rc_test=$2; ci() { :; }")
print(run[run.index('if [ "$rc_dev" -ne 0 ] || [ "$rc_test" -ne 0 ]'):].replace("ci/bin/test-nif", ":"))
sys.exit(bool(bad))
PY
verdict() { local rc=0; bash -eo pipefail "$T/compile.sh" "$1" "$2" || rc=$?; [ "$rc" = "$3" ]; }
export RUNNER_TEMP="$T"
ok "both compiles green pass prebuild-mix" verdict 0 0 0
ok "a failed :dev compile fails prebuild-mix" verdict 1 0 1
ok "a failed :test compile fails prebuild-mix" verdict 0 1 1
ok "prebuild-mix saves it" grep -q 'ci/bin/test-nif save "$RUNNER_TEMP/priv-test"' "$WF"
ok "prebuild-mix starts from it" grep -q 'ci/bin/test-nif restore "$RUNNER_TEMP/priv-test"' "$WF"
exit "$fail"

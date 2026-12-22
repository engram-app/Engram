#!/usr/bin/env bash
# ci/bin/release-gate-verdict: a release is proven only when every e2e suite AND
# the unit tests are present and `success`; deploy-prod.yml uses it for both the
# fresh run and the reuse of an old one.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WF="${DEPLOY_WF:-$ROOT/.github/workflows/deploy-prod.yml}"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fail=0
verdict() { # clerk crdt browser unit-tests ("-" = job absent)
  python3 - "$@" > "$T/jobs.json" <<'PY'
import json, sys
names = ["e2e-clerk", "e2e-crdt", "e2e-browser", "unit-tests"]
jobs = [{"name": n, "conclusion": c} for n, c in zip(names, sys.argv[1:]) if c != "-"]
print(json.dumps({"jobs": jobs + [{"name": "exunit (x86, 1)", "conclusion": "success"}, {"name": "ci", "conclusion": "success"}]}))
PY
  "$ROOT/ci/bin/release-gate-verdict" "$T/jobs.json" >/dev/null
}
expect() { # want description, then the four conclusions
  local want=$1 what=$2 got=0; shift 2
  verdict "$@" || got=1
  if [ "$got" = "$want" ]; then echo "ok: $what"; else echo "FAIL: $what"; fail=1; fi
}
s=success
expect 0 "all four green pass" $s $s $s $s
expect 1 "red unit tests block" $s $s $s failure
expect 1 "skipped unit tests block" $s $s $s skipped
expect 1 "absent unit tests block" $s $s $s -
expect 1 "cancelled unit tests block" $s $s $s cancelled
expect 1 "a red e2e suite still blocks" $s failure $s $s
expect 1 "an absent e2e suite still blocks" - $s $s $s

python3 - "$WF" <<'PY' || fail=1
import sys, yaml
steps = yaml.safe_load(open(sys.argv[1]))["jobs"]["release-e2e-gate"]["steps"]
runs = [s.get("run", "") for s in steps]
fresh = [r for r in runs if "if ! ci/bin/release-gate-verdict jobs.json; then" in r and "exit 1" in r]
reuse = [r for r in runs if "if ci/bin/release-gate-verdict candidate.json; then" in r]
for ok, what in ((len(fresh) == 1, "the gate fails on the verdict"), (len(reuse) == 1, "a reused run passes the same verdict")):
    print(f"{'ok' if ok else 'FAIL'}: {what}")
sys.exit(not (len(fresh) == len(reuse) == 1))
PY
exit "$fail"

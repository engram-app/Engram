#!/usr/bin/env bash
# test/scripts/cargo_audit_index_test.sh
#
# `cargo audit --no-fetch` reads the yanked-crate flag from the local crates.io
# index cache. On a cold cache every lookup errors and the run still exits 0,
# so the job that runs it must fill the cache (`cargo fetch --locked`, with the
# toolchain installed) first.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)/../.."

python3 - "$ROOT/.github/workflows/cron.yml" <<'PY'
import re, sys, yaml

def fail(msg):
    print(f"FAIL: {msg}", file=sys.stderr)
    sys.exit(1)

jobs = yaml.safe_load(open(sys.argv[1]))["jobs"]
audited = 0
for name, job in jobs.items():
    script = "\n".join(s.get("run", "") for s in job.get("steps", []))
    audit = re.search(r'cargo-audit"? audit', script)
    if not audit:
        continue
    audited += 1
    before = script[: audit.start()]
    if not re.search(r"^\s*cargo fetch --locked", before, re.M):
        fail(f"{name}: no `cargo fetch --locked` before cargo audit")
    if "toolchain install" not in before:
        fail(f"{name}: no Rust toolchain installed before cargo audit")
if not audited:
    fail("no job runs cargo audit")
print("OK")
PY

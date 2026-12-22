#!/usr/bin/env bash
# test/scripts/obsidian_hosted_settings_test.sh
#
# The compose settings of the hosted Obsidian trial: the same stack as the
# real job, with every LAN service it uses replaced (ci/compose.hosted.yml).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

PYTHONPATH="$ROOT/test/scripts" python3 - "$ROOT" <<'PY'
import sys, yaml
from verify_wf import expect, finish

root = sys.argv[1]
load = lambda path: yaml.safe_load(open(f"{root}/{path}"))

env = {}
for name in ("compose.yml", "compose.local.yml", "compose.qdrant.yml", "compose.hosted.yml"):
    env.update(load(f"ci/{name}")["services"].get("engram", {}).get("environment", {}))
lan = sorted(k for k, v in env.items() if "10.0." in str(v))
expect(lan == ["STORAGE_HOST"] and env["STORAGE_BACKEND"] == "database",
       f"the backend uses no LAN service (LAN values left, unused with database storage: {lan})")

pin = load(".github/workflows/verify.yml")["env"]["CI_QDRANT_IMAGE"]
expect(pin in load("ci/compose.qdrant.yml")["services"]["qdrant"]["image"],
       "the vector store version the trial falls back to is the one CI uses")
finish("obsidian-hosted-settings")
PY

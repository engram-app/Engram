#!/usr/bin/env bash
# Runs the direct-to-S3 attachment e2e (tests/api_only/test_111) against
# SaaS STAGING, including its staging-only items (bucket policy). Never prod:
# the test refuses any host outside load/guards.py STAGING_HOSTS.
#
# Needs: the staging validation API key (docs/context/staging-test-api-key.md
# in engram-workspace; writes only under zz-validation/), SSH to the FastRaid
# host for the backend rpc, and `pip install cryptography`. About 13 minutes
# (item d holds a URL past its 10 minutes).
set -euo pipefail
cd "$(dirname "$0")/.."
export ENGRAM_E2E_TARGET=staging
export ENGRAM_API_URL="${ENGRAM_API_URL:-https://staging.engram.page/api}"
export E2E_RPC_SSH="${E2E_RPC_SSH:-root@10.0.20.214}"
export CI_ENGRAM_CONTAINER="${CI_ENGRAM_CONTAINER:-engram-saas}"
# --noconftest: the suite conftest provisions CI users; test_111 brings its own.
exec python3 -m pytest tests/api_only/test_111_direct_s3_attachments.py --noconftest \
  -v -ra -p no:cacheprovider --timeout=1800 "$@"

#!/usr/bin/env bash
# test/scripts/check_workflow_secret_env_test.sh
#
# Proves scripts/check_workflow_secret_env.py flags release credentials used
# outside the `release` environment and unpinned third-party actions in
# credential or OIDC jobs, and passes the gated form.
set -euo pipefail

CHECKER="$(cd "$(dirname "$0")" && pwd)/../../scripts/check_workflow_secret_env.py"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
SHA=0123456789abcdef0123456789abcdef01234567

expect_fail() { # name file pattern
  local out
  if out=$(python3 "$CHECKER" "$2" 2>&1); then
    fail "$1: checker passed"
  fi
  grep -q "$3" <<<"$out" || fail "$1: expected '$3' in: $out"
}

# --- 1: secret used without the environment ---
cat > "$TMP/no_env.yml" <<'YML'
on: push
jobs:
  deploy:
    runs-on: ubuntu-latest
    steps:
      - run: echo deploy
        env:
          T: ${{ secrets.CLOUDFLARE_API_TOKEN }}
YML
expect_fail "no env" "$TMP/no_env.yml" "secret-without-env"

# --- 2: wrong environment name ---
sed 's/runs-on: ubuntu-latest/environment: staging\n    runs-on: ubuntu-latest/' \
  "$TMP/no_env.yml" > "$TMP/wrong_env.yml"
expect_fail "wrong env" "$TMP/wrong_env.yml" "secret-without-env"

# --- 3: env set, but a tag-pinned third-party action in the job ---
cat > "$TMP/unpinned.yml" <<'YML'
on: push
jobs:
  deploy:
    environment: release
    runs-on: ubuntu-latest
    steps:
      - uses: oven-sh/setup-bun@v2
      - run: echo deploy
        env:
          T: ${{ secrets.SENTRY_AUTH_TOKEN }}
YML
expect_fail "unpinned" "$TMP/unpinned.yml" "unpinned-action: oven-sh/setup-bun@v2"

# --- 4: OIDC job with an unpinned third-party action ---
cat > "$TMP/oidc.yml" <<'YML'
on: push
jobs:
  push:
    runs-on: ubuntu-latest
    permissions:
      id-token: write
    steps:
      - uses: aws-actions/configure-aws-credentials@v6
YML
expect_fail "oidc" "$TMP/oidc.yml" "unpinned-action: aws-actions"

# --- 5: workflow-level env leaks the secret to every job ---
cat > "$TMP/wf_env.yml" <<'YML'
on: push
env:
  K: ${{ secrets.GH_APP_PRIVATE_KEY }}
jobs:
  j:
    runs-on: ubuntu-latest
    steps:
      - run: true
YML
expect_fail "workflow env" "$TMP/wf_env.yml" "workflow-level-secret"

# --- 6: gated + pinned passes (object env form, actions/* tag allowed) ---
cat > "$TMP/good.yml" <<YML
on: push
jobs:
  deploy:
    environment:
      name: release
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - uses: oven-sh/setup-bun@$SHA # v2.0.0
      - uses: ./.github/actions/local
      - run: echo deploy
        env:
          T: \${{ secrets.GRAFANA_ANNOTATION_TOKEN }}
  lint:
    runs-on: ubuntu-latest
    steps:
      - uses: oven-sh/setup-bun@v2
      - run: echo \${{ secrets.SOME_OTHER_SECRET }}
YML
python3 "$CHECKER" "$TMP/good.yml" >/dev/null || fail "good: checker failed a gated, pinned job"

echo "check_workflow_secret_env_test: all passed"

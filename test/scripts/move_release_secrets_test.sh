#!/usr/bin/env bash
# test/scripts/move_release_secrets_test.sh
#
# Runs scripts/move_release_secrets.sh against a fake `gh`. The script moves
# the release credentials into the `release` environment: it copies each one
# in, checks every copy exists, and only then deletes the repo-level copy and
# detaches this repo from an org-level copy, so no run can lose a secret and
# no job outside the environment can still read one.
set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/../../scripts/move_release_secrets.sh"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

RUN=0 FAILED=0
check() { # name actual expected
  RUN=$((RUN + 1))
  if [ "$2" != "$3" ]; then
    FAILED=$((FAILED + 1))
    printf 'FAIL: %s\n  got:  %s\n  want: %s\n' "$1" "$2" "$3" >&2
  fi
}
check_absent() { # name haystack needle
  RUN=$((RUN + 1))
  case "$2" in *"$3"*) FAILED=$((FAILED + 1)); printf 'FAIL: %s\n' "$1" >&2 ;; esac
}

mkdir -p "$WORK/bin"
# Fake gh over a directory tree:
#   $STATE/repo/<NAME>                     repo-level secret
#   $STATE/env/<ENV>/<NAME>                environment secret (holds the value)
#   $STATE/org/<NAME>/visibility           org-level secret
#   $STATE/org/<NAME>/repos/<REPO_ID>      repos selected for it
cat >"$WORK/bin/gh" <<'SH'
#!/usr/bin/env bash
set -u
echo "$*" >>"$STATE/calls.log"
case "$1" in
  api)
    shift; path="" method=GET
    while [ $# -gt 0 ]; do
      case "$1" in --paginate) ;; --jq) shift ;; -X|--method) method="$2"; shift ;; *) path="$1" ;; esac
      shift
    done
    if [ -n "${FAKE_FAIL_API:-}" ] && [ "$method" = GET ]; then
      case "$path" in *"$FAKE_FAIL_API") exit 1 ;; esac
    fi
    case "$method $path" in
      "GET repos/engram-app/Engram") echo 42; exit 0 ;;
      "GET repos/engram-app/Engram/environments/"*/secrets)
        e="${path#*/environments/}"; e="${e%/secrets}"
        ls "$STATE/env/$e" 2>/dev/null; exit 0 ;;
      "GET repos/engram-app/Engram/actions/secrets") ls "$STATE/repo" 2>/dev/null; exit 0 ;;
      "GET orgs/engram-app/actions/secrets") ls "$STATE/org" 2>/dev/null; exit 0 ;;
      "GET orgs/engram-app/actions/secrets/"*/repositories)
        n="${path#orgs/engram-app/actions/secrets/}"; n="${n%/repositories}"
        ls "$STATE/org/$n/repos" 2>/dev/null; exit 0 ;;
      "GET orgs/engram-app/actions/secrets/"*)
        cat "$STATE/org/${path##*/}/visibility"; exit 0 ;;
      "DELETE orgs/engram-app/actions/secrets/"*/repositories/*)
        id="${path##*/}"; n="${path#orgs/engram-app/actions/secrets/}"; n="${n%%/*}"
        rm "$STATE/org/$n/repos/$id"; exit 0 ;;
    esac
    echo "fake gh: unexpected api $method $path" >&2; exit 1 ;;
  secret)
    action="$2" name="$3"; shift 3; env=""
    while [ $# -gt 0 ]; do
      case "$1" in --env) env="$2"; shift ;; --repo) shift ;; esac
      shift
    done
    case "$action" in
      set)
        [ "${FAKE_FAIL_SET:-}" = "$name" ] && exit 1
        [ "${FAKE_DROP_SET:-}" = "$name" ] && { cat >/dev/null; exit 0; }
        mkdir -p "$STATE/env/$env"; cat >"$STATE/env/$env/$name"; exit 0 ;;
      delete) rm "$STATE/repo/$name"; exit 0 ;;
    esac ;;
esac
echo "fake gh: unexpected $*" >&2; exit 1
SH
chmod +x "$WORK/bin/gh"

APP_VAL="app-key-fixture-do-not-leak"
CF_VAL="cf-token-fixture-do-not-leak"

# fresh <case>: App key at repo AND org level (org copy shared with this repo
# and the plugin repo), Cloudflare token at repo level, Grafana token unset
# everywhere, plus an unrelated repo secret that must survive.
fresh() {
  local s="$WORK/$1"
  mkdir -p "$s/repo" "$s/org/GH_APP_PRIVATE_KEY/repos" "$s/org/OTHER_ORG_SECRET/repos"
  touch "$s/calls.log" "$s/repo/GH_APP_PRIVATE_KEY" "$s/repo/CLOUDFLARE_API_TOKEN" "$s/repo/CLERK_SECRET_KEY"
  echo selected >"$s/org/GH_APP_PRIVATE_KEY/visibility"
  touch "$s/org/GH_APP_PRIVATE_KEY/repos/42" "$s/org/GH_APP_PRIVATE_KEY/repos/77"
  echo selected >"$s/org/OTHER_ORG_SECRET/visibility"
  touch "$s/org/OTHER_ORG_SECRET/repos/42"
}

# run <case> [app value]; leaves OUT and STATUS.
run() {
  STATE="$WORK/$1"
  OUT=$(STATE="$STATE" PATH="$WORK/bin:$PATH" REPO=engram-app/Engram ENV_NAME=release \
    NAMES="GH_APP_PRIVATE_KEY CLOUDFLARE_API_TOKEN GRAFANA_ANNOTATION_TOKEN" \
    GH_APP_PRIVATE_KEY="${2-$APP_VAL}" CLOUDFLARE_API_TOKEN="$CF_VAL" GRAFANA_ANNOTATION_TOKEN="" \
    bash "$SCRIPT" 2>&1)
  STATUS=$?
}
listing() { ls "$1" 2>/dev/null | tr '\n' ' '; }
writes() { grep -cE '^secret |-X DELETE' "$WORK/$1/calls.log"; }

# 1. First run: every set secret is copied, then the repo copies go and this
# repo is detached from the org copy. An unset name is skipped.
fresh first; run first
check "first run succeeds" "$STATUS" 0
check "first: App key in env" "$(cat "$WORK/first/env/release/GH_APP_PRIVATE_KEY" 2>/dev/null)" "$APP_VAL"
check "first: Cloudflare token in env" "$(cat "$WORK/first/env/release/CLOUDFLARE_API_TOKEN" 2>/dev/null)" "$CF_VAL"
check "first: unset name not created" "$(listing "$WORK/first/env/release")" "CLOUDFLARE_API_TOKEN GH_APP_PRIVATE_KEY "
check "first: repo copies deleted, others kept" "$(listing "$WORK/first/repo")" "CLERK_SECRET_KEY "
check "first: detached from org copy, plugin keeps it" "$(listing "$WORK/first/org/GH_APP_PRIVATE_KEY/repos")" "77 "
check "first: unrelated org secret untouched" "$(listing "$WORK/first/org/OTHER_ORG_SECRET/repos")" "42 "
check_absent "first: App key never printed" "$OUT" "$APP_VAL"
check_absent "first: Cloudflare token never printed" "$OUT" "$CF_VAL"
check_absent "first: no value on a command line" "$(cat "$WORK/first/calls.log")" "do-not-leak"

# 2. Re-run: nothing left to move, no writes at all.
before=$(writes first); run first
check "re-run succeeds" "$STATUS" 0
check "re-run: no writes" "$(writes first)" "$before"

# 3. Empty value for a secret that exists: nothing copied or deleted.
fresh empty; run empty ""
check "empty value fails" "$STATUS" 1
check "empty value: no writes" "$(writes empty)" "0"
check "empty value: repo copies kept" "$(listing "$WORK/empty/repo")" "CLERK_SECRET_KEY CLOUDFLARE_API_TOKEN GH_APP_PRIVATE_KEY "

# 4. A failed copy deletes nothing and detaches nothing.
fresh failset; FAKE_FAIL_SET=CLOUDFLARE_API_TOKEN run failset
check "failed copy fails" "$STATUS" 1
check "failed copy: repo copies kept" "$(listing "$WORK/failset/repo")" "CLERK_SECRET_KEY CLOUDFLARE_API_TOKEN GH_APP_PRIVATE_KEY "
check "failed copy: org copy still shared" "$(listing "$WORK/failset/org/GH_APP_PRIVATE_KEY/repos")" "42 77 "

# 5. An existing environment copy is never overwritten (a rotation sets it
# directly; a stale repo value must not win), and its repo copy still goes.
fresh partial; mkdir -p "$WORK/partial/env/release"; printf rotated >"$WORK/partial/env/release/GH_APP_PRIVATE_KEY"
run partial
check "partial succeeds" "$STATUS" 0
check "partial: existing copy untouched" "$(cat "$WORK/partial/env/release/GH_APP_PRIVATE_KEY")" "rotated"
check "partial: repo copies deleted" "$(listing "$WORK/partial/repo")" "CLERK_SECRET_KEY "

# 6. An API error on any one listing is a failure, not "missing": no writes.
# Each listing fails alone, so a swallowed error in any of them shows up
# (a swallowed org listing would skip the detach and report a full move).
for p in environments/release/secrets Engram/actions/secrets engram-app/actions/secrets; do
  c="apierr-${p//\//-}"
  fresh "$c"; FAKE_FAIL_API="$p" run "$c"
  check "API error on $p fails" "$STATUS" 1
  check "API error on $p: no writes" "$(writes "$c")" "0"
done

# 7. An org copy visible to every repo cannot be detached per repo: fail
# before deleting anything, so the move is not half done.
fresh orgall; echo all >"$WORK/orgall/org/GH_APP_PRIVATE_KEY/visibility"
run orgall
check "org visibility all fails" "$STATUS" 1
check "org visibility all: repo copies kept" "$(listing "$WORK/orgall/repo")" "CLERK_SECRET_KEY CLOUDFLARE_API_TOKEN GH_APP_PRIVATE_KEY "

# 8. A copy GitHub accepts but does not store fails the check after the
# copy: nothing deleted, nothing detached.
fresh dropset; FAKE_DROP_SET=CLOUDFLARE_API_TOKEN run dropset
check "unstored copy fails" "$STATUS" 1
check "unstored copy: repo copies kept" "$(listing "$WORK/dropset/repo")" "CLERK_SECRET_KEY CLOUDFLARE_API_TOKEN GH_APP_PRIVATE_KEY "
check "unstored copy: org copy still shared" "$(listing "$WORK/dropset/org/GH_APP_PRIVATE_KEY/repos")" "42 77 "

# 9. The workflow moves exactly the names the checker gates, and hands the
# script each value (RELEASE_SECRETS is the one list).
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WF="$ROOT/.github/workflows/release-secrets-move.yml"
gated=$(cd "$ROOT/scripts" && python3 -c 'import check_workflow_secret_env as c; print(" ".join(sorted(c.RELEASE_SECRETS)))')
names=$(awk '/^ *NAMES: >-$/ {f=1; next} f && /^ *[A-Z_]+: / {exit} f {print}' "$WF" | tr -s ' \n' '\n' | grep . | sort | tr '\n' ' ')
check "workflow NAMES match RELEASE_SECRETS" "${names% }" "$gated"
mapped=$(grep -oE '^ +([A-Z_]+): \$\{\{ secrets\.\1 \}\}' "$WF" | awk -F: '{gsub(/ /, "", $1); print $1}' | sort | tr '\n' ' ')
check "workflow passes every value" "${mapped% }" "$gated"

# 10. Once moved, a repo-level copy is shadowed by the environment copy and
# deleted on the next main push, so no runbook may tell anyone to set one.
for n in $gated; do
  hits=$(grep -rnE "gh secret set $n\b" "$ROOT/.github" "$ROOT/docs" "$ROOT/scripts" 2>/dev/null | grep -v -- '--env' || true)
  check "no repo-level 'gh secret set $n' instructions" "$hits" ""
done

printf 'move_release_secrets_test: %d run, %d failed\n' "$RUN" "$FAILED"
[ "$FAILED" -eq 0 ]

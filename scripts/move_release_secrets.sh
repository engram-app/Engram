#!/usr/bin/env bash
# scripts/move_release_secrets.sh
#
# Moves release credentials into a GitHub environment, so only jobs that
# declare it can read them. Run by .github/workflows/release-secrets-move.yml
# on every main push; once the move is done it makes no writes.
#
# For each name in NAMES:
#   1. Copy it into ENV_NAME unless a copy is already there (an existing copy
#      is never overwritten: rotations set it directly). The value comes from
#      the env var of the same name and goes to gh on stdin, never argv/logs.
#   2. Check every copy exists in the environment.
#   3. Only then delete the repo-level copy and detach this repo from an
#      org-level copy (other repos keep it).
# A name set nowhere is skipped. Any API error stops before a delete.
#
# Env: REPO (owner/name), ENV_NAME, NAMES (space separated), GH_TOKEN with
# secrets + environments write on REPO and organization secrets write.
# Behaviour: test/scripts/move_release_secrets_test.sh.
set -euo pipefail

: "${REPO:?}" "${ENV_NAME:?}" "${NAMES:?}"
org="${REPO%%/*}"

# Plain assignments, so an API error stops the script (set -e) instead of
# reading as "missing".
list_env() { gh api --paginate "repos/$REPO/environments/$ENV_NAME/secrets" --jq '.secrets[].name'; }
env_have=$(list_env)
repo_have=$(gh api --paginate "repos/$REPO/actions/secrets" --jq '.secrets[].name')
org_have=$(gh api --paginate "orgs/$org/actions/secrets" --jq '.secrets[].name')
has() { grep -qx "$1" <<<"$2"; }

moved=""
for n in $NAMES; do
  if has "$n" "$env_have"; then
    moved="$moved $n"
    continue
  fi
  if [ -n "${!n:-}" ]; then
    printf '%s' "${!n}" | gh secret set "$n" --env "$ENV_NAME" --repo "$REPO"
    echo "copied $n into $ENV_NAME"
    moved="$moved $n"
  elif has "$n" "$repo_have" || has "$n" "$org_have"; then
    echo "::error::$n exists but is empty in this run; nothing deleted"
    exit 1
  else
    echo "$n is not set anywhere; nothing to move"
  fi
done

env_have=$(list_env)
for n in $moved; do
  has "$n" "$env_have" || { echo "::error::$n missing in $ENV_NAME after copy; nothing deleted"; exit 1; }
done

# Org copies shared with this repo. Checked before any delete, so a copy that
# cannot be detached leaves the move undone rather than half done.
repo_id=$(gh api "repos/$REPO" --jq .id)
detach=""
for n in $moved; do
  has "$n" "$org_have" || continue
  visibility=$(gh api "orgs/$org/actions/secrets/$n" --jq .visibility)
  if [ "$visibility" != selected ]; then
    echo "::error::org secret $n is visible to all repos ($visibility); set it to selected repos so $REPO can be detached"
    exit 1
  fi
  ids=$(gh api --paginate "orgs/$org/actions/secrets/$n/repositories" --jq '.repositories[].id')
  has "$repo_id" "$ids" && detach="$detach $n"
done

for n in $moved; do
  if has "$n" "$repo_have"; then
    gh secret delete "$n" --repo "$REPO"
    echo "deleted repo-level $n"
  fi
done
for n in $detach; do
  gh api -X DELETE "orgs/$org/actions/secrets/$n/repositories/$repo_id" >/dev/null
  echo "detached $REPO from org-level $n"
done

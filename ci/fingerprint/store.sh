# ci/fingerprint/store.sh: where pass markers live. Source it.
#   marker_has <name> <hash>   0 when that pass is recorded; any error is a miss,
#                              so an outage runs the job instead of skipping it.
#                              So is a pass older than MARKER_MAX_DAYS
#   marker_put <name> <hash>   record it; 1 when the registry refused
#
# One GHCR package, tag <name>-<hash>, readable from GitHub's runners and ours,
# and from every ref (an actions/cache entry is invisible to other branches).
# curl, not docker: no daemon or login state needed.
# Env: MARKER_TOKEN (packages: read, write to record), MARKER_STORE to override.
MARKER_STORE="${MARKER_STORE:-https://ghcr.io/engram-app/engram-ci-markers}"
# MUST stay below the CI images' 15 days (ci/prune-ci-registry.sh): a pass that
# outlives its image makes CI skip the build, then fail pulling it.
MARKER_MAX_DAYS=14
_MARKER_TYPE=application/vnd.oci.image.manifest.v1+json

_marker_host() { local rest="${MARKER_STORE#*://}"; echo "${MARKER_STORE%%://*}://${rest%%/*}"; }
_marker_repo() { local rest="${MARKER_STORE#*://}"; echo "${rest#*/}"; }

# The token goes to curl on stdin (-K -): argv is visible to every process.
_marker_curl() { # <bearer> <curl args...>
  local bearer="$1"; shift
  printf 'header = "Authorization: Bearer %s"\n' "$bearer" | curl -sS --max-time 10 --retry 2 --retry-delay 1 -K - "$@"
}

_marker_bearer() { # <pull|pull,push>
  [ -n "${MARKER_TOKEN:-}" ] || { echo "MARKER_TOKEN unset" >&2; return 1; }
  printf 'user = "ci:%s"\n' "$MARKER_TOKEN" |
    curl -fsS --max-time 10 --retry 2 --retry-delay 1 -K - \
      "$(_marker_host)/token?service=ghcr.io&scope=repository:$(_marker_repo):$1" |
    jq -er .token
}

marker_has() {
  local bearer body
  bearer=$(_marker_bearer pull) || return 1
  body=$(_marker_curl "$bearer" -f -H "Accept: $_MARKER_TYPE" \
    "$(_marker_host)/v2/$(_marker_repo)/manifests/$1-$2" 2>/dev/null) || return 1
  # The body must BE a manifest: a registry that answered 200 to every path once
  # made everything a hit (Engram#470).
  jq -e --argjson days "$MARKER_MAX_DAYS" '
    type == "object" and has("schemaVersion") and
    (.annotations["org.opencontainers.image.created"] | fromdate) > now - $days * 86400
  ' >/dev/null 2>&1 <<<"$body"
}

marker_put() {
  local bearer api digest location sep manifest empty='{}'
  bearer=$(_marker_bearer pull,push) || return 1
  api="$(_marker_host)/v2/$(_marker_repo)"
  digest="sha256:$(printf %s "$empty" | sha256sum | cut -d' ' -f1)"
  # The manifest needs one blob to point at: the two bytes `{}`.
  if ! _marker_curl "$bearer" -f -o /dev/null -I "$api/blobs/$digest" 2>/dev/null; then
    location=$(_marker_curl "$bearer" -f -o /dev/null -D - -X POST -H 'Content-Length: 0' "$api/blobs/uploads/" |
      tr -d '\r' | sed -n 's/^[Ll]ocation: //p') || return 1
    [ -n "$location" ] || return 1
    case "$location" in /*) location="$(_marker_host)$location" ;; esac
    case "$location" in *\?*) sep='&' ;; *) sep='?' ;; esac
    _marker_curl "$bearer" -f -o /dev/null -X PUT -H 'Content-Type: application/octet-stream' \
      --data-binary "$empty" "${location}${sep}digest=${digest}" || return 1
  fi
  manifest=$(jq -nc --arg d "$digest" --arg t "$_MARKER_TYPE" --arg run "${GITHUB_RUN_ID:-}" --arg sha "${GITHUB_SHA:-}" '
    {mediaType: "application/vnd.oci.empty.v1+json", digest: $d, size: 2} as $blob |
    {schemaVersion: 2, mediaType: $t, artifactType: "application/vnd.engram.ci-marker", config: $blob, layers: [$blob],
     annotations: {"org.opencontainers.image.source": "https://github.com/engram-app/Engram", "org.opencontainers.image.created": (now | todate), "engram.run": $run, "engram.sha": $sha}}') || return 1
  _marker_curl "$bearer" -f -o /dev/null -X PUT -H "Content-Type: $_MARKER_TYPE" \
    --data-binary "$manifest" "$api/manifests/$1-$2"
}

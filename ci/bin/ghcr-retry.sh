# ci/bin/ghcr-retry.sh: the one GHCR read-retry loop. Source it, then
#
#   ghcr_retry <image-ref> <command...>
#
# runs <command> up to 3 times, TAG_STATE_RETRY_SLEEP seconds apart (default
# 5), and returns 0 on its first success (its stdout passes through). A
# non-zero exit means "transient, try again"; <command> prints its own error
# to stderr. Returns 1 after the 3rd failure, so a caller can tell a registry
# outage from a definite answer. Callers: ci/bin/ghcr-tag-state and
# ci/bin/latest-release-sha.
ghcr_retry() {
  local ref="$1" i
  shift
  for i in 1 2 3; do
    "$@" && return 0
    echo "::warning::reading $ref failed (try $i)" >&2
    [ "$i" = 3 ] || sleep "${TAG_STATE_RETRY_SLEEP:-5}"
  done
  return 1
}

# ci/fingerprint/record.sh
. "$(dirname "${BASH_SOURCE[0]}")/compute.sh"
record_marker() {
  [ "${IS_FULL_RUN:-false}" = true ] || { echo "not a full run; skip marker for $1"; return 0; }
  # Prefer the hash the fingerprint job already emitted + looked up (MARKER_HASH)
  # so the recorded tag matches a later run's lookup EXACTLY — recomputing here
  # would need the plugin SHA that job pinned.
  local job="$1" h; h="${MARKER_HASH:-$(job_hash "$job")}"
  # Non-fatal: a registry blip must not fail an otherwise green job, but say so.
  if marker_put "$job" "$h"; then echo "recorded $job-$h"; else echo "::warning::pass marker for $job was not recorded ($h)"; fi
}
if [ "${1:-}" = record ]; then record_marker "${2:?job}"; fi

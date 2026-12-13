# Rollback targets for .github/workflows/rollback-compat.yml: which OLD
# releases one dispatch runs against. Sourced; needs git and full history
# with tags (checkout fetch-depth: 0). Usage:
#   old_refs NEW_COMMIT OLD_INPUT [TARGETS_FILE]
# Prints "<ref> <commit>" per target, one line each, deduplicated by commit
# (the first ref naming a commit is kept). OLD_INPUT is
#   - a ref (a tag, a branch or a sha): that one target;
#   - latest-release: the newest release-v* tag (version order) in NEW's
#     history whose commit is not NEW's own, so it follows each new release;
#   - targets: every line of TARGETS_FILE (a checks dir's old-refs.txt;
#     `#` starts a comment), each a ref or latest-release.
# A ref that does not resolve, or resolves to NEW, fails the call.

latest_release() {
  local new=$1 tag
  while read -r tag; do
    [ "$(git rev-parse "$tag^{commit}")" = "$new" ] && continue
    echo "$tag"
    return 0
  done < <(git tag -l 'release-v*' --merged "$new" --sort=-v:refname)
  return 1
}

old_refs() {
  local new=$1 input=$2 file=${3:-} ref commit seen=" "
  local refs=()
  if [ "$input" = targets ]; then
    [ -f "$file" ] || { echo "no targets file '$file'" >&2; return 1; }
    mapfile -t refs < <(sed -e 's/#.*//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$file" | grep -v '^$')
    [ "${#refs[@]}" -gt 0 ] || { echo "$file lists no targets" >&2; return 1; }
  else
    refs=("$input")
  fi
  for ref in "${refs[@]}"; do
    if [ "$ref" = latest-release ]; then
      ref=$(latest_release "$new") || { echo "no release-v* tag in the history of $new" >&2; return 1; }
    fi
    commit=$(git rev-parse --verify -q "$ref^{commit}") || { echo "rollback target '$ref' does not resolve" >&2; return 1; }
    [ "$commit" != "$new" ] || { echo "rollback target '$ref' is NEW itself ($new)" >&2; return 1; }
    case $seen in *" $commit "*) continue ;; esac
    seen="$seen$commit "
    echo "$ref $commit"
  done
}

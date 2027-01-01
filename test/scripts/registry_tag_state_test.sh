#!/usr/bin/env bash
# ci/bin/registry-tag-state: the three answers, and both workflows use it.
# Runs against a fake curl; no network.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir "$TMP/bin"
cat > "$TMP/bin/curl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$ARGV_OUT"
printf '%s' "$FAKE_CODE"
exit "${FAKE_EXIT:-0}"
SH
chmod +x "$TMP/bin/curl"
export ARGV_OUT="$TMP/argv" LOCAL_REGISTRY=registry.test:5001

check() { # <http code> <curl exit> <expected>
  local got
  got=$(PATH="$TMP/bin:$PATH" FAKE_CODE="$1" FAKE_EXIT="$2" \
    "$ROOT/ci/bin/registry-tag-state" some-repo abc1234 2>"$TMP/err")
  [ "$got" = "$3" ] || fail "code $1, curl exit $2: got '$got', want '$3'"
}

check 200 0 exists
check 404 0 absent
check 503 0 unreadable
grep -q 503 "$TMP/err" || fail "an unreadable answer must log the status"
check 000 7 unreadable

grep -qx 'http://registry.test:5001/v2/some-repo/manifests/abc1234' "$ARGV_OUT" ||
  fail "wrong URL: $(cat "$ARGV_OUT")"

# One copy of the check.
for wf in verify.yml kwsearch-staging-image.yml; do
  grep -q 'ci/bin/registry-tag-state' "$ROOT/.github/workflows/$wf" || fail "$wf does not use registry-tag-state"
done
copies=$(grep -lE 'REGISTRY\}?/v2/[^ ]*manifests' "$ROOT"/.github/workflows/*.yml || true)
[ -z "$copies" ] || fail "own manifest check in: $copies"

# Every file the kwsearch binary is built from starts the image build.
python3 - "$ROOT/.github/workflows/kwsearch-staging-image.yml" <<'PY'
import fnmatch, sys, yaml
paths = yaml.safe_load(open(sys.argv[1]))[True]["push"]["paths"]
need = ["native/kwsearch/src/main.rs", "native/kwfeed/src/lib.rs", "native/Cargo.toml",
        "native/Cargo.lock", "native/rust-toolchain.toml"]
missed = [f for f in need if not any(fnmatch.fnmatch(f, p.replace("**", "*")) for p in paths)]
sys.exit(f"FAIL: no image build for {missed}" if missed else 0)
PY

echo "OK: registry-tag-state"

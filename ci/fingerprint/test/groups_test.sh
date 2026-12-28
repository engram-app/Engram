# ci/fingerprint/test/groups_test.sh
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
. ci/fingerprint/groups.sh
. ci/fingerprint/compute.sh
fail=0
h=$(group_hash elixir-src otp27); [ -n "$h" ] || { echo "FAIL elixir-src empty"; fail=1; }
[ "$(group_hash elixir-src otp27)" = "$h" ] || { echo "FAIL non-deterministic"; fail=1; }
if group_hash bogus otp27 2>/dev/null; then echo "FAIL bogus accepted"; fail=1; fi
[ "$(group_hash elixir-src otp27)" != "$(group_hash elixir-src otp99)" ] || { echo "FAIL beam not mixed"; fail=1; }
# every job maps only to known groups (+plugin is a sentinel, allowed)
for j in $(job_names); do
  for g in $(job_groups "$j"); do
    [ "$g" = "+plugin" ] && continue
    group_paths "$g" >/dev/null || { echo "FAIL job $j -> unknown group $g"; fail=1; }
  done
done

# INPUT COVERAGE: a job's marker key must include EVERY file that job reads.
# A path outside the key means a stale marker can skip a check the edit was
# supposed to re-run — and config files fail OPEN (they can only loosen a
# rule), so the miss is silent and permanent. Each pair below is a step that
# actually consumes that path in verify.yml; grep the step name to confirm.
job_covers() { # <job> <path> -> 0 if path appears in any of the job's groups
  local job="$1" want="$2" g p
  for g in $(job_groups "$job"); do
    [ "$g" = "+plugin" ] && continue
    for p in $(group_paths "$g"); do
      [ "$p" = "$want" ] && return 0
    done
  done
  return 1
}
# job:path pairs — "<job> <path> <verify.yml step that reads it>"
while read -r job path step; do
  [ -z "$job" ] && continue
  job_covers "$job" "$path" || { echo "FAIL $job hash omits $path (read by: $step)"; fail=1; }
done <<'PAIRS'
unit-tests openapi.json OpenAPI-spec-drift-gate
unit-tests .squawk.toml Lint-new-migrations-squawk
unit-tests priv Lint-DB-schema-splinter
unit-tests test Run-Elixir-unit-tests
lint .credo.exs Credo-strict
lint .dialyzer_ignore.exs Dialyzer
lint .sobelow-conf Sobelow
lint .sobelow-skips Sobelow
lint mix.lock Hex-CVE-audit-mix_audit
e2e-browser frontend browser-e2e-serves-the-SPA
e2e-crdt frontend tests/crdt-drives-the-SPA
e2e-clerk frontend test_105-signs-in-through-the-SPA
frontend-lint frontend frontend-lint-types-unit
frontend-lint lib/engram/mailer.ex frontend-lint-path-guard
frontend-lint priv/i18n/email frontend-lint-path-guard
storage-database Dockerfile boots-the-release-image
unit-tests native Run-Elixir-unit-tests-compiles-the-Rust-NIF
unit-tests .github/actions/hosted-mix exunit-and-db-gates-setup
lint .github/actions/hosted-mix lint-setup
e2e-crdt .github/actions/obsidian-stack e2e-crdt-setup
e2e-crdt .github/actions/obsidian-crdt-tests e2e-crdt-tests
lint native Compile-warnings-as-errors
storage-database native boots-the-release-image
native native Rust-lint-+-unit-tests
native test/support/fixtures Rust-lint-+-unit-tests-include_str-goldens
native frontend/src/wasm web-wasm-module-rebuilt-and-compared
PAIRS

# SOURCE SCAN: a tracked file that lib/, config/ or test/ names in a string must
# be in the unit-tests hash. An edit to one that is not replays an old pass.
# Sees "a/b.json", "../../a/b.json", "#{root}/a/b.json", ~s(a/b.json), ~w(a/b
# c/d) and Path.join([.., "a", "b.json"]). It cannot see a path assembled from
# variables or nested joins.
unit_paths=""
for g in $(job_groups unit-tests); do unit_paths="$unit_paths $(group_paths "$g")"; done
python3 - $unit_paths <<'PY' || fail=1
import re, subprocess, sys
covered = sys.argv[1:]
tracked = subprocess.run(["git", "ls-files"], capture_output=True, text=True, check=True).stdout.splitlines()
files = set(tracked)
dirs = {f.rsplit("/", i)[0] for f in tracked for i in range(1, f.count("/") + 1)}
# Named, not read.
NOT_READ = {"README.md"}
missing = {}
for src in tracked:
    # *.gen.exs and gen_*.exs run by hand and write the goldens under test/.
    if not re.match(r"(lib|config|test)/.*\.exs?$", src) or re.search(r"\.gen\.exs$|/gen_[^/]*$", src):
        continue
    text = open(src, encoding="utf-8", errors="ignore").read()
    names = set(re.findall(r'"([^"\s]+)"', text))
    code = "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))
    names |= set(re.findall(r"#\{[^}]*\}/([\w./@-]+)", code))
    for sigil in re.findall(r"~[sSwW][(\[{|\"]([^)\]}|\"]*)", code):
        names |= set(sigil.split())
    for joined in re.findall(r"Path\.join\(\[([^\]]*)\]", text):
        names.add("/".join(re.findall(r'"([^"]+)"', joined)))
    for name in names:
        path = re.sub(r"^(\.{1,2}/)+", "", name).rstrip("/")
        if (path in files or ("/" in path and path in dirs)) and path not in NOT_READ and path != "mix.exs" \
                and not any(path == c or path.startswith(c + "/") for c in covered):
            missing.setdefault(path, src)
for path, src in sorted(missing.items()):
    print(f"FAIL unit-tests hash omits {path} (named in {src})")
sys.exit(bool(missing))
PY
[ "$fail" = 0 ] && echo "groups_test OK"
exit $fail

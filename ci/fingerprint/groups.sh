# ci/fingerprint/groups.sh: single source of truth for CI input groups.
# group_paths <group>  -> echoes the pathspecs for git ls-tree
# group_hash  <group> <beam_tag> -> sha256 of tracked content under those paths (+ beam tag)
group_paths() {
  case "$1" in
    # native/: the Rust NIF crate rustler compiles during `mix compile`.
    # frontend/, openai-plugin/: files lib/ compiles in (csp.ex, key_aliases.ex,
    # tools_json, mcp/skills.ex).
    elixir-src)  echo "lib config mix.lock native frontend/scripts/csp-policy.json frontend/src/i18n/frontmatter-key-fields.json frontend/src/i18n/locale/keys mcp-tools.json openai-plugin/skills" ;; # mix.exs handled separately (version-stripped)
    # Not just test/: the unit-tests JOB also runs the OpenAPI drift gate
    # (diffs the committed openapi.json against a fresh regen) and squawk
    # (which auto-discovers .squawk.toml from cwd). Both were outside every
    # hash, so a commit touching only one of them hit a stale marker and
    # skipped the very check it should have re-run — and both fail OPEN
    # (a loosened squawk rule / a stale spec rides in silently). Same class
    # as .credo.exs living in lint-config.
    # The rest are files a test reads from outside test/ (groups_test.sh scans
    # the sources and fails on one that is missing here).
    unit-tests)  echo "test evals/skills/passed.json evals/skills/tools.json openapi.json .squawk.toml .env.example certs/rds-global-bundle.pem ci/exunit-timings.tsv ci/rollback-compat/boot-ddl.txt docker-compose.dev.yml docs/context/environment-variables.md e2e/headless/run.ts e2e/helpers/billing.py e2e/load/grant.sql entrypoint.sh frontend/src/analytics/events.ts frontend/src/spa-routes.json openai-plugin/plugin.json server.json" ;;
    # The verify.yml `native` jobs (cargo fmt/clippy/test, wasm32 guard). Its
    # Rust tests include_str! goldens under test/support/fixtures, so those
    # are inputs too, and so is the committed web wasm module the job
    # rebuilds and compares (frontend/src/wasm).
    native)      echo "native test/support/fixtures frontend/src/wasm" ;;
    # Whole priv/, not just migrations: priv/legal (ToS manifests the legal
    # seeder loads at boot), priv/static (SPA assets), priv/gettext, seeds, and
    # structure.sql all affect unit-tests / the booted release. Legacy
    # BACKEND_HASH hashed all of priv; under-including here silently skips jobs.
    priv)        echo "priv" ;;
    e2e-harness) echo "e2e" ;;
    frontend)    echo "frontend" ;;
    # Backend files the SPA's vitest suite reads (email strings, legal seeder);
    # the same list as frontend-shard's path guard.
    email-strings) echo "lib/engram/mailer.ex lib/engram/email/template.ex lib/engram/legal/seeder.ex priv/i18n/email" ;;
    # rel/ is COPY'd into the release image (Dockerfile `COPY rel rel`: env.sh.eex
    # cluster gate + RELEASE_NODE). ci/compose*.yml drive every e2e/storage stack.
    # Both were in BACKEND_HASH; dropping them lets a stack/release-env change skip.
    docker-image) echo "Dockerfile entrypoint.sh .dockerignore rel ci/compose.yml ci/compose.local.yml ci/compose.database.yml ci/compose.qdrant.yml" ;;
    # .dialyzer_ignore.exs gates the lint job's dialyzer step (a fatal check).
    lint-config) echo ".credo.exs .sobelow-conf .sobelow-skips .formatter.exs .dialyzer_ignore.exs mcp-tools.json" ;;
    # The CI logic itself: a change to the workflow or the fingerprint scripts
    # must bust EVERY job's hash (mirrors BACKEND_HASH including verify.yml), so
    # a CI-config change is never skipped by a stale per-job marker.
    ci-meta)     echo ".github/workflows/verify.yml ci/fingerprint ci/bin ci/mix-builder .github/actions/hosted-mix .github/actions/native-rust .github/actions/obsidian-stack .github/actions/obsidian-crdt-tests" ;;
    *) echo "unknown group: $1" >&2; return 2 ;;
  esac
}
group_hash() {
  local group="$1" beam="${2:-}" paths
  paths=$(group_paths "$group") || return 2
  { git ls-tree -r HEAD -- $paths 2>/dev/null
    if [ "$group" = elixir-src ]; then
      grep -vE '^[[:space:]]*version: "[0-9]+\.[0-9]+\.[0-9]+"' mix.exs | sha256sum
    fi
    echo "beam:$beam"
  } | sha256sum | cut -d' ' -f1
}

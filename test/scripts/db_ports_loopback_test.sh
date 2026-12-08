#!/usr/bin/env bash
# Guards every Postgres (5432) and Qdrant (6333) publish in the dev stack and
# CI: it must bind 127.0.0.1. A bare `-p 0:5432` or "5433:5432" listens on
# every interface, and docker's own iptables rules skip the host firewall, so
# the LAN reaches a database with the well-known engram/engram login. Every
# client of these ports is on the same host (localhost URLs), so loopback
# loses nothing.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }

# Prints every publish of container port 5432 or 6333 whose host side does not
# start with 127.0.0.1: compose `- "HOST:CONTAINER"` list items and docker
# `-p`/`--publish` flags.
find_open() {
  grep -nHE '(^[[:space:]]*-[[:space:]]*|(-p|--publish)[[:space:]=]+)["'"'"']?[^"'"'"'[:space:]]*:(5432|6333)\b' "$@" |
    grep -vE '(^[^:]+:[0-9]+:[[:space:]]*-[[:space:]]*|(-p|--publish)[[:space:]=]+)["'"'"']?127\.0\.0\.1:' |
    grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true
}

# The guard itself, against fixtures.
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/open.yml" <<'EOF'
      - "5433:5432"
      - "${CI_PG_PORT:-5433}:5432"
      - 6334:6333
            -p 0:5432 \
            -e POSTGRES_DB=x -p 0:5432 --tmpfs /x
          docker run --publish=0:6333 qdrant
EOF
cat > "$tmp/closed.yml" <<'EOF'
      - "127.0.0.1:5433:5432"
      - "127.0.0.1:${CI_QDRANT_PORT:-6335}:6333"
            -p 127.0.0.1:0:5432 \
          ci/bin/ci-docker-run-retry -d --name q -p 127.0.0.1:0:6333 \
      - "4000:4000"
      # `docker run -p 0:5432` races concurrent runners
EOF
[ "$(find_open "$tmp/open.yml" | wc -l)" -eq 6 ] ||
  fail "guard misses an open publish: $(find_open "$tmp/open.yml")"
[ -z "$(find_open "$tmp/closed.yml")" ] ||
  fail "guard flags a loopback publish: $(find_open "$tmp/closed.yml")"

open="$(find_open "$ROOT"/docker-compose.dev.yml "$ROOT"/ci/compose*.yml "$ROOT"/.github/workflows/*.yml)"
[ -z "$open" ] || fail "bind Postgres/Qdrant publishes to 127.0.0.1:
$open"

echo "OK: db ports loopback"

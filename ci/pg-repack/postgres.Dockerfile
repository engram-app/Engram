# CI Postgres with the pg_repack 1.5.3 extension, for verify.yml `pg-repack`
# (the `:pg_repack` test of Engram.Release.NotesRepack). Build context: repo root.
#
# Why this base: the official postgres image already used by every CI job
# (18.4), in its bookworm variant, because the one pin
# (scripts/pg-repack-fetch.sh) is PGDG's bookworm build, the same file the
# release image takes its client from. Prod is RDS PostgreSQL 18 (minor not
# pinned here); PostgreSQL keeps the extension ABI stable within a major.
# The extension files are unpacked from the pinned .deb rather than
# apt-installed, so the server stays exactly 18.4.
FROM postgres:18.4-bookworm
RUN apt-get update -y && apt-get install -y --no-install-recommends curl ca-certificates \
    && rm -rf /var/lib/apt/lists/*
COPY scripts/pg-repack-fetch.sh /tmp/pg-repack-fetch.sh
RUN sh /tmp/pg-repack-fetch.sh server

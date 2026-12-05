# The mix-builder image (BUILDER, ci/mix-builder/setup.sh's tag) plus the pinned pg_repack client and libpq5, for
# verify.yml `pg-repack` (ci/bin/mix runs in it via MIXW_IMAGE). The test
# spawns the client from the BEAM, so it must live where mix runs.
# Build context: repo root.
ARG BUILDER
FROM ${BUILDER}
RUN apt-get update -y && apt-get install -y --no-install-recommends libpq5 curl ca-certificates \
    && rm -rf /var/lib/apt/lists/*
COPY scripts/pg-repack-fetch.sh /tmp/pg-repack-fetch.sh
RUN sh /tmp/pg-repack-fetch.sh client /usr/local/bin \
    && test "$(pg_repack --version)" = "pg_repack 1.5.3"

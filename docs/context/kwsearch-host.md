# Context Doc: kwsearch prod host (arm64 binary, systemd)

_Last verified: 2026-12-08 (code only; no host exists yet)_

## Status

Backend side ready in PR #2717; the host itself comes with an engram-infra PR. Planned host: AWS t4g.micro (arm64, 1 GiB), Amazon Linux 2023 minimal, no Docker or ECS. kwsearch runs as a systemd service; an SSM command pulls the binary from a private S3 bucket, checks its sha256 and restarts.

## The binary

- CI (`verify.yml` `native-cross` job, `ci/bin/kwsearch-arm64`, restoring the cache `kwsearch-arm64-main` saves) cross-builds `native/kwsearch` for `aarch64-unknown-linux-gnu` against glibc 2.34 (AL2023's) with Zig + cargo-zigbuild, and uploads `kwsearch` + `kwsearch.sha256` as the `kwsearch-aarch64-linux-gnu` artifact on every PR and queue run where `native/` or CI changed (on main `kwsearch-arm64-main` uploads it).
- Not musl: `trim_heap` needs glibc's `malloc_trim` (without it closed writers' arenas stay mapped), and musl's allocator fragments under Tantivy indexing. It links only glibc, libm and libgcc_s.
- On main, `kwsearch-arm64-main` + `kwsearch-arm64-s3` upload to `s3://$KWSEARCH_S3_BUCKET/kwsearch/<commit sha>/{kwsearch,kwsearch.sha256}` via OIDC role `KWSEARCH_S3_PUSH_ROLE_ARN`. Both repo variables are unset until infra exists, so the jobs do not run. A release tag points at a main commit: deploy `kwsearch/<tag's sha>/`.

## The staging image (x86)

`.github/workflows/kwsearch-staging-image.yml` builds `native/kwsearch/Dockerfile` and pushes `engram-kwsearch:<first 7 of the commit>` to the FastRaid CI registry, on every main commit that changes what it is built from (`native/kwsearch/`, `native/kwfeed/`, the Cargo workspace files, the toolchain pin). For an older main commit: `gh workflow run kwsearch-staging-image.yml -f sha=<full sha>`. Nobody builds it by hand.

FastRaid pulls it as `127.0.0.1:5001/engram-kwsearch:<tag>`: its Docker trusts plain HTTP on loopback only, so the `10.0.20.214:5001` name the runners push to fails there. `ci/prune-ci-registry.sh` does not touch this repository.

## RDS CA (feed reader, verify-full)

The feed reader always uses TLS and verifies the chain and the hostname (rustls with only the roots in `KW_FEED_CA_FILE`, default `/etc/kwsearch/rds-ca.pem`).

The AL2023 system trust store (`/etc/pki/tls/certs/ca-bundle.crt`, the Mozilla set) does **not** carry the RDS roots (`rds-ca-rsa2048-g1` and the other per-region RDS CAs are private to AWS; the backend's `DATABASE_SSL_CA_FILE` doc in `lib/engram/runtime_config.ex` hit the same `unknown_ca`). So the unit must place the AWS global bundle:

```
curl -fsSL https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem -o /etc/kwsearch/rds-ca.pem
```

It is public (no secret). Bake it into the AMI or fetch it in the SSM deploy command; check it holds at least one certificate (kwsearch refuses to start on an empty bundle).

## Memory (process budget about 150 MiB; the rest is page cache)

| Env | Default | Meaning |
|---|---|---|
| `KW_WRITER_THREADS` | `1` | Indexing threads per shard writer, 1 to 8. |
| `KW_WRITER_HEAP_MB` | `50` | One writer's indexing heap (MiB), split over its threads. Under Tantivy's 15 MB per thread refuses to boot. Replaces `KW_WRITER_MB` (was 15). |
| `KW_MAX_WRITERS` | `32` | Open writers before the LRU closes clean ones. |
| `KW_HTTP_THREADS` | `2` | HTTP worker threads. |

The heap is a ceiling, not an allocation: a writer's segment arena exists only while it holds uncommitted docs, and the feed loop commits each shard right after applying it, so steady-state indexing memory is about one writer's heap (plus a concurrent `/bulk`).

## Stopping (SIGTERM, SIGINT)

`native/kwsearch/src/stop.rs`. The listener closes at once, so a health check or search gets a refused connection and the app falls back without waiting for a timeout. Requests in flight get 5 s; the feed loop stops between two shards; the process exits 0, at the latest 8 s after the signal. Keep any supervisor's kill timeout above 8 s (docker's default is 10 s, systemd's 90 s).

A kill at any moment loses nothing acknowledged. Each shard commit is one atomic Tantivy commit whose payload carries that shard's feed cursor, and the resume point (`held`, then `round`) is saved only after every shard of the round committed. A cut round is replayed from `held`, and each shard skips what it already has. `/bulk` answers only after its commit.

Two limits:

- An account or vault delete commits first (its docs stop matching), then purges its bytes from disk. A process that dies between the two does not redo that purge at the next start: the bytes go with the scheduled purge, `KW_PURGE_AFTER_S` (default 7 days) after the shard's oldest unpurged delete. The ordered stop finishes the purge unless it hits the 8 s exit.
- The ordered stop needs a SIGTERM. Terraform's docker provider force-removes a container it replaces (SIGKILL) unless `destroy_grace_seconds` is set, and staging's kwsearch container does not set it (checked 2026-12-22).

## Generations (a new format builds beside the served one)

`KW_GENERATIONS` lists the index sets this node holds (`1`, or `1,2` while a new format loads). `KW_READ_GEN` (default 1, must be listed) is the generation `/health` and the unlabelled `kwsearch_up`, `kwsearch_rebuilding` and `kwsearch_epoch_started_seconds` describe, so the fallback-alert gate on `kwsearch_rebuilding` never mutes or fires for a generation that is only loading. `/health?gen=N` asks about one generation. Per generation: `kwsearch_gen_rebuilding{gen}`, `kwsearch_gen_epoch_started_seconds{gen}`, `kwsearch_gen_bytes{gen}` (disk), `kwsearch_gen_searches_total{gen}` (shows a read switch), `kwsearch_gen_rebuilt_total{gen}`; load progress is `kwsearch_docs{gen="2"}` against `kwsearch_docs{gen="1"}`. `GET /cursor` adds `gens` (each generation's epoch and state). The app side: `Engram.KeywordStore.Tantivy.Gens` (`:kwsearch_write_gens`, `:kwsearch_read_gen`). Both generations apply every feed round, so writer time per round and disk roughly double while two are held; page cache is shared, so the served generation's cache hit rate drops during a load (watch gen 1 p95).

Ranking knobs are sent per search by the app (`Engram.KeywordStore.Tantivy.Ranking`, ServiceConfig overrides in percent): word pairs `kwsearch_w_quoted_pct` 200 and `kwsearch_w_adjacent_pct` 15 (gen 2), merged stretch `kwsearch_merged_avg_pct` 160 (gen 2), body stretch `kwsearch_body_avg_pct` 160 (gen 2). Defaults come from the held-out gen-2 quality gate (workspace `reports/2026-12-18-kwsearch-gen2-quality-gate.md`). Every knob is sent on gen 2 reads only (`kwsearch_read_gen` 2): a gen 1 body is today's, key for key, because a kwsearch binary from before the knobs refuses unknown fields (400, counted as a keyword fallback). So the app and kwsearch deploy in either order, and the ranking gain arrives with the read switch.

## Backend side

The backend trusts the kwsearch listener cert via `KWSEARCH_CA_PEM` (inline PEM, wins) or `KWSEARCH_CA_FILE`; see `docs/context/environment-variables.md`.

## Metrics (GET /metrics, bearer `KW_METRICS_TOKEN_FILE`)

kwsearch reports its own host view, so no node_exporter or cAdvisor runs beside it (`native/kwsearch/src/sys.rs`): `kwsearch_cgroup_*` is the systemd unit (prod, `MemoryMax=700M`) or the container (staging); `kwsearch_disk_*` is the filesystem and block device under `KW_DATA` (staging's btrfs pool has no block device, so no `disk_reads_total` there); `kwsearch_host_*` is the machine (in a container, FastRaid itself). Index series: `kwsearch_docs{gen}` (live chunk docs: a per-shard count walked from the per-user stats docs once at open, then moved by each commit, so a scrape reads no index), `kwsearch_index_bytes`, `kwsearch_shard_segments`, `kwsearch_commit_seconds` / `kwsearch_purge_seconds` histograms, `kwsearch_epoch_started_seconds`. Requests: `kwsearch_http_requests_total{route,code}` (route is a fixed set, unknown paths are `other`), `kwsearch_http_request_seconds{route}`, `kwsearch_http_in_flight`. A source that cannot be read is left out, never reported as 0.

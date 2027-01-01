# Context Doc: Prod Qdrant search latency spikes (search-pool queueing)

_Last verified: 2027-01-01 (code). The spike measurements are from 2026-11-16, on the old layout._

## Status
**The November cause is mostly gone; the rest is history.** In November the mechanism was proven (queueing, not CPU) and the cost per search (data read from disk) was likely, not proven. What changed since:

- **Per-user limit shipped** (`Engram.Search.Gate`, option 1 below): each node runs at most 4 Qdrant requests at once and 2 per user, and a search that gets no slot in 2.5 s answers `search_busy`.
- **Less to read.** The sparse keyword vectors and the 16-bit vectors are deleted (2026-12-24 and 2026-12-31). The volume holds 1.10 GB, not 9.7, on a node with 4 GiB of RAM, so the hot set can fit.
- **A hybrid search sends Qdrant one vector search.** The keyword half goes to kwsearch at the same time (`KeywordStore.Tantivy.hybrid_legs/4`).

Not measured: whether spikes still happen. The sections "What a search does when Qdrant is down" and "What it waits" (under Gotchas) and the queries are current. Still true too: one Qdrant CPU half, 4 search threads, a 4 s server limit.

## What This Is
Why prod Qdrant search p99 jumps from ~100 ms to ~4-4.7 s in short bursts, and how to measure it. Investigation was read-only (Grafana Prometheus/Tempo/Loki plus one Qdrant `GET /telemetry?details_level=1` via the Grafana Infinity datasource `infinity-qdrant-data`, which holds the key).

## Environment (November 2026)
- Prod Qdrant Cloud, package mx1: 500m CPU / 4 GiB (`engram-infra` `envs/prod/qdrant.tf`). Pod CPU limit 0.46 cores, memory limit ~3.8 GB.
- Qdrant 1.19.2, ARM, `system.cores = 1`.
- `search_pool = {mode: high_io, high_io_threads: 4, high_cpu_threads: 1}`: about 4 searches run at once, the rest queue.
- Collection then (today: `qdrant-disk-breakdown-2026-11-24.md`): dense float16 on_disk (3.0 GB, 0.55 GB cached), sparse `keyword` index on_disk (2.43 GB index, 0.75 GB cached; sparse storage 2.5 GB, 0.02 GB cached), on_disk_payload (1.1 GB, 0.55 GB cached), BQ always_ram (0.19 GB). Total 9.7 GB on disk vs 2.0 GB cached (Qdrant's own per-component cached counters from the collection memory telemetry). `hnsw m=0, payload_m=16` (per-tenant graphs). The hot set does not fit in RAM.

## What the spikes were (November 2026)
- **Queueing in the 4-thread search pool.** During a burst every request type slows together: p50 rises 50-200x (3 ms to 200-650 ms) and even by-id retrieve `POST /points` (no search) hit 4.39 s p99. One heavy query would not do that.
- **Source: bursts of hybrid searches from ONE MCP client** (~40 `search_notes` per minute, split across both web tasks; in-flight concurrency not measured), recurring near :40 each hour (looks scheduled; cadence inferred, not verified). Find the client with the Tempo queries below; do not record user ids in docs.
- **Hybrid bursts hit the timeout; the one sparse-only burst checked did not.** In the 03:15Z burst, ~130 light sparse-only queries queued (p50 0.25 s) but p99 stayed under 0.5 s. One sample, not a general rule.
- **Not CPU.** Worst spike minute: ~80 searches, CPU 0.013-0.017 cores (~25 ms CPU per search vs seconds of wall time). Night-long 5-min CPU 0.005-0.033 of 0.46 cores. Peak minute (0.073 cores) lined up with an upsert burst, not a search spike.
- **Not the optimizer, set_payload, or update queue** (`collection_running_optimizations` 0-1, update_queue 0, set_payload 0). Upsert bursts of ~400 per 10 min did not spike search on their own.
- Per-search wall time is LIKELY mmap page faults: BQ dense leg with `rescore: true, oversampling: 3.0` reads float16 vectors from disk, the sparse leg reads on-disk posting lists, and payload is on disk.

## Gotchas
- **Qdrant search p99 is CAPPED by the 4 s server timeout.** `server_timeout_s(:search)` = 5000/1000 - 1 = 4 s, client `receive_timeout` 5 s. Values of 4-4.7 s mean "timed out", and the real queue time is longer than the metric shows.
- **What a search does when Qdrant is down, timing out or answering 5xx.** While keyword reads are on kwsearch (`keyword_read` = `tantivy`, prod), a hybrid search answers with the kwsearch hits (`Engram.Search.VectorOutage`): a normal 200, one warning "Search degraded to keyword-only: vector store down", and `engram_prom_ex_search_degraded_total{cause="dense"}`. Keyword mode answers too, without the diversity pass. Vector-only and similar-notes searches fail, and so does everything on `keyword_read` = `sparse` (self-host: those vectors live in Qdrant). Not an outage: `search_busy` and a 4xx other than 408.
- **What it waits.** Refused connection: nothing. No answer to the connect: 2.5 s. Connected but hung: 5 s. Then the rest of that search skips Qdrant. A filtered search may first spend the same on the `n` index check (`Qdrant.n_filterable?/1`; a failed read is not cached), and any search up to 2.5 s for a gate slot. During a hang each search holds one of the node's 4 slots (2 per user) for those 5 s, so under load some are still refused `search_busy`: there is no circuit breaker on Qdrant.
- **Qdrant telemetry shows 500s while the app records 0 errors.** Telemetry had `POST /points/query/batch` 500 x5 at 4.00-4.15 s, but `engram_prom_ex_qdrant_request_total{status="error"}` had no series in 24 h. Why the app did not count them is NOT verified. Read Qdrant's own telemetry, not just the app counter.
- **The CPU metric is real**, not a broken scrape: daily max over two weeks is 0.21-0.43 cores, so it can show near-limit use. Low CPU during spikes is a true reading.
- cadvisor scrapes every 60 s: use `[2m]` rates at minimum for 1-minute views.
- Page cache from the container side = `working_set - rss`, flat at 1.61-1.63 GB through the burst. This is a different measure from the 2.0 GB above (Qdrant's per-component cached counters, taken at a different time), so the two will not match exactly.
- Hardware counters (`vector_io_read`, `payload_index_io_read`) are logical bytes, not disk ops; they rose 2.5x in the burst minute but do not prove disk IO.
- Tempo samples: only ~17 of ~200 `qdrant.query` spans kept, so in-flight concurrency is not measurable from traces.
- Operator bastion runs that do bulk `POST /points` retrieves can overlap and add to a spike window.

## Key Commands / Patterns (Grafana, `grafanacloud-prom` unless noted)
```promql
# Qdrant CPU (5m) and throttle ratio
max without (task, role) (rate(container_cpu_usage_seconds_total{job="prometheus.scrape.qdrant_sys",container="qdrant"}[5m]))
max without (task) (rate(container_cpu_cfs_throttled_periods_total{job="prometheus.scrape.qdrant_sys",container="qdrant"}[5m])
  / rate(container_cpu_cfs_periods_total{job="prometheus.scrape.qdrant_sys",container="qdrant"}[5m]))

# Validate the CPU metric can show load (daily max, 1m resolution)
max_over_time(max(rate(container_cpu_usage_seconds_total{job="prometheus.scrape.qdrant_sys",container="qdrant"}[2m]))[1d:1m])

# Server-side search latency (remember: capped at ~4 s)
histogram_quantile(0.99, sum by (le) (max without (task) (rate(rest_responses_duration_seconds_bucket{endpoint=~".*points/query.*"}[5m]))))
# Server request counts by endpoint (10m buckets)
max without (task) (increase(rest_responses_duration_seconds_count[10m]))

# App-side search counts and errors
sum by (op) (increase(engram_prom_ex_qdrant_request_total{op=~"hybrid_search|sparse_search|search"}[5m]))
engram_prom_ex_qdrant_request_total{status="error"}
# MCP search rate per minute
sum(increase(engram_prom_ex_mcp_tool_total{tool="search_notes"}[1m]))
```
```traceql
# grafanacloud-traces: which client drives the burst
{ name = "POST /api/mcp" } | count_over_time() by (span.app.user_id, span.gen_ai.tool.name)
{ span.gen_ai.tool.name = "search_notes" } | count_over_time() by (span.app.user_id)
```
Qdrant telemetry: `GET /telemetry?details_level=1` through the Infinity datasource `infinity-qdrant-data` gives the search pool config, per-endpoint lifetime avg/max, and 5xx counts with timestamps. Lifetime (since 10-25): `/points/query/batch` (hybrid) avg 447 ms; `/points/query` avg 4.3 ms; `POST /points` retrieve avg 248 ms.

Query shape today: `Qdrant.search_body/2` (one `/points/query` on `dense4_512`, filtered on `u`, 1-bit copy with rescore at `dense4_oversampling` 4 and `dense4_hnsw_ef` 512) and `Search` (pool = `max(limit*4, 20)` for group/rerank/MMR, `@widen_factor 16` for too-wide filters; MMR does a follow-up by-id retrieve with vectors). `hybrid_search_body/3` (`/query/batch` with a sparse leg) runs only on `keyword_read` = `sparse`.

## Options, if spikes come back
1. **App-side search limit with per-user fairness.** SHIPPED: `Engram.Search.Gate`.
2. **Less reading per search**: `dense4_oversampling` below 4, or no `with_vector` retrieve for MMR. Needs a recall check: 4-bit quality was accepted at 4 and 512.
3. **Short-lived cache of identical (user, query, scope) results.** Repeat rate NOT verified; add a hashed-query counter first.
4. **Rate-limit `search_notes` per MCP client** (existing RateLimiter). Blunt, hurts legit agents.
5. **Resize, last.** More CPU is unlikely to help, as CPU was not the bottleneck. Owner's money decision, engram-infra TF only, single node means a restart outage.

Not recommended: a longer search timeout (longer queues, same throughput).

## Ruled out (checked, did not match)
- Upserts and the optimizer: checked in 10-minute buckets, their bursts did not line up with spikes. OrphanSweep was NOT checked per minute. The 00:00-00:20Z spike window overlaps an operator bastion retrieve run, so that one window may be partly self-inflicted.

## References
- `lib/engram/vector/qdrant.ex`, `lib/engram/search.ex`
- `engram-infra` `envs/prod/qdrant.tf` (package, upgrade options)
- `docs/context/qdrant-small-node-ingest-oom.md`, `docs/context/qdrant-payload-put-slowdown-2026-10-26.md`

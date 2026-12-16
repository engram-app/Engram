# Embed cost metrics (Voyage tokens by tier, model, trigger)

Use when asking "who is spending Voyage tokens, and why". Complements the
per-user audit in the workspace repo's `docs/context/embed-spend-audit-recipe.md`
(that one reads Postgres; these are fleet-wide Prometheus series, no tenant ids).

| Metric | Labels | Meaning |
|---|---|---|
| `engram_prom_ex_voyage_embed_tokens_total` | `purpose, model, tier, trigger, actor, merged` | Billed tokens. `tier` = `free\|paid\|none`; `trigger` = `edit\|settle\|max_wait\|rebuild\|upgrade\|retry\|reconcile\|first_sync\|budget_wake\|restore\|dek_guard\|poison_retry\|none` (`none` = outside an indexing pass, e.g. search queries). |
| `engram_prom_ex_voyage_embed_tokens_per_chunk_bucket` | `purpose, model, le` | Histogram of batch-averaged tokens per chunk, one observation per Voyage request (tokens / texts; Voyage reports only the request total). Fixed buckets 25..8000. |
| `engram_prom_ex_indexing_chunks_total` | `outcome` | Chunks per committed pass: `embedded` (new point built) or `reused` (kept in place). |
| `engram_prom_ex_indexing_embed_passes_total` | `outcome, trigger, actor, merged` | One per committed `EmbedNote` pass. `outcome` = `embedded` (sent Voyage tokens) \| `deferred` (typed edit, keyword-only, dense waits for settle) \| `none` (nothing to send, or budget refused). `trigger` as above. |
| `engram_prom_ex_indexing_rename_embed_chunks_total` / `_tokens_total` | `deferred` | Rename-attributed spend: chunks (and estimated tokens, bytes/4) whose text is unchanged but whose title or heading prefix moved (Engram#2655, re-embed is by design). Counted once per burst, by the pass that first sees the change against dense-held rows. `deferred="true"`: a typed edit's keyword pass (dense bill follows at settle); `"false"`: an immediate (agent) pass. An estimate, not a bound. Over: a vector-cache hit (24 h) or a rename undone before settle is free but counted. Under: a rename after another edit in the same settle window is not counted (that pass reads keyword-only rows). Never counted: moves and path renames (not in the fingerprint), model or chunker switches, floor and rebuild passes. |

`actor` = `mcp\|plugin\|web\|rest\|system` (who wrote the note; `system` = a sweep, wake or park retry, no write started it; a CRDT checkpoint cannot tell the web editor from the plugin and reads `plugin`, so `web` is the web app's REST writes only). `merged` = `true` when the pass sent a merged chunk group (a note over its per-note point cap); per pass, so a merged note's request may also carry a plain chunk. A priority-9 job's `trigger` is its real reason (`first_sync`, `budget_wake`, `restore`, `dek_guard`, `poison_retry`); `reconcile` is now only the sweep.

Old `sum by (purpose)` queries still work: the new labels only split series.

```promql
# tokens by tier / model / trigger (indexing only)
sum by (tier, model, trigger) (increase(engram_prom_ex_voyage_embed_tokens_total{purpose="index"}[$__range]))

# rename-attributed tokens vs all index tokens (estimate)
sum(increase(engram_prom_ex_indexing_rename_embed_tokens_total[$__range]))
  / sum(increase(engram_prom_ex_voyage_embed_tokens_total{purpose="index"}[$__range]))

# reuse ratio (higher = more edits cost nothing)
sum(increase(engram_prom_ex_indexing_chunks_total{outcome="reused"}[$__range]))
  / sum(increase(engram_prom_ex_indexing_chunks_total[$__range]))

# dense (Voyage) passes per day, by why they ran
sum by (trigger) (increase(engram_prom_ex_indexing_embed_passes_total{outcome="embedded"}[1d]))

# typed-edit sessions collapsed: keyword-only passes per settled dense pass
# (before embed-on-settle every typed save's pass was dense, so this was 0)
sum(increase(engram_prom_ex_indexing_embed_passes_total{outcome="deferred"}[1d]))
  / sum(increase(engram_prom_ex_indexing_embed_passes_total{outcome="embedded", trigger=~"settle|max_wait"}[1d]))

# share of settled dense passes forced by the 30 min ceiling (still editing)
sum(increase(engram_prom_ex_indexing_embed_passes_total{trigger="max_wait"}[1d]))
  / sum(increase(engram_prom_ex_indexing_embed_passes_total{trigger=~"settle|max_wait"}[1d]))

# median of the per-batch average tokens per chunk (not a per-chunk median)
histogram_quantile(0.5, sum by (le) (rate(engram_prom_ex_voyage_embed_tokens_per_chunk_bucket{purpose="index"}[$__rate_interval])))
```

Caveats: `tier=none` also covers any embed call made outside `index_note_with_usage` (search queries and other direct callers). `trigger=retry` REPLACES the original trigger, so a retried edit or reconcile job counts as `retry`.  `embedded` counts new points including sparse-only ones (no Voyage
cost), so the ratio is a chunk ratio, not a token ratio; use the token counter
for money. `trigger=retry` is a re-attempt of an Oban job, `reconcile` is
backfill-priority work (sweeps, key rotation).

## Embed on settle (typed edits)

A typed save (plugin or web editor, not MCP) of an already-embedded note
re-indexes its keyword leg at the usual 30 s settle and sends Voyage nothing
(`outcome="deferred"`). Its dense pass (`Engram.Workers.EmbedNoteDense`) runs
after 5 min quiet (`trigger="settle"`), or at the 30 min ceiling while
editing continues (`trigger="max_wait"`). Knobs: `EMBED_DENSE_SETTLE_SECONDS`,
`EMBED_DENSE_MAX_WAIT_SECONDS`. Passes per note per day is not a series
(no note ids); read it as dense passes a day over distinct notes edited a day
(Postgres), or use the deferred / settled ratio above as passes per session.
First index of a new note and MCP writes still embed at once (`trigger="edit"`).

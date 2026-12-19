# Reading the keyword shadow compare: agreement and "is Tantivy better"

_Last verified: 2026-12-19_

`Engram.KeywordStore.Shadow` runs the kwsearch (Tantivy) keyword leg beside
the Qdrant sparse leg on a sample of keyword and hybrid searches
(`keyword_shadow_permille`). Two questions, two metric sets. All metrics are
in `Engram.PromEx.Search`; none carries a user, note id or query.

The compare runs while both stores are written, whichever one serves
(`keyword_read`): after reads move to kwsearch it keeps running until sparse
writes stop. Agreement (section A) reads the same. Opens (section B) do not:
once kwsearch serves, users see its list, so opens favour it. Read B then as
a regression check: a rising share of opens the sparse leg ranked higher
means kwsearch misses notes users want.

## A. How much do the legs agree (every ok compare)

Overlap figures are point (chunk) ids, top 10 of each leg.

| Metric | Meaning |
|---|---|
| `engram_prom_ex_search_keyword_shadow_total{outcome}` | compares by outcome (`ok`, `busy`, `skipped`, `error`) |
| `..._keyword_shadow_overlap_percent` | share of the sparse top 10 Tantivy also returned (one-sided: a short sparse list fully inside Tantivy's reads 100) |
| `..._keyword_shadow_overlap_top3_percent`, `_top5_percent` | symmetric: shared over the longer of the two top 3s / top 5s |
| `..._keyword_shadow_jaccard_percent` | symmetric: shared / union of the two top 10s |
| `..._keyword_shadow_top1_total{top1}` | `same` / `different` first hit (two empty lists count as `same`) |
| `..._keyword_shadow_tantivy_milliseconds`, `_sparse_milliseconds` | leg latency |

```promql
# Median overlap and Jaccard over a day
histogram_quantile(0.5, sum by (le) (increase(engram_prom_ex_search_keyword_shadow_overlap_percent_bucket[1d])))
histogram_quantile(0.5, sum by (le) (increase(engram_prom_ex_search_keyword_shadow_jaccard_percent_bucket[1d])))
# Share of compares whose top 10s matched fully (Jaccard, so Tantivy extras count
# against it; le="100" is inclusive since 2026-12-17)
(sum(increase(engram_prom_ex_search_keyword_shadow_jaccard_percent_bucket{le="100"}[1d]))
  - sum(increase(engram_prom_ex_search_keyword_shadow_jaccard_percent_bucket{le="99"}[1d])))
  / sum(increase(engram_prom_ex_search_keyword_shadow_jaccard_percent_count[1d]))
# Same first hit
sum(increase(engram_prom_ex_search_keyword_shadow_top1_total{top1="same"}[1d]))
  / sum(increase(engram_prom_ex_search_keyword_shadow_top1_total[1d]))
# p95 latency of each leg
histogram_quantile(0.95, sum by (le) (rate(engram_prom_ex_search_keyword_shadow_tantivy_milliseconds_bucket[1h])))
histogram_quantile(0.95, sum by (le) (rate(engram_prom_ex_search_keyword_shadow_sparse_milliseconds_bucket[1h])))
```

Low agreement alone is not bad: Tantivy uses per-user BM25, sparse uses
cross-tenant IDF, and about half of prod sparse vectors are stale and carry
filename tokens (Engram#3030). Staging differences were ranking only.

## B. Is Tantivy better (implied relevance)

An ok compare keeps both ranked lists as note ids in memory for 10 minutes
(`Shadow.Opens`, ETS, never persisted). When the same user opens a note the
server serves (REST `GET /notes/*path`, `GET /notes/by-id/:id` which is the
web app's fetch, MCP `get_notes`), each live compare that ranked it emits one
`keyword_shadow_open`: the note's rank in each leg (1 to 10, 11 = that leg
did not return it) and who found it.

| Metric | Meaning |
|---|---|
| `..._keyword_shadow_open_total{found_by}` | opened notes found by `tantivy` only, `sparse` only, or `both` |
| `..._keyword_shadow_open_tantivy_rank`, `_sparse_rank` | rank of the opened note in each leg (buckets 1, 2, 3, 5, 10; 11 lands in +Inf) |

```promql
# Mean rank of opened notes per leg (lower is better; absent counts as 11)
sum(increase(engram_prom_ex_search_keyword_shadow_open_tantivy_rank_sum[7d]))
  / sum(increase(engram_prom_ex_search_keyword_shadow_open_tantivy_rank_count[7d]))
sum(increase(engram_prom_ex_search_keyword_shadow_open_sparse_rank_sum[7d]))
  / sum(increase(engram_prom_ex_search_keyword_shadow_open_sparse_rank_count[7d]))
# Opened note was the leg's first hit
sum(increase(engram_prom_ex_search_keyword_shadow_open_tantivy_rank_bucket{le="1"}[7d]))
  / sum(increase(engram_prom_ex_search_keyword_shadow_open_tantivy_rank_count[7d]))
# Unique finds
sum by (found_by) (increase(engram_prom_ex_search_keyword_shadow_open_total[7d]))
```

**Tantivy is better** when opened notes rank higher in Tantivy (lower mean
rank, more `le="1"`) and `found_by="tantivy"` outnumbers `found_by="sparse"`.
Wait for a few hundred opens before reading it; at 250 permille that takes
days.

### Blind spots

- **Plugin searches give almost no signal.** The plugin opens results from
  the local vault and sends the server nothing on a search-result open (no
  ping exists, checked 2026-12-17), so its searches leave records no open
  matches. The signal comes from MCP and the web app.
- **Per node.** The record lives on the node that ran the compare; an open
  served by another node is missed. Accepted: it is a sample, and no
  cluster-wide store exists (`Engram.Cache` is per node, only evictions sync).
- **Any open counts**, not only a click on a result: a note the user opens
  for another reason within 10 minutes and that happened to be in a list
  counts too. The web app's first-view prefetch of the last note is one such
  read. Both legs get the same noise.
- **Raw legs, not the served list.** Users see the fused list (dense leg,
  name leg from `NameTerms`, keyword leg). The compare ranks raw keyword legs,
  so it measures the keyword leg's ranking, not end-to-end quality.
- One extra Postgres read (points to notes) per ok compare, in the
  background task. Memory is capped at 3 compares per user and 5 000 users
  per node (`:kw_shadow_open_max_users`).

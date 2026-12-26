# Index changes heal themselves: version stamps + the reconcile sweep

_Last verified: 2026-11-03_

**The standard:** a change to how notes are indexed must reach every EXISTING
note on its own, on SaaS and on every self-host install. A release that needs
"operator: run X per vault after deploy" is a defect. Self-hosters will never
run it, and in SaaS prod the exec path needs the dormant break-glass user.

## The mechanism

Each kind of index change has a version constant in code and a stamp per note.
`Engram.Workers.ReconcileEmbeddings` (at boot, on `kick/0`, a 3-hour cron
backstop, and every 5 min while `IndexVersions` is open: each run queues its
successor; no per-sweep cap) selects notes whose stamp is behind and sends
them to the cheapest worker that brings them current. It queues
`RebuildStaleNote` and `RefreshKeywordVectors` only while
`Rebuild.qdrant_open?/0` holds; with the gate shut it skips them and the
next chained run asks again. While 5,000 `RebuildStaleNote` jobs are pending
it also skips the fleet version walk: that walk reads all of `notes` and, with
a full queue, only re-stamps notes already queued.

| Change | Bump | Stamp | Sweep sends to | Cost |
|---|---|---|---|---|
| Keyword encoding: tokenizer, stemmer, BM25 weighting, WHICH text is encoded | `Engram.KeywordIndex` `@version` | `notes.keyword_version` | `RefreshKeywordVectors` (sparse vectors rewritten in place) | no embedder call |
| Chunk boundaries or chunk text | `Engram.Parsers.Markdown` `@chunker_version` | `notes.chunker_version` | `RebuildStaleNote` (EmbedNote's maintenance path) | re-embed, unmetered |
| Embed model (`DOC_EMBED_MODEL` / `EMBED_MODEL` / the embedder's default) | nothing: config | `notes.embed_model` (dense notes only) | `RebuildStaleNote` | re-embed, unmetered |
| Payload shape only (since R3a the payload is the identity `u`, `v`, `n`, so this means only `n`; vectors unchanged) | `Engram.Indexing.PayloadV6` `@version` | `note_index_state.payload_version` | `ReconcileNotePayloads` (one `set_payloads` batch per page) | zero embedder calls |

**Version rebuilds are unmetered (decided 2026-10-04).** A rebuild of unchanged
content is our maintenance, not the user's usage: it never counts against an
embed cap, even a spent one, and its spend is reported only as
`engram_prom_ex_indexing_maintenance_embed_tokens_total`. A note that HAS
dense vectors keeps them; a sparse-only note stays on the normal budget, so a
bump never grants dense vectors a cap refused. A note needing a full rebuild
skips the keyword sweep (the rebuild stamps both).

NULL means "built before the stamp existed", which is stale. Neither column is
backfilled by its migration: NULL is the evidence of which notes need work.

Every full index (`EmbedNote`) stamps both versions. `RefreshKeywordVectors`
rewrites the keyword vector of every point it can match (dense, sparse or the
legacy unprefixed fingerprint; a row with NO fingerprint, legacy or cleared by
a DEK rotation, by position and offsets) and stamps `keyword_version`. It NEVER
re-embeds: a point it still cannot match is a boundary the current chunker no
longer produces (a v1 chunk whose base64 blob v2 strips), on a note with a
stale `chunker_version`, which the chunker rebuild owns. (An earlier draft re-embedded them; review
found that would have been a near-corpus Voyage bill, and over a spent Free
budget a sparse-only pass that deletes dense points.)

The keyword sweep stamps the same #897 cooldown (`embed_retry_after`) at
selection as the embed sweep, so a note whose resparse keeps failing (a lost
Qdrant point 404s `update_vectors`) is retried once per window, not every tick.

## When you change indexing, ask

1. Do stored vectors for an UNCHANGED note differ after my change? If not, bump
   nothing.
2. Did only the keyword vectors change? Bump `KeywordIndex` `@version`.
3. Did chunk boundaries or chunk text change? Bump `@chunker_version`.
4. Does the sweep route it to a worker that cannot do more than needed? The
   keyword sweep deliberately does NOT go through `EmbedNote`: 96% of prod notes
   also carry a stale `chunker_version` (2026-10-05), and `EmbedNote` answers
   that with a full re-embed.

## Cost of a bump

Every note re-embeds once. The first sweep after the deploy queues all of
them, and the embed queue's concurrency sets the rate. At the 2026-10-04
corpus (4,195 live notes, 96% on an older chunker) that is about 20M Voyage
tokens at most, roughly $2.40. The 0.42.0 rebuild took about two hours under
the old 500-per-15-min cap; uncapped, expect the queue's drain time (a
500-note batch drained in ~2 min). Settle
chunking before it is expensive: bundle boundary changes into one bump.

## Rollout notes

- Cron is leader-elected across every node, web included, and a rolling
  deploy overlaps old and new tasks on one `embed` queue. A job a new node
  enqueues can run on an old node. That is why the sweep's worker is
  `RefreshKeywordVectors`, a name the previous release lacks: its
  `ResparseNote` re-embedded unmatched notes. Version rebuilds go through
  `RebuildStaleNote` for the same reason: the previous release's `EmbedNote`
  rebuilt stale-chunker notes METERED, and a spent Free cap would have dropped
  their dense vectors for good. Apply the rule to any new sweep: if the
  previous release would do something expensive with the job, give the job a
  worker that release does not have.
- The reuse fingerprint and the model stamp name the same model
  (`Indexing.embed_model/0`, which falls back to the embedder's default). A
  fingerprint naming no model would reuse old-model vectors under a new stamp.
- One pass, not two. `RefreshKeywordVectors` rewrites `chunks.token_count`, so
  the vault's avgdl moves during the sweep, and notes refreshed early are
  normalized against an average built mostly from old lengths. For #1615 that
  is a few percent of the BM25 length term: a ranking nudge, not a defect.
  Each later edit re-normalizes its note.
- A note whose points cannot match is stamped anyway and logs ONE info line
  (`resparse left unmatched points`, `stale_chunker: false` on a current
  chunker, shipped to Loki). Should not happen on a current chunker (it
  reproduces its own offsets); that line is the tripwire if it does. The
  unmatched points keep their old keyword vector until an edit re-embeds the
  note. Until 2026-10-30 such a note stayed unstamped and warned every
  backoff window: in prod 671 notes looped twice an hour from the 0.69.0
  deploy (~1,300 oban warnings/hour, firing `engram-prod-loki-oban-discard`),
  each pass rewriting the matched points for nothing.
- It did fire, 2026-10-28 on staging: 1,300 notes, every one a Free note
  embedded with `voyage-4-lite` (35 users), none of the 19,632 large-model
  notes. Cause: resparse runs OUTSIDE an index pass, so it had no pass model
  and built every dense fingerprint as `dense:<embed_model = voyage-4-large>/`.
  A lite point's fingerprint never matched, and because the row HAD a
  fingerprint the offset fallback was skipped. Each note retried every
  cooldown window forever, kept its old keyword dims, and its matched points
  (multi-chunk notes) were rewritten every cycle. Fix: `fingerprint_models/0`
  in `Indexing`, every plan model per plan (`EmbedModels.acceptable(:free)`),
  shared by `resparse_note/2` and `rekey_fingerprints/3`. Not the note's
  `embed_model` stamp: it names the CHEAPEST model the note holds, and a Free
  note keeps large vectors next to new lite ones, so one note's points can
  carry both names. Stuck notes heal on the next sweep, no operator step.
  Rule: any path that computes a dense fingerprint outside `with_pass_model`
  must go through `fingerprint_models/0`.
- `INDEX_REBUILD=dry_run` does not stop the keyword sweep, by design. The
  sweep runs in every mode against `Rebuild.target_versions/0` (the pins,
  `{3, 2}`, off and dry_run, until the build's pass has completed), and a NULL `keyword_version` (cleared by payload
  drift healing in `ReconcileNotePayloads`, a DEK rotation, or kept NULL by
  EmbedNote's compare-and-set stamp) is behind any target.
- Watch it: `RefreshKeywordVectors` jobs in the `embed` queue at backfill priority; the
  `reconcile_embeddings: queueing keyword-stale notes` debug line carries
  `eligible_count` / `total_count`.

## A newer stamp is current

A NEGATIVE `keyword_version` (`-4`) is encoding 4 in the kwsearch feed only: its
sparse write was skipped (`Engram.KeywordStore.SparseGap`,
`qdrant-keyword-vector-drop.md`).

`chunker_version` and `keyword_version` are compared with `<`, not `!=`
(`IndexVersions.stale_dynamic/0`, `keyword_stale_dynamic/0`,
`EmbedNote.version_stale?/1`). A release that meets a note stamped by a NEWER
release leaves it alone, so rolling back rebuilds nothing, and the roll
forward finds those notes still current. Before this, a rollback from a
chunker bump re-indexed every note twice. `embed_model` is a string with no
order, so a model rollback still rebuilds.

## A payload-only change has its own stamp

`payload_hash` is the hash of the note's identity payload (`u`, `v`, `n`,
`Indexing.identity_hash/1`, R3a), stamped by every index pass; a new
payload SHAPE never clears it, so before the stamp a new shape reached only
edited notes. `note_index_state.payload_version` (NULL = the baseline, the
shape before the column existed) is the stamp for the shape.
`ReconcileNotePayloads` selects `payload_hash IS NULL OR
COALESCE(payload_version, baseline) < PayloadV6.version()`, merges the new
payload onto the points that do not hold it (`Qdrant.set_payloads/2`, never an
upsert, never `PUT /points/payload`) and stamps the note. It is compared with
`<`: a newer stamp is current, so a rollback rebuilds nothing. It is NOT a
reason to bump `KeywordIndex`/`chunker` versions, and it never calls the
embedder. Rollout order and rollback rule: `docs/context/payload-v6.md`.

## Off after the pass is the steady state

`Rebuild.target_versions/0` under `off`/`dry_run` is the newest completed
`index_versions:chunker=C,keyword=K,model=*` pass (`IndexVersions.newest_completed/1`:
any model, any ledger version, capped at the build, cached 30 s), never below
the pins `{3, 2}`. So after the v5 pass, turning `INDEX_REBUILD` off stamps
edits 5 / 5 (what their points hold) instead of regressing them to 3 / 2, and
the next chunker or keyword bump keeps stamping 5 / 5 until ITS pass completes.
A self-host install that never ran the v5 pass has only the pre-v5 row (or
none) and keeps the pins: its old notes stay current and nothing re-embeds.
The model is left out because it has its own stale term.

Accepted risk: an install that completed a pass, rolled back to an older
chunker, edited notes there, then rolled forward finds those edits
version-stale against the completed pass under `off`, and rebuilds them
without the `on` pacing or ledger. The stamps are honest (those points really
are older), the case needs a rollback across a completed pass, and the
rebuild is the correct work.

A cleared keyword stamp after the ledger closed (payload drift heal in
`ReconcileNotePayloads`) used to wait for the daily re-verify: the prod v5
gate found exactly one such note on 2026-11-02 (heal at 05:54 UTC, after that
day's 04:02 re-verify; the re-verify now runs at 10:02 and only walks the
version term on request). The heal now queues `RefreshKeywordVectors` for the note
itself, as `RepathNoteIndex` does after a rename.

## The completion ledger stops the version scans

Once `Engram.DataMigrations.IndexVersions` is done, `ReconcileEmbeddings` drops
the version term and skips the keyword scan. Bumping the chunker, keyword or
model version renames the migration (its name carries all three), which reopens
both scans. No operator step is involved; see
`docs/context/data-migrations-ledger.md`.

**Version checks after done.** Done does not stay true by itself. Three
things put version-stale notes back after the migration closed, and none
renames it:

- a rollback then roll-forward (the old release re-stamps old versions on the
  notes it re-indexes for an edit, then the new name is already done);
- restoring a soft-deleted vault (its notes were excluded while deleted);
- a rolling deploy, where an old-release node stamps an old version after a
  new node marked the new name done.

None of them is a daily walk any more (Job Load Audit 2026-11-03: the 04:02
walk was the heaviest statement of the day). Each requests a version check
(`ReconcileEmbeddings.version_check/1`, a row in `maintenance_cursors`, so a
replaced job cannot drop it):

- a restore requests one for that vault; the next plain sweep runs the
  version term over that vault's notes only, through a vault-leading index;
- a boot whose index versions (`IndexVersions.name/0`) differ from the last
  boot's requests one for the fleet, which pages stale notes in id windows on
  the re-verify chain: 5-minute hops, at most `@version_check_hops` (12).

The daily re-verify itself (`{"2 10 * * *", args: %{"mode" => "reverify"}}`,
the 10:00-11:15 UTC off-peak window) keeps the budget and note-cap sweeps and
chains at most `@reverify_hops` (4) hops. A request is cleared only by a run
whose version term ran with nothing left; a shut Qdrant gate leaves it for the
next run.

## A refused keep-dense pass parks until edited (2026-12-04)

A recap (`recap: true`, the over-cap sweep) and a version rebuild run with
`keep_dense: true`. When planning cannot index the note dense (`Indexing`
`refusal/5`: `per_note_cap`, `oversized_chunk` or `account_budget`) the pass
returns `{:error, :over_budget}` and leaves the note exactly as it was. Before
this, EmbedNote just returned `:ok`, so:

- the daily over-cap sweep picked the same notes every morning (prod: ~400 a
  day, 823 on 2026-12-01; ~0 Voyage tokens, but the 0.5 vCPU worker pinned);
- a refused version rebuild stayed version-stale with a lapsed backoff, which
  `budget_users/3` reads as "a rebuild is coming": its owner was never
  budgeted again.

Now EmbedNote parks the note (`Rebuild.park_until_edited/1`, guarded on the
content it loaded) and Indexing counts the refusal in
`engram_prom_ex_indexing_maintenance_refused_total{reason}`. The edit's own
pass ends the park (an over-cap edit floors the note, as any edit does).

A parked version-stale note does not hold the pass open
(`IndexVersions.run_pass/0`, 2026-12-26): no sweep queues it again, so 13
notes kept the prod 2x pass from ever closing, with the queue empty and the
spend at 0. A note gets there by a refusal, a second payment for the same
content, or a cost-drift park (`Rebuild.park_drift/2`, 257 in 45 days). For
the 13 the cause is inferred, most likely older drift parks: prod has no route
to read the rows. They stay searchable at the old version until edited, except
that a key rotation or a keyword version bump leaves such a note out of
keyword search until its next edit (search by meaning still finds it).

A pass that closed logs `data migration pass` with `result=done` for its
`index_versions` name (the runner: at boot and at minute 33). `target=` in the
hourly rebuild report does NOT show it: under `on` it always names the build.
Turn `index_rebuild` off only
after that line, or new notes are cut at the old version and paid for twice.

Why park and not floor: flooring would drop dense vectors from paying users'
notes (a product call), and a floored note that cannot fit its cap is not
promotable either.

The budget sweep's `promotion/2` used to promote a floor note without
checking its per-note cap, so the promotion pass floored it again every day
(0 Voyage, worker time only). It now skips a floor note whose text needs more
than `cap x 7,500` estimated tokens (`Indexing.never_fits_note_cap?/2`, a
lower bound: a note near the line can still slip through once a day). A
raised cap makes it eligible again with no stamp to clear; parked notes are
already skipped as `busy`.

Budget churn is not a token cost: over 30 days to 2026-12-04 every
`RebuildStaleNote` pass (demote, promote, recap; `trigger="rebuild"`) paid
465K Voyage tokens against 309M for `edit` and 185M for `reconcile`. Accepted cost of the
park: such a note keeps its extra points over the cap, is skipped by the
budget sweep's demotions (`busy`), and a later chunker bump does not rebuild
it until it is edited (the same as a too-long park).

## Keyword v5: phrase pairs dropped (2026-10-27)

v4 added an adjacent-word pair dim per chunk so a quoted query could match
word order inside Qdrant. Measured on prod `engram_notes` (6.89 GB, 408k
points): sparse index + storage was 4.64 GB, and pairs were 50 to 70% of the
sparse entries. The founder decided to drop them; v5 is unigram-only again.

**Quoted phrases now work at query time** (`Engram.Search.PhraseCheck`): when
the query has a double-quoted span, up to 150 of the top 200 fused candidates
(constants in that module; the top 100 before 2026-12-23) have their chunk text
checked by the Rust tokenizer (`phrase_matches_nif`): the
language-stemmed raw-token stream of the text must hold the phrase's stream
contiguously. Matches are promoted above non-matches (stable, nothing is
filtered, empty or missing text is just unverified). Text is read only up to
64 KB per candidate, so a phrase deep in a floor point stays unverified. The
id fetch limit rises to 200 for such queries and the page is cut back to its
usual size after promotion. Loading a hit is the expensive part (its note is
read, decrypted and chunked again), so past the first 100 only 50 more are
loaded, only when the first 100 hold too few exact matches to fill the page,
and never a hit that only the meaning leg returned. Loading all 200 ranks
about the same (quoted nDCG@10 1.000 against 0.998, and 0.980 at 100) for
twice the extra loads. The dense vectors for MMR are fetched after the cut,
for the pool only. Telemetry: `engram_prom_ex_search_phrase_checked_total`
and `..._phrase_promoted_total` (no query text). `search_performed` carries
`quoted: true|false` to see how often phrases are used.

**Rollout trap: the in-place rewrite makes disk PEAK before it falls.**
`RefreshKeywordVectors` upserts new (smaller) sparse vectors, but Qdrant only
reclaims the old segment space when the optimizer vacuums, so while the pass
runs, disk and RAM go UP, not down. Watch the Qdrant volume, and let the
vacuum run before judging the saving. Under `INDEX_REBUILD=off|dry_run` the
sweep targets `Rebuild.pinned_versions/0` (keyword 2), so nothing moves until
`on`. No Voyage call is made. The sparse `f16` datatype and the vacuum
threshold are separate changes (staging plus an infra PR).

**The rewrite is paced, so the peak cannot reach strict mode.** Each
`RefreshKeywordVectors` job first passes `Rebuild.qdrant_pace/1`, the same
Qdrant half of the gate the v5 rebuild's `pace/1` uses (minus the Voyage
token bucket, since a resparse costs nothing). It snoozes (never fails)
while any check below fails: 30 s the first time, then doubling with up to
25% jitter to a 600 s ceiling (`Rebuild.gate_snooze/1`, by Oban's
`meta["snoozed"]`). The growth matters: every snooze is a Postgres UPDATE,
and on 2026-10-30 a 10,000-job backlog re-polling a shut gate every 30 s
logged 133,443 snoozes in 15 minutes for ~7,800 rewrites and took prod RDS
CPU from ~8% to ~25% avg for the whole sweep. At the ceiling the same
backlog wakes ~15 times a second instead of ~330. The checks:

- disk is at or over the lower of `:rebuild_max_disk_percent` (default 75)
  and 5 points under the user-write preflight (`Qdrant.preflight_limit/2`,
  the live strict-mode limit less `QDRANT_PREFLIGHT_MARGIN_POINTS`), from the
  cached `Qdrant.pressure/0` volume reading. The live limit is not a fixed 85:
  it is capacity less a reserve that scales with the collection, clamped to
  70..95, so it falls as dead copies grow the collection. Tying the gate to
  it keeps the pass stopping before users' own writes are held back.
  Unknown capacity (self-host has no `/sys_metrics`) never blocks.
- the update queue holds more than 100 operations, or
- the optimizer is behind: collection not green, optimizer not ok, or more
  than `:rebuild_max_queued_points` points awaiting optimization. Waiting on
  the optimizer is what lets the vacuum keep pace with the dead copies.

**The disk gate can stall the pass for good.** The vacuum optimizer only
rewrites a segment once its dead share passes `deleted_threshold`
(`QDRANT_DELETED_THRESHOLD`, default 0.2). The sweep walks notes by id, so
its dead copies spread evenly over every segment: no segment vacuums until
about 20% of the corpus is rewritten, which costs about 20% of the
collection's size in dead copies on top of today's disk. If that sum
reaches the disk gate first, the gate stops the writes that would push a
segment over the threshold, nothing vacuums, disk never falls, and the
sweep snoozes forever (users unaffected). Check before a bump, all in
percent of capacity: `disk% + 100 x 0.2 x disk_bytes / capacity + one
segment's optimization copy` must sit under the gate; if not, lower
`QDRANT_DELETED_THRESHOLD` first. A sustained
`rebuild_gated_total{reason="disk"}` with a flat disk line is the stall.

The full rebuild shares this gate, so it gets the disk check too. A user's
edit (`EmbedNote`) is never gated. Snoozes are counted by reason in
`engram_prom_ex_indexing_rebuild_gated_total{reason}` (`disk`, `queue`,
`optimizer`, `unavailable`, and `tokens` for the rebuild).

The sweep also stops topping up once `:keyword_refresh_backlog` (default
10,000) `RefreshKeywordVectors` jobs are pending. Before that cap, one
reconcile tick queued every keyword-stale note in the fleet at once.
Concurrency is the `embed` queue's limit (5 per worker node), shared with
user edits, which run first (keyword jobs are backfill priority).

**Kill switch: `:keyword_refresh` (no deploy).** `INDEX_REBUILD=off` is NOT
the brake for this sweep. Off drops the keyword target to the pin (2), so
v5-stale notes stop being queued, but jobs already queued (up to the
backlog cap) never read the mode and keep rewriting, and off also halts the
whole v5 pass. Use the runtime override instead, from a release shell on
any one task (ECS Exec, see the workspace `docs/deployment.md`):

```bash
aws ecs execute-command --cluster engram-prod --task <task-id> \
  --container engram --interactive \
  --command "/app/bin/engram rpc 'Engram.ServiceConfig.override(:keyword_refresh, false, by: \"<you>\") |> IO.inspect()'"
# resume: override(:keyword_refresh, true, ...). clear(:keyword_refresh, ...)
# falls back to KEYWORD_REFRESH; prod no longer sets it (engram-infra PR 1688),
# so the default true applies and clear leaves the sweep ON.
```

**Boot default: `KEYWORD_REFRESH` (env).** The override's fallback is the
`KEYWORD_REFRESH` env var (`true` default, so self-host needs nothing). Set
`KEYWORD_REFRESH=false` on BOTH the web and worker task defs (the
reconcile cron and the `embed` queue run on the worker) to boot a release with the sweep
already off, no rpc after the deploy. Then the override is how it goes on:
`override(:keyword_refresh, true, ...)` starts it, `override(..., false, ...)`
or `clear(:keyword_refresh, ...)` stops it again (clear falls back to the env
value, so with `KEYWORD_REFRESH=false` "clear" means OFF, not resume). An
invalid value refuses to boot. Prod does not set it (engram-infra PR 1688
removed it), so there the env default is true and `clear` means ON.

Effect: the write evicts the cached overrides on every node (CacheSync), and
the 15 s cache TTL bounds a lost eviction, so every node reads it within
15 s. From then on each queued `RefreshKeywordVectors` job snoozes 300 s at
perform time before any Qdrant call (a job mid-rewrite finishes its one
note), and the reconcile sweep queues and stamps nothing. Cleared, the
snoozed jobs run on their next wake and the next reconcile run (the rollout
chain, within 5 min) tops the backlog up again: no operator backfill. "Back on" means the
resolved value is true: an override of true, or a clear where
`KEYWORD_REFRESH` is unset/true. `EmbedNote` (user
edits) never reads it.

The two knobs are runtime overrides too, same command shape:
`override(:keyword_refresh_backlog, 0..1_000_000)` (0 also stops the sweep
queueing, but leaves queued jobs running) and
`override(:rebuild_max_disk_percent, 1..100)` (also gates the rebuild). On prod and
staging the disk percent is a service flag instead and the override is refused.
The gate verdict is cached 30 s per node, so a disk-percent change lands
within 15 s + 30 s. `Engram.ServiceConfig.list()` shows what is set. Self-host
leaves all three unset: the defaults (on, 10,000, 75) apply.

## The 2x chunk sizes are a setting (chunker 6)

`chunk_2x` (service flag, default off) makes this build chunker 6: the same
chunker with every size doubled (`Markdown.sizes/1`, passed to Rust as an
argument). It is a setting and not an `@chunker_version` bump because prod
runs with `INDEX_REBUILD=on`: a bump would start a paid pass on deploy.

- **The flag alone embeds nothing.** `rebuild_ledger.chunker_version` names
  the chunker a budget was sealed for (NULL is 5). While it is not the
  build's, `Rebuild.mode/0` reads `off` and the target stays the last
  completed pass.
- **Order on prod and staging, all flags** (`service-flags.md`), one PR each:
  1. `chunk_2x: true` with `index_rebuild: "dry_run"` in the SAME file (a node
     loads all keys or none), and `rebuild_report: true`. The dry run drops the
     old manifest, pins and ledger, then seals: two sweeps, 3 to 6 hours.
  2. Read `rebuild report` in Loki: every node `mode=dry_run`, `sealed=true`,
     `skipped=0` (skipped notes count as free), `estimate_usd` as approved.
  3. `index_rebuild: "on"`: the paid pass.
  4. Pause: `rebuild_max_disk_percent: 1` (within a minute and a half). Stop:
     `index_rebuild: "off"`. Done: `index_rebuild: "off"`, keep `chunk_2x`.
- **Nothing is paid for on a default.** A pass needs a budget sealed for chunker
  6, and at `chunk_2x` the `on` must come from the flags file itself: a DB row
  or env `on` (both left from the v5 pass on prod) reads as off, and so does a
  node whose flags are not loaded. The flag beats the DB row everywhere.
- **The DB row** `index_rebuild` is ignored on prod and staging, but 0.124.0 and
  older read only it. So the seal first sets it to `dry_run`
  (`Overrides.pin_for_rollback/2`): a rollback before the seal finds no 2x
  budget and spends nothing, one after it reads `dry_run` and stops the pass.
  Raising the floor first (`qdrant-keyword-vector-drop.md`, step 4) blocks both.
- **No flag raises a budget.** A pass halted at its budget resumes only
  through `set_budget/1`, which prod has no route to. A new dry run does not
  help: its budget is still sealed (`sealed?/0`), so none is queued and the seal
  neither raises it nor clears the halt. The pass then stays where it is, which
  is safe (both versions are searchable; leave `chunk_2x` on), until a release
  adds a route. So read `estimate_usd` and `skipped` before `on`.
- **An index pass** cuts at the target version and stamps what it cut. **A
  reader of stored points** (search text, keyword feed, resparse, key
  rotation) cuts at the note's own `chunker_version`. Give a new caller of
  `Markdown.parse/3` the right one: the wrong sizes match no stored row.
- **A budget halt** drops the target to 5, but a note already at 6 stays at
  6 when edited, so the resumed pass does not pay for it twice.
- **An edit during the pass** of a note still at 5 re-cuts all of it at 6, so
  the owner's embed bucket is charged for the whole note, not the edit.
- **How big a stored chunk can be** also comes from the note's stamp
  (`Markdown.max_chunk/1`: the search window, the recap token estimate), never
  from the flag, which a rollback turns off while v6 notes remain.
- **Rollback:** before the pass, anything goes. During or after it: turn
  `index_rebuild` off, **leave `chunk_2x` on**, and stay on a release that has
  chunker 6 (`priv/release_floor`); notes at 6 then stay at 6 when edited.
  With `chunk_2x` off they stay valid (`<`, not `!=`) and keep their text, but
  an edit re-cuts that note at v5 and pays for its resized chunks.
- `rebuild_tokens_per_minute` (default 150,000) is the pass's Voyage pace. The
  Grafana token-rate alert is set from the default: raise both together.

## Measuring disk

- **Staging per-point numbers do not predict prod.** Staging (SlowRaid
  Qdrant, collection `obsidian_notes`) carries ~12 KB of payload indexes per
  point vs ~1.9 KB in prod, and ~50 bytes per keyword (sparse) entry vs
  ~26.5 in prod. Measure a disk change on prod's own numbers.
- **`/collections/{c}/memory` overstates real disk.** Its total `disk_bytes`
  sums file sizes (prod: 6.03 GB) while the volume really used 4.9 GB
  (`/sys_metrics` kubelet `volume_stats`). For real disk percent use
  `Engram.Vector.Qdrant.read_pressure().disk`, the same reading the gate
  uses.
- **Prod result of the phrase-pair drop sweep (2026-10-30):** real disk
  53% -> 29% of 16 GiB, keyword data 6.19 -> 2.62 GB, collection file size
  9.78 -> 6.02 GB.

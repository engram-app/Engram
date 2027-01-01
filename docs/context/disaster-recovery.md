# Context Doc: Disaster Recovery & Backup Readiness

_Last verified: 2026-09-05 (live AWS + Qdrant Cloud read, baseline). Qdrant parts updated 2027-01-01 from TF and code; nothing there was drilled._

> **Why this exists:** "A backup that's never been restored isn't a backup." This is the baseline DR runbook for engram prod (AWS account `751667630925`, region `us-east-1`). One paragraph per failure scenario; it **links** to the existing rotation runbooks rather than restating them. Tracks issue #255.

## Prod topology (data stores)

| Store | Identity | Backup mechanism | Verified state (2026-09-05, live) |
|-------|----------|------------------|------------------------------|
| **RDS Postgres** | `engram-prod` (PG 18.3, db.t4g.small, 20 GB, single-AZ) | Daily automated snapshots + PITR, 7-day retention, window 08:00–09:00 UTC | ✅ retention = 7d; **restore drill PASSED — RTO 7m34s, PITR RPO ~4 min, schema byte-identical** |
| **S3 attachments** | `engram-saas-prod-attachments-751667630925` | Bucket versioning, noncurrent versions expire at 55 days | ✅ versioning **Enabled**; delete→restore proof **PASSED** (see below) |
| **Qdrant Cloud** | `engram-saas-prod-v3` (the only cluster; serves `QDRANT_URL`; mx1, 1 node, v1.19.2) | Cloud backups (volume snapshots), daily 15:00 UTC, 7-day retention | ✅ schedule in TF with `delete_backups_on_destroy = false` (engram-infra `main/envs/prod/qdrant.tf`, checked 2027-01-01); **restore not drilled**. Re-embed from Postgres is the fallback (see below) |

Single-AZ is intentional today (RPO/RTO accepted at current customer count; multi-AZ is the next step when traffic/SLO justify it — explicitly out of scope here).

## Verified backup posture

### RDS Postgres — automated snapshots + PITR ✅, restore drill PASSED

Automated snapshots ON, retention 7 days, backup window 08:00–09:00 UTC. Verified live 2026-09-05 via `aws rds describe-db-snapshots --snapshot-type automated`: one `available` snapshot per day for the full window.

**Drill run 2026-09-05 — measured actuals:**

| Metric | Measured | Method |
|---|---|---|
| **RTO (restore → `available`)** | **7 min 34 s** | `restore-db-instance-from-db-snapshot` at 08:37:59Z → status `available` at 08:45:33Z |
| **RPO (PITR)** | **≈ 4 min** | `LatestRestorableTime` 08:33:48Z read at 08:37:36Z |
| **RPO (snapshot only)** | ≤ 24 h | daily automated snapshot cadence |
| **Schema fidelity** | **byte-identical** | `pg_dump --schema-only` both sides, 2470 lines each, diff empty except pg_dump 18's per-invocation `\restrict`/`\unrestrict` nonce |

Restored `rds:engram-prod-2026-09-05-08-14` into `engram-prod-drill255` (db.t4g.small, same subnet group + SG, `--no-publicly-accessible`, `--backup-retention-period 0`), reached it through the SSM bastion, diffed, then deleted the instance with `--skip-final-snapshot --delete-automated-backups`. Total billable footprint: one db.t4g.small for ~20 min.

**7 min 34 s is the instance-ready number, not end-to-end DR.** Full recovery adds the `DATABASE_URL` cutover and an ECS service redeploy on top. Budget ~15 min end-to-end and re-measure if the DB ever grows past 20 GB — restore time scales with volume size.

**Verify row-count deltas before accepting a restore.** The 2026-09-05 drill's notes/vaults differed from live and reconciled exactly to a force-purge that ran after the snapshot. A restore that silently holds different rows than you expect is the failure mode the drill exists to catch.

**Gotchas hit while running it, worth knowing before the real thing:**

- `engram-infra-operator` cannot restore (`rds:RestoreDBInstanceFromDBSnapshot` → `AccessDenied`). A real recovery runs from `engram-breakglass`.
- The bastion has a boot-time 60-minute auto-poweroff (`bastion.tf` user_data) and it stopped once mid-drill. `sudo shutdown -c` after connecting, or expect to restart it and re-establish the tunnel.
- A dead SSM port-forward can leave the local port bound, so the *next* tunnel silently fails to bind and your `psql` keeps talking to the **previous** host. Confirm which database you are on with `select pg_postmaster_start_time();` before trusting any comparison — a freshly restored instance shows a start time minutes old.

### S3 attachments — versioning ✅, delete→restore proof PASSED

Proof run 2026-09-05 with the `engram-breakglass` identity: put, delete, confirm `NoSuchKey`, remove the delete marker, and the original came back md5-identical. The `engram-infra-operator` identity is control-plane only and gets `AccessDenied` on `s3:PutObject`; that separation is deliberate, do **not** broaden the operator policy.

**Recovery window is 55 days, not forever.** The bucket lifecycle rule `expire-noncurrent-versions` sets `NoncurrentDays: 55` (engram-infra `main/envs/prod/s3.tf`; 30 days of trash plus 55 stays under the 90 days the privacy policy promises), so a deleted or overwritten attachment is recoverable for 55 days after its blob goes and then gone permanently. No cross-region replication at launch.

#### The automatic restore, drilled on real S3 (2026-12-28, staging)

`Engram.Workers.ReconcileAttachmentBlobs` runs daily, and when a read through the server finds a live row whose object is gone. It copies the version the row is pinned to back over the delete markers, or the newest data version when the pinned one is no longer listed. The drill ran in the staging release with the app's own storage credentials:

| Case | Result |
|---|---|
| Object overwritten, old version copied back by hand | same SHA-256, size, content type and SSE header |
| Object deleted twice (two stacked markers), then read | 410, the restore queued by that read, then the same SHA-256; the row is unchanged except `seq` and the pinned version |
| Old version gone (only a marker left) | the worker returns `:ok` and logs `attachment blob unrecoverable`; row untouched, reads answer 410 `blob_missing` |
| Copy of a version the key does not have | `NoSuchVersion`, current object untouched |

**What the drill found (#2381):** the restored row stayed pinned (`storage_version_id`) to the old version. Direct downloads are signed for the pinned version, so they would have started failing once the bucket expired it, with a healthy object in place. The worker now pins the row to the new version, and a file whose read-back check was still waiting gets a new check of that version. If the node dies between the copy and the pin, the old pin stays, and the next run queues a recheck (#3453, below).

**Rechecks (#3453).** Each run also looks for live files whose object is present but whose row is behind it: pinned to a version that is not the current one, or given up as `s3_missing` (410) before the object came back. It queues one `VerifyAttachment` job per file, at most 100 per vault and run, which reads the current version back and pins the row to it only when the bytes are the row's own. Until then the row stays as it is. Finding them costs no S3 request; a recheck costs one GET per segment plus one.

**Not automatic:** an object overwritten in place has a current version, so the worker never replaces it. The recheck reads it, leaves the pin alone and logs `current attachment version does not hold its row's bytes` each time it does. That is once per run: the daily one, and one a read of a missing blob starts (at most every 10 minutes per vault). The app never overwrites a key (every write gets a new one); if something else did, restore by hand, below, before the pinned version expires. A direct download of a deleted blob queues nothing either, because the pinned old version still answers: only the daily run or a read through the server notices.

**Run the drill again** (about a minute; it writes one small file under `zz-validation/`, deletes it after, and refuses to start if any other live file in that vault has no object):

```bash
e2e/scripts/direct_s3_staging.sh -k test_g
```

The app cannot delete object versions, so the drill's old versions stay until the bucket's noncurrent window ends.

**Restore by hand**, through `bin/engram rpc`. On prod this is a data step: get a yes first.

```elixir
# One vault, the normal path. Safe to repeat.
Engram.Workers.ReconcileAttachmentBlobs.enqueue(user_id, vault_id)

# One key whose current object is wrong (not missing). Pick the version first:
# the row's `storage_version_id` if it is still listed, not simply the newest.
{:ok, versions, _next} = Engram.Storage.adapter().list_versions(key, [])
{:ok, version} = Engram.Storage.adapter().restore_version(key, version_id)
:ok = Engram.Attachments.pin_version(%{id: user_id}, vault_id, attachment_id, key, version)
```

### Qdrant Cloud: daily Cloud backups; re-embed is the fallback

Qdrant holds only the meaning vectors (`dense4_512`, 512 numbers at 4 bits). Keyword search is a separate service (kwsearch), so losing Qdrant costs search by meaning, not by words.

Read 2027-01-01 from engram-infra `origin/main:main/envs/prod/qdrant.tf` (TF config, not a live API read):

- `engram_v3` is the only cluster (v1 and v2 are destroyed). Its `qdrant-cloud_accounts_backup_schedule`: `cron_expression = "0 15 * * *"` (daily 15:00 UTC), `retention_period = "168h"` (7 days; backups taken before the cut from 14 in December 2026 keep their 14).
- `delete_backups_on_destroy = false` on the cluster AND the schedule, so destroying either keeps the restore points.
- **A backup from before 2026-12-31 also holds the 16-bit vector** (before 2026-12-24 the keyword one too). After restoring one, leave the `dense4_*` and `keyword_*` flags as they are: they make the app read the 4-bit vector and kwsearch. One from before the 4-bit copy was verified needs `dense4_read: false` first (`qdrant-4bit-vectors.md`, "Why no vector is stale or missing").
- Cloud backups are CSI volume snapshots taken by the cloud layer, not the Qdrant snapshot API, so they use no cluster-local disk ([Qdrant docs: migration and recovery options](https://qdrant.tech/documentation/migration-recovery-options/)). RPO is up to 24 h.
- **No restore has been drilled.** Until one is, treat the RTO as unknown.

**Restore route (cluster lost or collection corrupted):**

1. Restore the newest good Cloud backup **into a NEW cluster**. A restore resets the package AND the Qdrant version to what the backup recorded, and the restore must stay on the same provider and region; restoring in place also takes the cluster down for the duration (see the comment on `engram` in `qdrant.tf`).
2. Re-point Terraform in an engram-infra PR: `QDRANT_URL` to the new cluster, and its API key in SOPS (`qdrant_api_key`) / SSM. Prod moves when that PR applies and ECS rolls.
3. Let the app reconcile: the boot reconcile re-applies strict mode, quotas and the layout, and `Engram.Workers.OrphanSweep` repairs what changed after the backup (enqueue it; the `force` override in the Postgres-restore paragraph below applies if a day-old backup trips its 10% abort). Writes between the backup and the loss are re-indexed only for notes the sweep flags.

If no backup is usable, fall back to the full rebuild below. That fallback is acceptable **only because vectors are derived data**: Postgres is ground truth for note content, and every vector is reconstructable by re-embedding. It is not acceptable to treat Qdrant as a store of record for anything.

**Do not wait on `mix engram.reindex` (#173) — it does not exist.** The recovery path below uses mechanisms that are already deployed.

## Qdrant rebuild procedure (total collection loss)

1. **Set the flag `dense4_create: true` first** (not set on prod today), before any memo clear, redeploy or task replacement: a new task makes the collection at boot and reads the flag at that moment. Without it the collection gets the 16-bit vector, 2,048 bytes a point, and with the other `dense4_*` flags on the 4-bit one is added and filled next to it. If the collection already came back without the flag, set it, delete the collection and go on with step 2.
   A new collection also gets an empty `keyword` vector; `keyword_sparse_write: false` keeps it empty, but while it exists `empty_point_skip` does nothing, so points without a vector are written again.
2. **Clear the per-node collection memo on every running node.** `Engram.Vector.Qdrant.ensure_collection/2` memoises "this collection is ready" in `:persistent_term`. After an out-of-band drop, a running node keeps skipping the create and every upsert fails against a collection that no longer exists. Either run `Engram.Vector.Qdrant.forget_collection_memo()` on each node or force a new deployment/task replacement. **Skipping this step makes the rebuild silently fail.** The collection and its payload indexes are then recreated automatically on the first index call.
3. **Have every note whose points are gone rebuilt:** run `OrphanSweep` with `force`, one run at a time, until the `total_count` of its `orphan_sweep probed chunk points` log lines adds up to the number of `chunk_points` rows. Do not wait for `missing: 0`: a row keeps naming its lost point until its note is embedded again.

   ```elixir
   Oban.insert!(Engram.Workers.OrphanSweep.new(%{"force" => true}))
   ```

   It clears each note's reuse marks and `embed_hash` together (`Indexing.flag_notes_for_rebuild/2`). One run stops at about 50,000 missing points and the next goes on from there, so 1.55M points take some 31 runs (from the code, not drilled).

   **Do not null the hashes with SQL**, as this page used to say. `chunk_points` still names the lost points, so each pass would "reuse" points that do not exist, write nothing, and mark the note as indexed: search by meaning stays empty with no error. Nulling `dense_indexed_hash` also makes the rebuild count against users' embedding allowance.
4. **Wait, or kick.** `Engram.Workers.ReconcileEmbeddings` runs every 3 hours (`2 */3 * * *`) and queues the stale notes. `ReconcileEmbeddings.kick()` from a remote console starts a sweep now.
5. **When the embed queue has drained, walk the table once more** the same way (about 4 runs at 1.55M rows). `missing` should now be near 0. This also picks up rows that a daily 11:00 UTC sweep skipped past during the recovery.

**RTO for a full rebuild ≈ the embed queue's drain time.** Prod had about 370,000 notes in December 2026. At the only rate measured (500 notes in about 2 minutes, on 0.42.0) that is about 25 hours, plus Voyage 429 snoozes. Treat it as an order of magnitude: today's queue settings were not timed. Search works by words only for that window; note reads and writes are unaffected throughout. A full rebuild re-bills Voyage for the whole corpus; budget for it before starting. So try a backup first.

> Count **notes, not chunks or points**: `select count(*) from notes where kind = 'note' and deleted_at is null`.

**This whole procedure is for TOTAL collection loss only.** For partial divergence (the far likelier case, and what a Postgres restore produces) run the sweep without `force` (add it only if the sweep aborts on a high missing ratio and Qdrant is healthy), one run at a time, until the `total_count` of its `orphan_sweep probed chunk points` lines adds up to the number of `chunk_points` rows. One run reads at most 512,000 rows, so 1.55M take about 4. `Engram.Workers.OrphanSweep` reconciles both directions against Qdrant's real point ids on its 11:00 UTC daily tick and flags only the notes that actually lost their points (#1576). Enqueue it on demand instead of waiting.

## DR scenarios

Each is one paragraph and links out to the canonical runbook. Don't restate rotation procedures here — they drift.

**AWS region down (us-east-1).** Single-region today — there is no failover. Wait for AWS recovery; post status to the public status page (#252) and hold. Multi-region failover is deliberately out of scope until traffic/SLO justify it.

**RDS Postgres data loss / corruption.** Restore from automated snapshot, or point-in-time to any moment within the 7-day window (RPO ≈ 4 min), to a new instance; then cut the app over by repointing `DATABASE_URL`. Drilled 2026-09-05: **7 min 34 s to a usable instance, schema byte-identical** — actuals and the gotchas that cost time are in the RDS section above. Restore from `engram-breakglass`; the operator identity is not authorized.

**A Postgres restore is not finished until Qdrant is reconciled.** Restoring rolls back the note data *and* the `embed_hash`/`dense_indexed_hash` bookkeeping about what was sent to Qdrant, together — so they stay mutually consistent while Qdrant does not. Every note re-indexed between the restore point and the failure has vectors under ids that no longer exist, and still reads as freshly indexed. Left alone those notes are silently unsearchable forever; `ReconcileEmbeddings` never notices, because it only ever compares two Postgres columns.

Enqueue `Engram.Workers.OrphanSweep` immediately after the cutover rather than waiting for its 11:00 UTC tick (#1576). It reconciles both directions against Qdrant's real point ids: strays get deleted, and notes whose points are gone get their index hashes nulled so `ReconcileEmbeddings` rebuilds exactly those. **Do not blind-rebuild the whole corpus for this** — the sweep identifies the diverged set, so recovery is proportional to the damage window, not the whole note count. One run covers only part of the table: repeat it until the `total_count` lines add up to the number of `chunk_points` rows (about 4 runs at 1.55M).

```elixir
Oban.insert!(Engram.Workers.OrphanSweep.new(%{}))
```

**If the log says `orphan_sweep aborting: missing-point ratio implies a bad authority`, read it carefully — after a restore it is probably wrong.** The sweep refuses to act when more than 10% of chunks look stranded, because that shape normally means Qdrant is unreachable or repointed rather than that the data drifted. A restore is the one case where a large real divergence is expected: a PITR restore at a ~4 min RPO stays well under the threshold, but a **snapshot** restore rolls back up to 24 h of writes and can legitimately cross it. Confirm Qdrant is healthy and reachable first, then re-enqueue with the override:

```elixir
Oban.insert!(Engram.Workers.OrphanSweep.new(%{"force" => true}))
```

Without that flag, the sweep aborts every tick and the notes are never repaired — silently, since an aborted pass flags nothing and otherwise looks like a clean one.

**S3 attachment loss / accidental delete.** Versioning is on — remove the delete marker (or restore the prior version) for the affected key; proven above. Bulk loss: re-list versions and restore. Recoverable for 55 days only; no cross-region replication at launch.

**Qdrant Cloud cluster lost or account compromised.** Rotate the Qdrant API key (`engram-infra/docs/context/qdrant-prod-cluster.md`), then restore the newest good Cloud backup into a new cluster and re-point TF (the restore route above). Fall back to the full rebuild only when no backup is usable. Search is keyword-only (kwsearch) until the rebuild completes; reads and writes of note content are unaffected (Postgres is ground truth).

**Voyage AI key leaked.** Rotate via SOPS — see `engram-infra/docs/context/sops-pattern.md` (atomic env rotation). Embedding pauses until the new key propagates; existing vectors are unaffected.

**Paddle account suspended.** Service continues; billing/revenue paused; customer data unaffected (Paddle is Merchant of Record — revenue data lives in Paddle's dashboard, exportable there). No engram-side data action required.

**Key compromise.** Prod wraps DEKs with the AWS KMS CMK and has no master key; a suspected single-user DEK leak is the T3.7 per-user DEK rotation in `docs/context/encryption-operations.md`. On staging/self-host (Local provider), master-key compromise is the T3.5 rotation in the same doc. Note plaintext is never exposed by a re-wrap.

## Out of scope (current baseline)

Multi-region failover drills, cross-AZ HA testing, full simulation of non-RDS scenarios, and a Paddle data-export procedure are all deferred — see #255 for rationale. Drill RDS only; trust the existing rotation runbooks (linked above) for the rest.

**Re-drill when** the DB grows materially past 20 GB, the instance class changes, or multi-AZ is promoted — restore time scales with volume size and the recorded RTO stops being true.

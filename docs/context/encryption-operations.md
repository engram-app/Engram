# Context Doc: Encryption-at-Rest Operations

_Last verified: 2026-10-07_

Operator runbooks for encryption at rest. Encryption is unconditional: every note, vault, attachment and Qdrant payload is encrypted under a per-user DEK; there is no per-vault toggle. Path/folder/tags/name are HMAC blind indexes plus encrypted display values. The only plaintext frontmatter columns are the dates `notes.fm_timestamp`/`fm_created` (kept plain for range queries); frontmatter `type` is encrypted with a `type_hmac` blind index, `description`/`resource` are encrypted display-only. DEK rotation rewraps all three and re-derives `type_hmac`.

**Which key wraps the DEKs depends on the deploy.** Prod uses AWS KMS (`KEY_PROVIDER=aws_kms`) and sets no `ENCRYPTION_MASTER_KEY` (engram-infra `main/envs/prod/ecs_secrets.tf`). Staging and self-host use the Local provider with `ENCRYPTION_MASTER_KEY`. So the master-key rotation and backup sections apply to staging/self-host only; per-user DEK rotation (T3.7) applies everywhere. KMS traps: `aws-kms-provider-integration.md`.

---

## Envelope formats (format 0 / format 1, #1872)

Every encrypted column is `ct_with_tag` plus a `nonce` field, produced by
`Engram.Crypto.Envelope` over the Rust engine (`Engram.Native.envelope_seal/4`,
`envelope_open/4`; AES-256-GCM from the `ring` crate, see `native-nifs.md`
"Envelope engine" for why). The nonce field's length is the format tag:

| Format | Nonce field | AAD to AES-GCM | Body (before the 16-byte tag) |
|---|---|---|---|
| 0 | 12 bytes | the caller's AAD, unchanged | the plaintext (byte-identical to `:crypto` AES-256-GCM) |
| 1 | `<<1, nonce::12>>` (13 bytes) | caller AAD `<>` `"\|f1"` | `<<codec, payload>>`, codec 0 = raw, 1 = zstd (level 3, checksum + content size on) |

- The `"|f1"` AAD suffix binds the format: a format-1 body cannot be replayed as
  format 0 (or the reverse) because the tag will not verify.
- Policy columns are written in format 1 (R2, #1872 PR 3): `config :engram,
  :envelope_compression` is `true` in `config/config.exs` for every env. Kill switch
  with no release: set `ENVELOPE_COMPRESSION=false` and restart (read in
  `config/runtime.exs`); new writes return to format 0. Reading both formats always works.
- Cluster guard (`Engram.Crypto.CompressionGate`): a node writes format 1 only
  while every cluster node can read it. Each node advertises
  `Envelope.max_read_format/0` (1 from R2; a pre-R1 node lacks it and counts as
  0). The gate allows compression only when `Cluster.Readiness.rooms_reachable?/1`
  sees every expected member connected (every `DNS_CLUSTER_QUERY` A record but
  its own; a single node with no role and no query is just itself) AND every
  connected peer answers `>= 1` over `:erpc`. DNS failure, a missing member, an
  erpc error and the boot window before the first evaluation all fail closed
  (format 0). The verdict is cached in `:persistent_term` (one lookup per
  encrypt), re-evaluated on `:nodeup`/`:nodedown` and every 30 s, and each
  change logs once (`envelope compression blocked`/`allowed`, with the reason)
  and emits `[:engram, :envelope, :compression_gate]` (the first evaluation
  after boot logs `:info` even when blocked, since a clustered boot has no
  peers yet; a block after the gate was once allowed is `:warning`).
  PromEx exports the verdict as `engram_prom_ex_crypto_compression_gate_allowed`
  (untagged gauge, 1 allowed / 0 blocked) and the reason as
  `engram_prom_ex_crypto_compression_gate_reason{reason}` (one-hot over the five
  reasons, so the series at 1 is current; a stale reason reads 0). Alert when
  `max(engram_prom_ex_crypto_compression_gate_allowed) == 0` for over an hour:
  compression is off on every node, and while it is, `EnvelopeFormat` is
  disabled and its stuck clock held, so the stuck-migration alert never fires.
  The alert rule lives in engram-infra (separate change).
  Deploy blips (Cloud Map still listing a stopped task) block the gate and
  cancel in-flight `ReencodeEnvelopes` chains as `:compression_off`; the next
  hourly `EnvelopeFormat` pass re-enqueues them, so expect a delay of up to
  ~1 h, no lost work. `Envelope.compression_on?/0`
  (kill switch AND gate) is the one decision behind the write path, the
  `EnvelopeFormat` migration's `enabled?/0` and the `ReencodeEnvelopes` cancel.
- Empty plaintext is always format 0, so `has_content?/1` in revisions
  (`byte_size(ct) > tag_bytes()`) keeps its meaning.
- Anything that packs the nonce at a fixed offset stays format 0 forever
  (`KeyProvider.Local`'s wrap blob `<<version, alg, nonce::12, ct>>`); their AADs
  are not in the policy.
- Decode streams the zstd frame and never trusts the declared size, so a frame
  whose header lies about its size cannot force a huge allocation. A genuine
  high-ratio frame still allocates its true decompressed size (a few KB of
  ciphertext can be tens of MB of plaintext). A frame that needs zstd's own
  window buffer is refused if that window passes 8 MB (2^23; zstd's default is
  128 MB, level 3 writes at most 2^21).
- Scheduling: seal and open run on the calling scheduler up to 16 KB of
  input and dirty above it. A zstd body inflates inline only if its frame
  declares at most 16 KB; a bigger one is rerun dirty (decompression work is
  not bounded by ciphertext size). Plaintexts under 64 bytes are sealed
  format 1 raw without trying zstd (it never saved bytes there).
- Anything that fails to authenticate, decode or parse returns `:error`; a key
  that is not 32 bytes raises `FunctionClauseError` from `Envelope`'s guard
  (unchanged).

Compression policy, keyed by the AAD prefix `table <> <<0>> <> column <> <<0>>`
(`Crypto.aad_prefix/2`), only when `:envelope_compression` is on:

| Mode | Columns |
|---|---|
| `:zstd` | `notes.content`, `notes.crdt_state`, `vault_index_states.state`, `vault_index_update_log.update`, `note_revisions.content` |
| `:auto` (64 KB sample, skip if it saves under 10%) | `attachments.content` |
| `:none` | everything else |

`crdt_update_log` rows reuse the `notes.crdt_state` AAD and so follow it.

**Releases.** R1 was #1872 PR 2 (the engine reads both formats, writes format
0 only); R2 is PR 3 (compression on, plus re-encoding existing rows).

- DEK rotation and rewrap decrypt and re-seal through the same engine and carry
  the format along (pinned by `EnvelopePolicyTest`).
- Size math under compression (done in R2). Format 1 stored bytes are not text
  size: raw costs plaintext + 1 + 16, zstd costs the compressed size + 1 + 16.
  `Envelope.tag_bytes/0` is documented accordingly, and
  `CrdtBloatSweep` now reports STORED bytes (`octet_length(col) - tag_bytes()`);
  gauge names are unchanged, descriptions say "stored". The `state/content`
  ratio is only like-for-like once both columns of a note share a format, i.e.
  after the backfill. The ratio floor (`CrdtBloat.min_content_bytes/0`, 100) now
  applies to stored bytes, so a highly compressible note under ~100 stored
  bytes leaves the measured cohort.
- `Revisions.has_content?/1` (`byte_size(ct) > tag_bytes()`) is unchanged and
  still right: empty plaintext is always format 0 (a 16-byte ct), a 1-char note
  is format 1 raw (18 bytes).
- Attachment quota and `max_file_bytes` use `size_bytes = byte_size(plaintext)`,
  never the stored size. Existing attachment blobs are not re-encoded (format 0
  and format 1 raw cost the same bytes).
- Revision blobs (`FinalizeRevision`) are no longer gzipped before encrypting;
  the revision-content AAD is in the policy so the envelope zstd-compresses
  them. No reader existed and prod recording was off, so no gzip blobs need
  reading (#1711's reader decrypts to plain text).
- Rolling deploy and skipped upgrades (guarded in code, see the cluster guard
  above). An R2 node joining a fleet that still has pre-R1 nodes writes format
  0 until the last of them is gone, then switches to format 1 on its own; the
  `EnvelopeFormat` migration stays disabled (no paging, the stuck clock is
  held) and starts once the cluster is uniform. A self-hoster going straight
  from a pre-R1 release to R2 needs no step: a single node is uniform at boot,
  and a multi-node setup waits for its last old node as above.
- Rollback: only to R1 (#1904, the PR 2 release) or later. A release older than
  R1 cannot read format-1 rows, so rolling back to one is UNSAFE (every
  compressed note body, CRDT state and index state fails to decrypt). On a
  rollback to R1, cancel the re-encode jobs it would strand (R1 has no
  `ReencodeEnvelopes` worker, so Oban would retry them as unknown workers):

  ```sql
  UPDATE oban_jobs SET state = 'cancelled', cancelled_at = now()
   WHERE worker = 'Engram.Workers.ReencodeEnvelopes'
     AND state IN ('available', 'scheduled', 'retryable');
  ```

  Without a release, set `ENVELOPE_COMPRESSION=false` and restart: new writes
  return to format 0 and the `EnvelopeFormat` data migration reports itself
  disabled (the runner skips it, no paging, and `ReencodeEnvelopes` jobs cancel
  themselves). Format-1 rows already written stay readable; nothing rewrites
  them back to format 0.

### Length side channel (accepted for now)

Compress-then-encrypt leaks size: the stored length depends on how well the
plaintext compresses. That matters only when an attacker can mix text they
choose with secret text in one compressed unit AND can observe stored sizes
(the CRIME/BREACH shape). Today it is low: vaults are single-user, no API
returns stored sizes, and ciphertext at rest is reachable only by the operator.
Revisit before shared or team notes, or any size-exposing surface. The format
byte already allows a no-compress mode per data class (`:none` in the policy
table), so closing it later is a policy change, not a format change.

### Dirty scheduler pressure

Seals above 16 KB, opens above 16 KB of ciphertext, and any zstd frame
declaring more than 16 KB of plaintext run on a dirty CPU scheduler. Prod runs
the app task at `task_cpu_units = 512` (`engram-infra/main/envs/prod/ecs.tf`,
both roles), `beam_schedulers = max(1, ceil(512 / 1024)) = 1`, and
`rel/env.sh.eex` turns that into `+S 1:1 +SDcpu 1:1`: ONE normal and ONE dirty
CPU scheduler per task. Large seals, large-decode opens and the other dirty
NIFs queue behind that one scheduler. On the worker that includes
`md_outline_nif`, which always runs dirty (every index job parses the note), so
the `EnvelopeFormat` re-encode window slows indexing; expect a longer embed
backlog drain while the migration runs. Watch the PromEx
`engram_prom_ex_nif_call_duration_microseconds_total` /
`engram_prom_ex_nif_call_total` pair (`[:engram, :nif, :call, :stop]`),
tagged `nif` and `dirty`, for `nif="envelope_seal"` / `"envelope_open"` with
`dirty="true"`; a rising average (rate of the sum over rate of the count)
there means dirty queueing, and the remedies are a
bigger task (which raises `+SDcpu`) or `ENVELOPE_COMPRESSION=false`. Inline
format-0 seals (up to 16 KB) and successful inline opens emit no per-call
event, so the envelope series hold format-1 seals (`dirty="false"` when small)
and every dirty call; the polled `engram_prom_ex_nif_envelope_calls` gauge counts all.

### Before the R2 deploy

1. The fleet need not be on R1 first (the cluster guard handles a mixed
   fleet), but the rollback target must be R1 or later, see above.
2. Known-undecryptable rows. One row in the work set that never decrypts keeps
   `envelope_format` open and pages from day 7 (the stuck-migration alert).
   Nothing in the schema marks such a row for these columns:
   `note_revisions.finalize_failed_at` covers revisions only (not re-encoded),
   and a failed AAD rebind (`aad rebind failed ... reason_label=note:legacy_decrypt_failed`
   in Loki) leaves the note body at `dek_version` 1, which the work set skips
   (its `crdt_state` is still in it, opened with the row AAD like DEK rotation
   does; note that `Crypto.decrypt_crdt_state/2` reads a `dek_version` 1
   note's state with the EMPTY AAD, so if the count below is non-zero, expect
   those states to show up as undecryptable). So check the logs: search Loki for
   `aad rebind failed` and, after the deploy, for
   `envelope re-encode: row does not decrypt` (table and row id in the
   metadata). Triage any hit in the first days, before the day-7 page.
   Count of note bodies the re-encode will skip (informational, per tenant as in
   the bytes query below): `SELECT count(*) FROM notes WHERE dek_version < 2;`

### After the R2 deploy (checklist)

1. Migration state: `SELECT * FROM data_migrations WHERE name = 'envelope_format';`
   Expect it to progress to done; `ReencodeEnvelopes` chains run in
   `crypto_backfill`. A stuck alert means a row that does not decrypt (warning
   log with table and row id).
2. Stored bytes before (take it BEFORE the deploy) and after the migration is
   done. Read-only, per tenant because the audit role is RLS-bound
   (`engram_audit_ro`, see `maintenance-db-role.md`):

```sql
BEGIN;
CREATE TEMP TABLE envelope_bytes (col text, n bigint, bytes bigint) ON COMMIT DROP;
DO $$
DECLARE u record;
BEGIN
  FOR u IN SELECT id FROM users LOOP
    PERFORM set_config('app.current_tenant', u.id::text, true);
    INSERT INTO envelope_bytes
      SELECT 'note_bodies.content_ct', count(content_ct), coalesce(sum(octet_length(content_ct)), 0) FROM note_bodies
      UNION ALL SELECT 'note_bodies.crdt_ct', count(crdt_ct), coalesce(sum(octet_length(crdt_ct)), 0) FROM note_bodies
      UNION ALL SELECT 'crdt_update_log.update_ciphertext', count(*), coalesce(sum(octet_length(update_ciphertext)), 0) FROM crdt_update_log
      UNION ALL SELECT 'vault_index_states.state_ciphertext', count(*), coalesce(sum(octet_length(state_ciphertext)), 0) FROM vault_index_states
      UNION ALL SELECT 'vault_index_update_log.update_ciphertext', count(*), coalesce(sum(octet_length(update_ciphertext)), 0) FROM vault_index_update_log;
  END LOOP;
END $$;
SELECT col, sum(n) AS rows, sum(bytes) AS stored_bytes, pg_size_pretty(sum(bytes)) AS pretty
  FROM envelope_bytes GROUP BY col ORDER BY col;
-- Cross-check the row counts (estimates; expect the same order of magnitude)
SELECT relname, n_live_tup FROM pg_stat_user_tables
  WHERE relname IN ('note_bodies', 'crdt_update_log', 'vault_index_states', 'vault_index_update_log');
COMMIT;
```

   `engram_audit_ro` can SELECT `users` (verified in prod 2026-10-07). If the audit role
   cannot create a temp table, run the `INSERT ... SELECT` per tenant from psql
   and sum client-side. The before/after ratio per column is the number the
   page-cache argument in #1872 needs. `pg_total_relation_size` of the same
   tables also moves, but only after autovacuum/`VACUUM FULL` (TOAST rewrites
   leave dead space), so compare `octet_length` sums, not table size.

---

## Tier-3 / T3.5, Master-key rotation runbook (Local provider: staging, self-host)

The master key (`ENCRYPTION_MASTER_KEY`) wraps every user's per-user DEK. Rotation is the operator action of swapping the master key without losing access to existing wrapped DEKs. T3.5 added:

- `Engram.Crypto.MasterRotation.rotate_user/2` — per-user rewrap (idempotent).
- `Engram.Crypto.MasterRotation.rotate_all/2` — cursor-driven streaming over the user fleet.
- `Engram.Crypto.MasterRotation.enqueue_all/2` — Oban-driven equivalent for production.
- `mix engram.rotate_master_key --target-version N` — Mix wrapper (dev / staging).
- `Engram.Crypto.BootCanary` — boot-time current-key-only verify; raises on mismatch.
- M4 fallback gate — `_PREVIOUS` consulted only for users still below `ENCRYPTION_MASTER_KEY_VERSION`.

> **Warning: a master key rotation can skip users (#3212).** `users.dek_version` also goes up when a user's own data key is rotated, and the run skips every user whose `dek_version` is already at the target or above. Their data key stays sealed under the old master key, and once that key is gone their notes can't be opened. Until #3212 is fixed:
>
> - **Pick a `<TARGET>` above the highest `dek_version` of any user**, not just the next number: `SELECT MAX(dek_version) FROM users WHERE encrypted_dek IS NOT NULL;` Use that same `<TARGET>` for `ENCRYPTION_MASTER_KEY_VERSION`.
> - **Keep the old master key until every user's data key opens with the new one.** `MIN(dek_version) >= TARGET` in step 3 shows that only if the target was above every user's version before the run. If it was not, a skipped user passes that check too.

### Pre-rotation checklist

1. **Backup the current master key** (see backup section below).
2. **Generate new key**: `openssl rand 32 | base64`.
3. **Confirm rotation infra is deployed**: target backend image must have T3.5 (commit ≥ PR #78, version ≥ 0.5.35).
4. **Confirm the canary table is provisioned**: `SELECT count(*) FROM system_canaries`. Should be `≥ 1` after a single boot of T3.5-or-later.

### Rotation procedure

1. **Set rotation env vars** on running app:

   ```
   ENCRYPTION_MASTER_KEY=<NEW>                   # the new key
   ENCRYPTION_MASTER_KEY_PREVIOUS=<OLD>           # the prior key
   ENCRYPTION_MASTER_KEY_VERSION=<TARGET>         # bump (e.g. 1 → 2)
   BOOT_CANARY_ENABLED=false                      # bypass guard for the window
   ```

   Restart the app. Without `BOOT_CANARY_ENABLED=false`, boot would FAIL because the latest canary row is wrapped under `<OLD>` and current is now `<NEW>` (and `BootCanary.verify!/0` calls `unwrap_dek_no_fallback/2`, which refuses to consult `_PREVIOUS`). The env override skips `BootCanaryGuard` entirely so the app comes up.

   For SaaS the rotation env lives in SOPS+TF; the canonical wiring is `engram-infra/main/envs/staging-fastraid/env.tf` + `engram-infra/secrets/staging-fastraid.enc.yaml`. Stack the rotation env onto the same engram-infra PR that bumps the image so one tf-apply destroys+creates with both new image AND rotation env. See `engram-infra/docs/context/sops-pattern.md` § "Master-key rotation flow (T3.5)" for the PR sequence.

   M4 gate behavior: with VERSION bumped to N, every user at `dek_version < N` is rotation-eligible; `_PREVIOUS` rescues their reads while rotation is in-flight.

   > **Footgun:** if you set `MASTER_KEY` + `MASTER_KEY_PREVIOUS` but forget to bump `MASTER_KEY_VERSION`, every existing user read will fail with `{:error, :invalid_wrapping}` and telemetry `[:engram, :crypto, :previous_fallback_hit]` will report `outcome: :gated_by_dek_version`. That is the M4 gate working correctly — it refuses to silently fall back for "rotated" users. Bump VERSION and reads recover immediately.

2. **Run rotation**:

   - Dev / staging: `mix engram.rotate_master_key --target-version <TARGET>`.
   - Production: `Engram.Crypto.MasterRotation.enqueue_all(<TARGET>)` via release rpc; jobs land on the `:crypto_backfill` queue (concurrency 1) and survive node restarts.

3. **Verify completion**:

   ```sql
   SELECT MIN(dek_version), MAX(dek_version), count(*)
   FROM users
   WHERE encrypted_dek IS NOT NULL;
   ```

   `MIN(dek_version) >= TARGET` means rotation is complete, provided `TARGET` was above every user's `dek_version` before the run (see the warning above). Otherwise skipped users pass it as well: keep the old key.

4. **Rotate the canary**:

   ```
   /app/bin/engram rpc 'Engram.Crypto.MasterRotation.rotate_canary()'
   ```

   Restart the app — boot canary will now succeed. The next step removes `BOOT_CANARY_ENABLED=false` so the guard re-engages.

5. **Drop `_PREVIOUS` + boot-canary override**:

   ```
   ENCRYPTION_MASTER_KEY=<NEW>
   ENCRYPTION_MASTER_KEY_VERSION=<TARGET>
   # ENCRYPTION_MASTER_KEY_PREVIOUS unset
   # BOOT_CANARY_ENABLED unset (or any value other than literal "false")
   ```

   For SaaS this is a separate engram-infra PR removing `BOOT_CANARY_ENABLED` and `ENCRYPTION_MASTER_KEY_PREVIOUS` from `env.tf` + SOPS file, **keeping `ENCRYPTION_MASTER_KEY_VERSION=<TARGET>` permanent** (default falls back to "1"; removing while users are stamped at higher versions causes M4 fallback inconsistency).

   Restart. Boot canary verifies under NEW master + canary row. Container booting healthy = victory; the boot canary would have crashed it if anything is wrong. M4 telemetry `[:engram, :crypto, :previous_fallback_hit]` should be zero — if not, some user's wrap was missed. Investigate before proceeding.

### Telemetry to watch

- `[:engram, :crypto, :rotate, :user]` — per-user `:ok | :skipped | :failed`. Failures should be zero or single-digit (deleted user mid-flight).
- `[:engram, :crypto, :previous_fallback_hit]` — every fallback consultation. After step 5, this should be flat zero.
- `[:engram, :crypto, :boot_canary]` — `:ok` on every successful boot. `:failed` is fail-loud.

### Rollback (the master key is wrong)

If you discover post-step-5 that the new key is wrong (lost, corrupted, mistyped):

1. Re-add `ENCRYPTION_MASTER_KEY_PREVIOUS=<NEW>` and set `ENCRYPTION_MASTER_KEY=<OLD>`.
2. Decrement `ENCRYPTION_MASTER_KEY_VERSION` to the value it held before the rotation.
3. Boot canary fails (canary now wrapped under wrong-from-its-perspective key) — disable boot_canary_enabled.
4. Run rotate-down by manually resetting `users.dek_version` to the prior target via SQL, then rotate forward to that target. Current rotate-down ergonomics are minimal.

---

## Tier-3 / T3.5.6, Master-key backup procedure (Local provider)

> Prod has no master key (KMS wraps its DEKs). This section covers the staging key and any self-host operator's own key.

### What to back up

The master key is **the** secret. Loss = total ciphertext loss for every user (no per-user DEK is recoverable without it).

Sources of truth:

- `ENCRYPTION_MASTER_KEY` (current).
- `ENCRYPTION_MASTER_KEY_PREVIOUS` (during rotation windows).

### Where to back up

**Tier-3 baseline (today):**

1. **Primary:** staging's key is in the SOPS-encrypted engram-infra secrets for `staging-fastraid`. Owner: open-claw.
2. **Secondary:** sealed printout in a physical safe at owner's residence. Owner: open-claw.
3. **Off-site copy:** encrypted, stored in 1Password personal vault. Owner: open-claw.

**Tier-3 follow-up (planned):**

- Add at least one independent backup with a non-owner trustee (legal next-of-kin or a designated co-signatory).
- Add a quarterly restore drill schedule.

### When to rotate

- **Mandatory:** after any suspicion of master-key exposure (logs, crash dumps, env-var leak in screenshots, etc.).
- **Mandatory:** before significant operator transitions (handing off ops to a new owner).
- **Optional / opportunistic:** every 12 months as a cleanliness drill.

### Restore drill (quarterly)

1. On a non-prod laptop, decrypt the off-site copy.
2. Boot a fresh copy of the latest engram image with `ENCRYPTION_MASTER_KEY=<RESTORED>` against a recent snapshot of the database that key protects, in a dev compose stack.
3. Confirm `Engram.Crypto.BootCanary.verify!()` passes — i.e., the restored key matches what's in `system_canaries`.
4. List a few notes via the API to confirm content decrypts.
5. Tear down the test stack. Drill complete.

If the drill fails, surface it as a P0 immediately; the off-site copy is suspect.

### Owners + drill schedule

| Role | Person | Responsibility |
|---|---|---|
| Primary owner | open-claw | Holds + rotates the master key, runs drills |
| Drill scheduler | open-claw (until backup owner exists) | Runs quarterly drill, escalates failures |
| Backup trustee | _[unassigned — to be appointed before saas paying-customers]_ | Emergency decryption authority |


## T3.7.4 — DEK leak incident response runbook

A per-user DEK leak is a Critical-severity event. Until T3.7 shipped (2026-05-08), the only honest answer was "the user's data is permanently compromised — every ciphertext row was readable to whoever held the leaked key." T3.7 replaces that with a working rotation procedure: a single command that re-encrypts every note, vault, attachment, and Qdrant payload owned by one user under a fresh DEK, while the user is read+write locked (HTTP 503 + `Retry-After: 60`).

The orchestrator chooses the new dek_version internally (`current + 1`). Operators do not specify a target version. Re-running rotates again to a fresh version — do not re-enqueue without need.

### Detection signals

- An operator observes a DEK plaintext value outside the backend (logs, crash dump, exfiltrated heap snapshot).
- Telemetry `[:engram, :crypto, :previous_fallback_hit]` with `status: :failed` for a single `user_id` (suggests the user's wrapped DEK was tampered — investigate before rotating).
- A successful unauthorized decrypt on Qdrant payloads from an external IP (storage-layer leak indicator).

### Rotation is off by default

Every way in (Mix task, rpc, Oban worker) refuses with `:rotation_disabled` and changes nothing unless the node runs with `DEK_ROTATION_ENABLED=true` (exactly `true`; `TRUE`, `1` or an empty value refuse). The Mix task exits 8 and the worker discards a job that runs while the switch is off.

A run that stops halfway no longer loses the new key: it is saved, sealed, on the user row before the first row changes, and the next run goes on under it (see "A run that stopped"). **Leave the switch off all the same until #3198 is closed.** What is still missing is listed there; version history, for one, is not converted, so a rotation leaves it unreadable. If a leaked key leaves no choice, take a database snapshot first and get the owner's yes.

**The switch also stops a resume.** Do not unset it, or deploy without it, while a rotation is unfinished: the user stays locked out until it is back on.

**Before switching on, cancel unfinished rotation jobs.** A job that is still waiting, or parked by a rebuild (`suspended`), was never refused and starts by itself once the switch is on. List them:

    SELECT id, state, args FROM oban_jobs
    WHERE worker = 'Engram.Workers.RotateUserDek'
      AND state NOT IN ('completed', 'discarded', 'cancelled');

If one has `"resume": true` in its args, a rotation has started: let it finish. If one is `executing`, let it finish too. Otherwise cancel them in a remote console, then run the query again and expect no rows:

    import Ecto.Query
    Oban.cancel_all_jobs(from j in Oban.Job, where: j.worker == "Engram.Workers.RotateUserDek")

Unset the variable again after the rotation, once "Verify completion" holds.

### Pre-rotation checks

1. Confirm no other rotation is in flight for this user:

       psql $DATABASE_URL -c "SELECT id, dek_rotation_locked_at FROM users WHERE id = :user_id;"

   If `dek_rotation_locked_at` is set, a rotation has started and is not finished. Do not clear the lock; see "A run that stopped".

2. Capture the rollback reference:

       psql $DATABASE_URL -c "SELECT id, dek_version, encrypted_dek FROM users WHERE id = :user_id;"

   Store `dek_version` for verification post-rotation.

3. Check that the attachment bucket has versioning on. If not, copy the user's v1 files (query under "A run that stopped") as well: a rotation replaces them in place, and the database snapshot does not hold them.

4. Import links of the user (valid up to 24 hours) stop working at the rotation. The user makes a new one afterwards.

5. Notify the user (if appropriate) that their account will be unavailable for ~60s. Reads + writes return 503 during the window.

### Rotation command

Local / staging (Mix task — operator gets exit code, blocks until done):

    mix engram.rotate_user_dek --user-id <ID>

Production (release rpc — synchronous, fits short rotations < 1 min). Prod is AWS ECS Fargate, so shell in via ECS Exec rather than `docker exec`:

    aws ecs execute-command --cluster <cluster> --task <task-id> \
      --container engram --interactive \
      --command "/app/bin/engram rpc 'Engram.Crypto.UserDekRotation.rotate_user(<ID>)'"

    # (Staging on FastRaid: docker exec engram /app/bin/engram rpc "...")

Production (Oban worker, for rotations too long for an rpc call). It works in slices of 5 minutes and survives a restart or a deploy:

    Engram.Workers.RotateUserDek.new(%{"user_id" => <ID>}) |> Oban.insert()

Worker uniqueness on `[:user_id]` collapses duplicate enqueues to the same job — safe to enqueue from multiple operator scripts without coordinating.

### Folder rows

`folders` (`Engram.Folders.Rows`) holds one encrypted segment name per folder (AAD `folders\0name\0<row id>`) plus `name_hmac` and `full_path_hmac` (equal to `notes.folder_hmac`). The rotation rewraps the names and recomputes both HMACs in one transaction per user (`sweep_folders/5`: the path HMAC needs the ancestors' plaintext, so it reads every folder of the user once). It runs BEFORE the notes sweep: rewriting a note's `folder_hmac` fires `notes_set_folder_ref`, which resolves the folder by the new `full_path_hmac`; folders left on the old hash would null every `folder_ref_id`. Not touched by the other sweeps, with reasons: master-key rotation and provider migration rewrap only `users.encrypted_dek`; `ReencodeEnvelopes` handles compressible columns only (folder names are not in its policy); `AadRebind` handles legacy rows (`dek_version` 1) and a folder row is never written legacy; the account export writes note content only; vault purge and account delete remove folder rows by the `vault_id` cascade (notes and attachments are deleted first, so the `ON DELETE SET NULL` lookups, served by the vault-leading indexes, find nothing).

### A run that stopped

The user stays locked, and nothing converted is lost. `users.encrypted_dek_pending` holds the new key, sealed, and `dek_rotation_progress` holds the position:

    BEGIN;
    SET LOCAL app.current_tenant = '<ID>';
    SELECT state, slice, cursor, heartbeat_at FROM dek_rotation_progress WHERE user_id = '<ID>';
    COMMIT;

- `heartbeat_at` under 10 minutes old: a run is live. Let it work.
- Older, or NULL: no run is live. A rotation started by the worker has a standby job, which takes over at most about 12 minutes after a kill. One started by the Mix task or rpc has none: the hourly `ReleaseRebuildHeld` job takes it over, or run the command again.
- To resume by hand, give the same command again. It uses the saved key and starts at the saved position; it does not make another key.

If each run stops at the same place, the cause is in the error log (category `:crypto`). Fix that and run again. **One cause has no way out yet:** a v1 attachment whose file is missing from storage, or a row that neither key opens, stops every run, and the user stays locked out. There is no step to accept the loss and go on (#3198). So check before you start that every v1 file of the user exists:

    BEGIN;
    SET LOCAL app.current_tenant = '<ID>';
    SELECT id, storage_key FROM attachments
     WHERE user_id = '<ID>' AND encryption_version = 1 AND storage_key IS NOT NULL;
    COMMIT;

 **Never clear `dek_rotation_locked_at` or `encrypted_dek_pending` by hand:** the second is the only copy of the key that opens the converted rows.

While a rotation is unfinished, `dek_rotation_locked_at` shows a date in the year 9999. That is on purpose: older releases take over a lock older than 10 minutes, and would replace the saved key.

An attachment in the v1 format is replaced in place in S3. The nonce of its new ciphertext is saved in `dek_rotation_progress.file_nonces` before the upload, so a stop between the upload and the row's update loses nothing.

One rare case is still open (#3198): a run whose upload hangs for over 10 minutes is taken over, and the late upload then replaces the file the second run wrote. The file no longer opens; only the bucket's earlier version brings it back.

### Expected duration

- 1k notes: ~10s
- 10k notes: ~60s
- 100k notes: not yet benchmarked. The user is locked out for the whole run on every route, so use a planned window.

### Telemetry to watch

- `[:engram, :crypto, :rotate, :dek]`, one event per rotation, status in metadata. A failed status means investigate immediately, except with `reason_label` `rotation_disabled`: that is a refusal by the switch, and nothing was changed.
- `[:engram, :crypto, :rotate, :dek, :row_failed]`, a row that failed to re-encrypt mid-sweep.

### Verify completion

    psql $DATABASE_URL -c "SELECT id, dek_version, dek_rotation_locked_at FROM users WHERE id = :user_id;"

Both must hold:

- `dek_version` advanced by exactly 1 from the pre-rotation snapshot.
- `dek_rotation_locked_at` is NULL.

If `dek_version` did not advance or `dek_rotation_locked_at` is still set, the rotation is not finished: see "A run that stopped".

### Keyword copies under the old key (security F5)

Rotation clears `keyword_version`, and the resparse rewrites every keyword doc under the new key. Where the kwsearch (Tantivy) keyword store is on, each rewrite replaces a doc whose point id is unchanged but whose terms differ; kwsearch records that re-key and, once no re-keyed upsert has arrived for 10 minutes (`REKEY_SETTLE_S`), force-merges the shard so the old-key docs leave the disk (`kwsearch_oldest_unpurged_delete_seconds` drops back). Old-key terms still live, for their own retention, in: `keyword_feed` rows (48 h at most), Postgres PITR and backups, and kwsearch EBS snapshots (30 days). A leaked key keeps decoding those copies until they expire; say so in the incident write-up.

### Retired chunk text copies under the old key

Until the contract release drops `chunk_points.display_ct`, rows indexed before 2026-12-03 can still hold a sealed copy of old big-note chunk text there. The rotation does not re-key it (Engram#3051) and nothing reads it, so after a rotation a leaked old key still opens it.

**Prod data step: needs Todd's typed yes before it runs, every time.** It erases data and has no undo. Once "Verify completion" holds, clear the copies:

    /app/bin/engram rpc 'id = "<ID>"; {:ok, r} = Engram.Repo.with_tenant(id, fn -> Engram.Repo.query!("UPDATE chunk_points SET display_ct = NULL WHERE user_id = $1 AND display_ct IS NOT NULL", [Ecto.UUID.dump!(id)], timeout: :infinity) end); IO.puts("cleared #{r.num_rows}")'

Run it from a shell inside the container (ECS Exec with `--command "/bin/sh"`). Inside the double-quoted `--command` form above, your local shell would expand `$1`. It prints the number of rows cleared; run it again and it must print `cleared 0`. A first run that prints 0 means the user had no such rows or the id is wrong: check the id. Not yet run on any environment (checked by reading the code only).

The update walks the partial index `chunk_points_with_display_index` (`user_id` first). It is safe on every release from 0.116.0 on (0.115.1 and older show the column as search text). Postgres PITR and backups keep the old copies until they expire, and so do dead tuples until vacuum. Delete this section with the column.

### Rollback

DEK rotation has NO clean rollback once `users.encrypted_dek` is flipped (final phase of the orchestrator). Before the flip, go forward: finish the rotation under the saved key. There is no way back to the old key short of a snapshot. Post-flip rollback: not supported. Restore from a database snapshot taken before the rotation if absolutely required.

The lock-during-rotation contract, `RotationLockCheck` plug for REST routes plus `RotationGate` checks in the channel gate (`EngramWeb.ChannelGate`), CRDT persistence and Oban writers (`BackfillCrdtHead`), blocks all per-user write paths during the rotation window. Reads are also gated to avoid the brief sweep-progress window where rotated rows would decrypt-fail under the still-cached old DEK. The post-flip risks are operator error in the rotation command itself (catastrophic but defended by pre-flight checks above) and any new writer that accesses the user's DEK without going through the gate.

### Half-state recovery (a rotation by an older release)

Releases before the saved key (#3198) kept the new key in memory. If such a run was cut off, the user is left with:

- `users.dek_rotation_locked_at` set and `users.encrypted_dek_pending` NULL.
- Rows, and stored files in the v1 format, under a key that is gone.

This release never takes such a lock over: `acquire/3` returns `{:error, :half_state_pending}` once the lock is 10 minutes old, the worker discards the job, the Mix task exits 5. **Do not clear the lock or `dek_version_pending` and do not run the rotation again:** that unlocks an account whose notes can't be read.

Recovery:

1. Leave the user locked, so nothing new is written.
2. List the half-rotated attachments, for the record:

       SELECT id, vault_id, storage_key, dek_version, dek_version_pending FROM attachments
        WHERE user_id = :user_id AND dek_version_pending IS NOT NULL;

3. Restore the user's data from the database snapshot taken before the rotation, the only way back. The lock and `dek_version_pending` come back as they were before it.
4. The rotation also overwrote stored files (attachments in the v1 format), not only the half-rotated ones. The restored rows need the versions from before the rotation: bring those back from S3 versioning.
5. Check that the user's notes and attachments open before telling them it is fixed.

Without a snapshot, what was already converted is lost: there is no way to recover the new key from a dead process.

---

## Content-hash MD5 to HMAC backfill (removed)

`content_hash` moved from MD5 to a per-user HMAC-SHA256 on 2026-05-06. The
one-time backfill (`Engram.ContentHash.Backfill`, `BackfillContentHashHmac`,
the `engram.content_hash_hmac` Mix task) was deleted after the 2026-10-06 prod
audit found zero legacy 32-char hashes. Read paths still treat a 32-char hash
as stale. A restore from a pre-2026-05-06 backup would need the backfill back
from git history (`git log --diff-filter=D -- lib/engram/content_hash/backfill.ex`).

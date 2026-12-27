# MCP direct-to-S3 uploads with worker sealing (design spec)

_2026-12-18. Spec only, no production code. Direction approved by Todd
2026-12-18. Builds on the direct-to-S3 protocol
(`docs/superpowers/specs/2026-12-09-direct-s3-attachments.md`, "the v2
spec") and format v3 (`docs/superpowers/specs/2026-12-16-attachments-v3-compression.md`,
"the v3 spec"); everything not restated here is unchanged from them. MCP
downloads (`get_attachment_download_target`) are a separate PR and out of
scope._

## 1. Goal and decision record

Goal: an MCP agent (or any credential the server route accepts) uploads a
large attachment straight to S3 instead of streaming it through the ALB and
a Fargate web task, and the stored result is an ordinary v3 row (zstd per
segment, AES-256-GCM, segment index) that every existing reader already
opens. The agent holds no DEK, so it cannot seal: it uploads plaintext into
a private staging bucket, and a background job seals it.

| # | Decision | Section |
|---|---|---|
| E1 | **Staged session**: start, presigned plaintext part PUTs into key `<user_id>/<upload_id>` of a **dedicated private staging bucket** (versioning off, 1-day lifecycle, no CORS; owner decision 2026-12-18), complete, then an Oban seal job streams one segment at a time, seals v3 with the existing core, writes the sealed object into the attachments bucket, commits the row through the existing direct commit, and deletes the staging object (permanent: the bucket is unversioned). | 3, 5, 10 |
| E2 | **Plaintext parts are exactly the v3 segments.** Part size is `PART_SIZE` (8 MiB), which is also the digest chunk, so part `n` is segment `n-1` and its SHA-256 is the digest's chunk hash. Every presigned part pins `Content-Length` and `x-amz-checksum-sha256`; at complete the server stores the per-part SHA-256 values S3 reports in ListParts on the `staged` session (sealed under the file key) and derives the file's plaintext digest from them. The agent never computes Engram's custom digest. | 4 |
| E3 | **No row until sealed; then the standard pending read-back.** Complete records the session as `staged`; the seal job commits the row pending (`verified = nil`) with the usual `VerifyAttachment` job on the v3 lane. While sealing, the path still serves its previous version (or 404 for a new file); between the seal commit and the verdict, reads get the existing `503 verify_pending` + `Retry-After: 5`. A newer write to the path while sealing wins (compare-and-set at the seal commit). | 6 |
| E4 | **One v3 lane, one budget.** Seal jobs run on queue `attachment_verify_v3` beside v3 verifies, so `VerifyLane` backpressure, the 20 GiB/hour per-user v3 budget, the queue limit and the memory table all cover them with no new knob. Quota counts plaintext `size_bytes`. Seal bytes are summed unweighted: a known launch limit (owner decision 2026-12-18), section 7. | 7 |
| E5 | **OVERRIDDEN 2026-12-24 by Todd: every size from 1 byte goes staged; the single-request route is only the fallback (section 8).** Originally: small files stay on the single-request route. Staged start refuses files up to `BodyLimits.max_bytes` (11,000,000 bytes); those keep the one raw `POST /api/attachments`. | 8 |
| E6 | **Fallbacks are the server routes.** Flag off, lane behind, budget spent, no staging bucket configured (self-host and local adapters: unchanged, they keep the server route), a live row that failed verify, or an agent sandbox that cannot reach the S3 host: the agent uses the existing parts protocol (`/api/attachment-uploads`), which stays forever. | 9 |
| E7 | **Rollback is a flag.** `mcp_staged_uploads` (default off). Sealed rows are plain v3; the v3 release floor already covers their readers. | 12 |

What this is not: end-to-end encryption (the server sees agent plaintext,
as it does on the server route today), and not a change to client-sealed
direct uploads, to the reader or to the sealed object format.

## 2. Facts this rests on

| # | Fact | Source |
|---|---|---|
| F1 | The direct routes run under `:require_session_allow_plugin`, and `Direct.advertised?/1` refuses OAuth grants (`scope` or `gid` claims), so an MCP token is 403 there. The server-route upload routes carry `private: %{token_surface: :mcp}`. | `router.ex:815-835`, `direct.ex:168-171`, `plugs/auth.ex:104-110` |
| F2 | Server route today: single raw `POST /api/attachments` up to `BodyLimits.max_bytes` = 11,000,000 bytes; above that the parts protocol (`Uploads`), server-sealed v2, at most 4 open sessions per user, 24 h idle expiry. Its complete reads the assembled object back from S3 to compute the digest (`Uploads` ~:570-583). | `body_limits.ex:22`, `uploads.ex:41`, `mcp/handlers.ex:744-800` |
| F3 | `Direct.start/4` already runs every policy gate per file (path, mime, executable blocklist by extension, `allow_mime` plan gate, plan size cap), `settle`, idempotent retry by `client_upload_id`, `admit_v3/1` (write flag and `VerifyLane.behind?/0`), `capacity/2` (open cap, quota net of the replaced row, the v3 hourly budget from `Uploads.open_sessions(user, v3_hour: true)`), `create_multipart/3` with `checksum: :sha256`, and one locked multi-row insert. | `direct.ex:224-800` |
| F4 | `Direct.complete/3` lists parts (bounded pages), checks each size against its signed length, runs the commit gates before assembly (quota, settle, `direct_refused_unverified`, identical-content adopt), assembles, then commits through `Uploads.commit/6`. `pending_attrs(%Upload{direct: true})` makes that commit pending with its verify job in the same transaction. | `direct.ex:1035-1227`, `uploads.ex:594-701` |
| F5 | The v2 plaintext digest is `SHA-256(u32 chunk_count \|\| SHA-256(chunk_1) \|\| ...)` over fixed 8 MiB chunks; `PART_SIZE = HASH_CHUNK = 8 MiB`; v3 segmentation is v2's (every segment 8 MiB but the last). | `segmented_cipher.ex:75-81`, v3 spec G2 and section 4 |
| F6 | `S3.list_parts` returns each part's `checksum_sha256` (custom parser, ExAws drops it); `sign_url/2` signs headers, so a signed `content-length` and `x-amz-checksum-sha256` pin a part. | `storage/s3.ex:261-280, 327-370` |
| F7 | v3 NIFs: `segment_seal_v3/5`, `segment_plan_v3/2`, `segment_index_seal/4`. `Packer::plan` is greedy and online: a part closes once it holds `PART_MIN = 5 MiB`, the last part takes the rest. | `native.ex:815-870`, `engram_core/src/segment/v3.rs:34-37, 375-395` |
| F8 | `VerifyLane` measures `available` jobs in `attachment_verify_v3`: oldest `scheduled_at` and summed `size_bytes` job arg; default limit 1 per node via `ATTACHMENT_VERIFY_V3_LIMIT`; on split fleets queues run only on `ENGRAM_NODE_ROLE=worker`. | `verify_lane.ex`, `config.exs:256`, `runtime.exs:1149-1215` |
| F9 | Infra, at engram-infra `origin/main` 12fadae5 (fetched 2026-12-18). Prod and staging attachments buckets share `modules/attachments_bucket`: versioning on, SSE-S3, public access blocked, lifecycle (abort incomplete MPU 7 d, noncurrent 90 d, expired delete markers, `exports/` 8 d), a bucket policy (deny non-TLS, deny `s3:signatureAge > 600000` on `*/*/objects/*`), bucket-wide CORS (web and Obsidian origins, GET/PUT/HEAD). Its `backend_policy_statements` output is attached to **both** the `engram-saas-prod` IAM user and the ECS task role, scoped to that bucket. The app signs with the **IAM user's static keys** (`STORAGE_ACCESS_KEY_ID` in the task secrets, preferred by `runtime.exs:155`); moving to the task role is engram-infra#65. The bucket comes from one env var, `STORAGE_BUCKET` (`ecs.tf:483`), read into the module-global `:storage_bucket` that every `Storage.S3` call uses. A Gateway VPC endpoint for S3 exists. | `modules/attachments_bucket/main.tf`, `main/envs/prod/{s3,ecs_iam,ecs_secrets,ecs,network}.tf`, `storage/s3.ex:12` |
| F10 | Staging (FastRaid) uses **real S3**: the `engram-saas` container has `STORAGE_BACKEND=s3`, `STORAGE_BUCKET=engram-staging-attachments-<account>` with the `engram-saas-staging` IAM user's static keys; that bucket and the user's policy live in `main/envs/staging/attachments_s3.tf` (same module). The self-host container uses MinIO. | `main/envs/staging-fastraid/env.tf:87-88, 222-223, 280-285` |
| F11 | `Storage.user_prefixes/1` lists every per-user root in the attachments bucket; account hard delete wipes those with `delete_prefix/1` (current versions only, no multipart abort) before the vault and user cascade. | `storage.ex:9-11, 298-340`, `storage/s3.ex:69-90`, `accounts/lifecycle.ex:203-205` |
| F12 | `AttachmentUploadExpiry` drops sessions idle 24 h (`updated_at`) through `Uploads.expire/1`, hourly, paged. | `workers/attachment_upload_expiry.ex` |
| F13 | `Uploads.drop/3` (abort, expire, terminal refusals) and `Uploads.adopt/4` remove or complete the session row **first**, then clean storage best-effort: an S3 failure is logged and nothing retries it. `abort_multipart_upload` returns an error for an MPU that no longer exists (NoSuchUpload). | `uploads.ex:709-735, 769-784, 894-907`, `storage/s3.ex:493-497` |
| F14 | `attachment_uploads.user_id` and `.vault_id` are `on_delete: :delete_all`; `storage_key` and `s3_upload_id` are `NOT NULL`. Vault purge (`CleanupVault`) collects every session's `storage_key` / `s3_upload_id` before its final transaction and aborts or deletes them post-commit, best-effort, in the module-global bucket; account delete has no session cleanup of its own. | `migrations/20261021220100_*`, `workers/cleanup_vault.ex:273-297, 369-376, 468-495` |
| F15 | `Direct`'s start replay compares the stored wrapped file key with the request's (`same_key?/3`); the v3 `sealed_len/2` clause matches any `format: 3` map, plan or not; `S3.upload_part/4` sends no checksum; `Engram.Jobs.unique/1` takes a key registered in its `@unique` map, not inline options, and the verify policy's states exclude `completed`. | `direct.ex:534-577, 917-924`, `storage/s3.ex:402-415`, `jobs.ex:222-269` |
| F16 | An attachment row's `seq` moves on non-content changes too: the verify verdict (`verify.ex:281`), folder moves (`location.ex:302`), touches and `bump_seqs` (`bulk_update.ex:27-56`, `attachments.ex:2564`). Every content write moves the row to a fresh `storage_key` (`attachments.ex:529`). | as cited |
| F17 | DEK rotation rewraps `wrapped_file_key`, `path_*` and `path_hmac` and sets `dek_version` on every session with `completed_at IS NULL`, by column-scoped `update_all`; `Uploads.commit/6` refuses a session whose `dek_version` is not the user's. | `crypto/user_dek_rotation.ex:979-1068`, `uploads.ex:594-602` |

## 3. Design overview

```
Agent                                 Phoenix (web)                    S3            Worker
 | POST /attachment-uploads/staged --> gates, budget, lane, quota,
 |   {path, size_bytes, mtime,         server file key (wrapped),
 |    part_sha256: [first batch]}      CreateMPU on <user>/<upload_id>
 |                                     in the staging bucket
 | <-- {upload_id, part_size, part_count, urls}
 | PUT parts (pinned length + sha256) -------------------------------> checks
 | POST .../part-urls {parts} -------> more URLs (same pins)
 | POST .../complete ----------------> ListParts: sizes, checksums -> part
 |                                     sums (sealed) + digest; identical?
 |                                     adopt; else CompleteMPU, session
 |                                     staged + SealAttachment job
 | <-- 202 {status: "sealing"}
 |                                     staging bucket: ranged GET 8 MiB <-- per segment: check
 |                                                                         part sum, digest,
 |                                                                         seal_v3
 |                                     attachments bucket: UploadPart    <- pack to parts
 |                                     attachments bucket: CompleteMPU   <- index, commit
 |                                                                         pending + verify
 |                                     staging bucket: DeleteObject      <- staging gone
 | GET /attachment-uploads/<id> -----> sealing | committed | superseded | failed
```

Reused, not duplicated (section 13 lists every module): `Direct` gates,
capacity, multipart, part signing, ListParts and complete gates;
`Uploads.commit/6` with `pending_attrs`; `Verify` and `VerifyAttachment`;
`VerifyLane`; `Format` readers; the v3 core (`seal_v3`, `Packer`,
`Index`); `AttachmentUploadExpiry`; `CleanupVault`'s session collection;
the `Storage.S3` adapter (one `bucket:` option, no second adapter).

## 4. Upload protocol (E2)

### Routes

New scope `/api/attachment-uploads/staged`, every route `private:
%{token_surface: :mcp}` and the same pipeline as the parts protocol (so an
MCP OAuth token, an API key and a first-party session all work; every
route is a write in `EngramWeb.ReadOnlyRoutes`, and `OAuthScopeEnforce`
requires write scope):

| Route | Body | Answer |
|---|---|---|
| `POST /staged` | `{path, size_bytes, mtime, mime_type?, client_upload_id?, part_sha256?: [b64]}` | `201 {upload_id, part_size, part_count, expires_at, urls: [{n, url}]}` |
| `POST /staged/:id/part-urls` | `{parts: [{n, sha256}]}` | `200 {urls}` |
| `POST /staged/:id/complete` | `{}` | `202 {status: "sealing", retry_after: 5}`, or `200 {attachment}` when identical bytes were already live |
| `GET /attachment-uploads/:id` (existing status route, extended) | | `{status: open \| sealing \| committed \| superseded \| failed, ...}` |
| `DELETE /attachment-uploads/:id` (existing, extended) | | aborts the staging MPU or deletes the staging object |

Internally a completed, not yet committed session is in state `staged`
(`server_seal`, `completed_at IS NULL`, no `superseded_at` or
`seal_error`); the status route reports it as `sealing`.

A repeated `complete` on a session already `staged` (a retry after a lost
202) answers its current status and does nothing else: no second
CompleteMultipartUpload (the staging MPU is gone) and no new job (the
verify-style unique policy does not cover `completed` jobs, F15).

One file per start call (agents upload one file at a time; the call runs
through `Direct.start/4` as a one-item batch, so all of F3 applies). The
existing status and abort routes dispatch on the session kind, so agents
learn no second resume vocabulary.

**Replay.** The server generates the file key, so `Direct`'s replay rule
(same wrapped key, F15) can never match a retried staged start. A staged
session is replayed when the same `client_upload_id` comes back with the
same path, size and part count and the session is `server_seal`; the
replay returns the existing session (and fresh URLs for the digests sent),
never a new key. Any other reuse is `upload_id_conflict`, as today.

### Parts

- `part_size = SegmentedCipher.part_size()` (8 MiB, one source of truth in
  `engram_core`). `part_count = ceil(size_bytes / part_size)`; part `n` is
  `min(part_size, size_bytes - (n-1) * part_size)` bytes. This is
  `Direct`'s existing v2 fixed-stride `sealed_len/2` without the 28-byte
  overhead, so it is one more clause there, not a new function. It must
  sit **before** the `%{format: 3, part_plan: plan}` clause, which would
  otherwise match a staged row (format 3, plan null, F15) and raise; the
  same ordering applies to `presigned/2` and `sealed_total/1`.
- Each URL signs `content-length` and `x-amz-checksum-sha256` (base64 of the
  part's SHA-256, which the agent sends). S3 refuses a short, long or
  altered part (403 for a length mismatch, 400 `BadDigest` for a checksum
  mismatch). URLs live 600 s (`@url_ttl_s`); an expired URL is re-requested,
  never extended. A re-PUT of part `n` replaces it.
- At most 32 part URLs (256 MiB) per start or part-urls call. The v2 bound
  of 64 MiB exists because a client holds sealed parts in memory; an agent
  reads plaintext from disk, so the bound is only about URL lifetime (32
  parts in 600 s needs about 0.5 MB/s).
- The staging MPU is created with `checksum: :sha256` (existing
  `create_multipart/3` with the staging bucket option, key
  `Storage.staging_key(user_id, upload_id)` = `<user_id>/<upload_id>`,
  where `upload_id` is the session id; UUID segments only).
- **Max session age 12 h** for staged sessions (part URLs refused after it,
  complete refused after it): the staging bucket's 1-day lifecycle rules
  (section 10) count from MPU initiation (parts) or object creation (the
  assembled object, never earlier than initiation) and round up to the next
  midnight UTC, so staging bytes live at least 24 h from start; 12 h leaves at least 12 h for complete and
  the seal job (lane wait is bounded by backpressure at 10 min, a deploy-cut
  job is rescued by Lifeline at 60 min). The expiry sweep drops a staged
  session that is still open at 12 h and one that is not committed 24 h
  after start (section 10), whatever its `updated_at`.
- **Max staged file: `Direct.v3_hourly_plaintext_bytes()` (20 GiB).** The
  hourly v3 budget in `capacity/2` is checked per file too, so a larger
  file can never be admitted; staged start refuses it up front with `409
  staged_unavailable/too_large` (also capped by the plan's max file size),
  and the tool output carries `staged_max_bytes`. A 20 GiB file needs about
  0.5 MB/s to finish in 12 h; slower agents and larger files use the parts
  protocol.

### The digest, without the agent computing it

At complete, `list_parts` (existing, bounded by `ceil(P / 1000)` pages)
gives every part's size and `checksum_sha256`. Because part `n` is digest
chunk `n`, the file's v2 plaintext digest is `SHA-256(u32 P || sum_1 ||
... || sum_P)`. One new pure function in `engram_core::segment`
(`digest_from_chunk_sums`, next to `Digest`, exposed through the NIF and
`SegmentedCipher`) computes it, with a golden test that it equals
`Digest` over the same bytes. Then:

- The CompleteMultipartUpload that follows sends each part's ETag and
  `ChecksumSHA256` exactly as ListParts reported them (existing
  `checksummed_complete`), so a part the agent re-PUTs between ListParts
  and CompleteMultipartUpload (its URL may still be live) fails the
  complete with `InvalidPart` instead of assembling bytes the digest does
  not describe. The staged complete must keep passing ListParts' values,
  never the agent's.
- `claimed_hash` (existing) turns it into the content hash, so the
  identical-content adopt in `before_assembly` works before any seal: an
  agent re-uploading the same file costs no seal and no stored version.
- The per-part SHA-256 values (P x 32 bytes, at most 2,560 parts = 80 KiB
  at the 20 GiB cap) are stored on the `staged` session as one column,
  `part_sums_ct`, **sealed under the file key** (`envelope::seal` format 0,
  AAD `"attachments\0staged-part-sums\0" || upload_id(16)`), not raw: raw
  unkeyed chunk hashes in Postgres would be a confirm-this-known-file
  oracle for anyone reading the table. The digest is not stored separately:
  it is `digest_from_chunk_sums` of the opened column, so there is one
  source of truth. Readers go through `Engram.Attachments.Seal`, which holds
  the file key; no other module opens it.
- The seal job checks each segment's SHA-256 against its part sum as it
  reads it (fail fast, before sealing that segment) and recomputes the
  whole digest from the plaintext it actually read (it feeds `Digest` per
  segment anyway); any mismatch is terminal `hash_mismatch` and commits
  nothing. S3's checksums make this unreachable unless S3 or our code is
  wrong; it is the brief's "plaintext digest checked against what the agent
  declared", where the declaration is the per-part checksums the agent
  signed.

## 5. The seal job (E1)

`Engram.Workers.SealAttachment`, queue `attachment_verify_v3`, unique on
`upload_id` (a new `SealAttachment` entry in `Engram.Jobs`' `@unique` map,
`fields: [:worker, :args]`, `keys: [:upload_id]`, states `available,
scheduled, executing, retryable`, no period, as the verify policy; `unique/1`
takes only a registered key, F15). Args `%{"upload_id" => id, "user_id" =>
uid, "vault_id" => vid, "size_bytes" => n}`: `upload_id` is the unique key
and the only one the logic needs while the row exists; `size_bytes` is what
`VerifyLane` sums (without it the lane is blind to seal backlog); `user_id`
gives the tenant and, with `upload_id`, the staging key
`<user_id>/<upload_id>` when the row has vanished (step 1). Nothing else, no
version ids (the staging bucket is unversioned). Timeout: `2 *
VerifyAttachment.timeout_ms(size_bytes)` (compress costs more than inflate;
the factor is one named constant, confirmed by the PR's bench; 14 min at
20 GiB, under Lifeline's 60 min, so a rescue never overlaps a live run on a
healthy node). The logic lives in a new `Engram.Attachments.Seal` (owner of
server-side v3 sealing); the worker is a thin shell.

Every session write the job makes is a column-scoped `update_all` on its
own columns (as `Uploads.mark_assembled/4` does), never a changeset built
from the struct loaded at step 1: a DEK rotation may rewrap
`wrapped_file_key`, `path_*`, `path_hmac` and `dek_version` on this row
while the job runs (F17), and writing the stale values back would leave the
session under a retired key.

Per run:

1. Load the session (PK, tenant-scoped; job uniqueness covers
   `executing`, and the commit's compare-and-set under the path lock makes a
   Lifeline-rescued duplicate commit at most once). `committed`,
   `superseded` or `failed`: only ensure the staging object is gone (step
   7), then done (idempotent after a crash between commit and delete).
   **Row gone** (expired, vault or account deleted): delete
   `<user_id>/<upload_id>` from the staging bucket (a missing key is a
   success), abort or delete any final MPU or object this run created (held
   in memory; a previous run's leftover is ciphertext the weekly orphan
   sweep finds), done. Rotation in progress on the session's DEK version:
   snooze (the rotation rewraps session rows, so the next run reads the new
   wrap). `assembled_at` already set (a previous run completed the final
   object and crashed before the commit): skip to step 6, no reseal.
2. Unwrap the file key; open `part_sums_ct`. If a previous run left an
   uncompleted final MPU id on the session, abort it (NoSuchUpload counts as
   done). CreateMultipartUpload in the attachments bucket on a fresh
   `Storage.object_key/3` with `checksum: :sha256`; record its key and id on
   the session (`sealed_key`, `sealed_upload_id`).
3. For segment `i` in `0..count-1`: ranged GET of `[i * 8 MiB, ...)` of the
   staging object (staging bucket; no pin needed: after the staging
   CompleteMultipartUpload no URL the app issued can write that key, and
   the per-part check plus the digest catch anything else); check its
   SHA-256 against part sum `i + 1`; `digest_update`; `segment_seal_v3(plain,
   file_key, upload_id, i, count)` (the codec choice, ratio cap and AAD are
   the core's, unchanged); append to the part buffer; ask the packer whether
   the part closes; if so `UploadPart` with its SHA-256 checksum and record
   `{last_seg, len}`. Drop the plaintext before the next segment. The
   ranged GETs reuse the bounded fetcher `Attachments.read_back_digest/3`
   already runs (bytes in flight capped, one ordered consumer), given a
   plaintext layout, the staging bucket option and a per-segment callback,
   instead of a second fetch loop. A final MPU created with `checksum:
   :sha256` rejects parts without one, and `S3.upload_part/4` sends none
   today (F15): the adapter gains a `checksum_sha256` option, and the
   complete passes each part's value. A NoSuchKey on the staging object
   ends the session `failed: staging_expired` (needs `s3:ListBucket` on the
   staging bucket, section 14, or S3 answers 403 instead of 404).
4. `digest_final` must equal `digest_from_chunk_sums(part_sums)`
   (section 4).
5. `segment_index_seal(sealed_lens, file_key, upload_id, size_bytes)`;
   `CompleteMultipartUpload` (checksummed complete, existing); write
   `part_plan`, `sealed_size`, `segment_index`, `sealed_version_id`,
   `assembled_at` on the session, guarded by `sealed_upload_id = <this
   run's>` so a duplicate run cannot overwrite another run's final object
   pointer.
6. Commit through `Direct`'s `commit/5` (so `Uploads.commit/6`,
   `pending_attrs`, the `VerifyAttachment` job on `Verify.queue_for/1` = the
   v3 lane, in one transaction), with the compare-and-set of section 6; the
   in-memory `Upload` passed to the commit carries `sealed_key` /
   `sealed_version_id` as its `storage_key` / `storage_version_id`, so the
   row points at the sealed object. The content hash is computed here under
   the user's **current** content-hash key from the digest (the one just
   recomputed, or on the `assembled_at` resume path, where nothing was
   recomputed, `digest_from_chunk_sums` of the stored part sums, which step
   4 already matched before `assembled_at` was written), so a key change
   since complete does not trip the stale-key rule. `{:error,
   :rotation_in_progress}` at the commit (a rotation started or finished
   during the seal; `Uploads.commit/6` refuses the step-1 `dek_version`)
   snoozes and retries **the commit only** on the next run (step 1's
   `assembled_at` branch reloads the rewrapped row); it never reseals or
   aborts the completed object.
7. `DeleteObject` of the staging object in the staging bucket (permanent:
   the bucket is unversioned; a missing key returns success, so retries are
   harmless), then set `staging_key = NULL` on the session (the pointer
   meaning "plaintext may still exist", section 10). Failure retries the job
   from step 1, which only deletes. A superseded or failed run also deletes
   its own final object or aborts its final MPU (ciphertext in the
   versioned attachments bucket; it stays as a noncurrent version for 90
   days, a storage cost accepted as for any overwritten attachment).

**Packing is the core's.** The worker must not reimplement `Packer::plan`
in Elixir (Rust-first rule). `Packer` gains a streaming form,
`Packer::closes(part_len_so_far, is_last) -> bool`, and `plan` is rewritten
on top of it; the existing golden vectors pin that `plan` is unchanged, and
a new test pins that streaming the same `sealed_lens` yields `plan`'s
parts. The NIF exposes it as a cheap inline call.

**Retries restart from segment 0.** Sealed nonces are random, so a partial
final MPU cannot be resumed without persisting every sealed length; the
job aborts it and starts over. Bounded by attempts (max 5, then terminal
`failed`, staging deleted; a last attempt cut by a crash or timeout leaves
the session to the 24 h uncommitted sweep, section 10). Per-part checkpoints are a follow-up only if
seal telemetry shows retries of large files.

**Memory per job (estimate, measured in the PR as an
`:erlang.memory(:binary)` delta under 64 MiB):** two plaintext segments
(16 MiB) + one sealed segment (8 MiB + 29) + the part buffer (at most
`PART_MAX`, about 13 MiB) + zstd level 3 compression state (a few MiB) =
**about 45 MiB**, inside the v3 spec's 48 MiB per lane slot. The lane
limit, not this module, bounds how many run per node.

**Read-back stays on.** The committed row goes through the normal v3
verify (full GET, open every segment, digest). That doubles read CPU per
staged upload, but it keeps the v3 spec's rule that no row is verified on
the strength of a new sealer alone, and makes the existing verify failure
counter (tagged by format) the canary for the server sealer. Dropping it
later (a born-verified commit after an in-memory open check) is a separate
decision with its own data.

## 6. Visibility, ordering and reads (E3)

- **Before the seal commit** there is no new row: path reads serve the
  previous version, or 404 for a new path; the changes feed and socket see
  nothing. For an overwrite this is better than the brief's "503 while
  sealing": the old bytes stay readable instead of answering 503 for the
  whole seal. It also keeps rename, delete, tombstone, restore and DEK
  rotation away from a half-built row (a v3 row without an index is
  refused by the changeset, v3 spec section 8, and stays refused).
- **Between the seal commit and the verdict**: the row is pending, and
  every read route answers the existing `503 {code: "verify_pending"}` with
  `Retry-After: 5` (`Attachments.servable/1`). No new client behaviour.
- **After the verdict**: verified rows broadcast as any direct row does.
- **The agent** gets `202 sealing` from complete and polls the status
  route, or moves on (writing a note that embeds the path is fine: the
  embed resolves once the row lands).
- **Ordering: the latest complete or write wins.** At complete, in one
  transaction **under the same per-path commit lock the seal commit
  takes**, the session records its base (the live row's `id` and
  `storage_key` at that path, or none; a tombstoned row counts as none)
  and marks older `staged` sessions on the same `(user_id, vault_id,
  path_hmac)` superseded (partial index on live staged sessions, so one
  indexed lookup). The base is **not** `seq`: `seq` also moves on the
  verify verdict, folder moves and touches (F16), so a `seq` base would
  supersede an agent's upload whenever the previous version's verify lands
  mid-seal (an agent writing the same file twice in a row hits exactly
  that) and drop the write the API accepted. `storage_key` moves on every
  content write and on nothing else (F16); a delete or a rename away
  changes what the path lookup returns. The seal commit, under that lock,
  claims its own session row with the existing `mark_completed` update,
  extended to `completed_at IS NULL AND superseded_at IS NULL AND
  seal_error IS NULL` (zero rows: lost, roll back); then it compares:
  identical bytes now live adopts (existing `identical_or_changed`);
  otherwise a live `{id, storage_key}` that differs from the base answers
  `superseded`, the sealed object is deleted (ciphertext, never referenced)
  and nothing is written. Without the shared
  lock, an older session's seal could commit between a newer complete's
  base read and its supersede, and the newer upload would then lose to its
  own predecessor. So a plugin edit or a later agent complete made while a
  seal runs is never overwritten by the slower seal.
- **Terminal sessions leave the counts.** A `superseded` or `failed`
  session keeps its row (the status route reports it, with
  `seal_error`) but is excluded from `open_sessions/2` (`open_rows` gains
  `superseded_at IS NULL AND seal_error IS NULL`), so it no longer holds one
  of the 4 slots or pending quota; the existing 24 h idle pass deletes it.
  It still counts in the hourly v3 budget, whose subquery reads every
  `format = 3` session started in the last hour whatever its state
  (`uploads.ex:228-240`), so superseding your own uploads does not refund
  budget. Its staging object is deleted **before** `staging_key` is
  cleared (section 10, storage first).
- **DELETE during sealing** (the abort route) sets `seal_error = aborted`
  (so the seal commit's claim fails), deletes the staging object, then
  clears `staging_key`; the running seal
  job fails at its next ranged GET or at the commit check and cleans up its
  final MPU (section 5 step 1).
- `direct_refused_unverified` (the live row failed verify) refuses staged
  start and complete exactly as for client-sealed uploads; the agent falls
  back to the parts protocol, which is the heal path.

## 7. Limits, budget, backpressure, quota (E4)

- **Admission** is `admit_v3/1` plus one more condition: the
  `mcp_staged_uploads` flag. So staged start also needs `attachments_v3`
  and `direct_attachments` on (turning off the v3 write flag stops server
  sealing too) and the lane not behind. Refusal is `409 {error:
  "staged_unavailable", reason: "disabled" | "busy" | "budget" | "too_large", use:
  "<parts protocol URL>"}`; internally it is the existing `{:format_unsupported,
  why}`, mapped by the staged controller to an answer an agent can act on.
  A small file (section 8) has its own queue: when its oldest waiting seal
  is over 120 s old, start answers `503 {error: "sealing_busy"}` with
  `Retry-After: 30`, opens nothing and names no other route.
- **Budget**: staged sessions are `format = 3` session rows, so the
  existing `sum(size_bytes) ... WHERE format = 3 AND inserted_at > now() -
  1 hour` term in `capacity/2` counts them, under the same lock. One
  20 GiB/hour budget per user across all clients.
- **Lane**: seal jobs share `attachment_verify_v3` with v3 verifies. One
  slot per node bounds all server-side v3 CPU and memory, and backpressure
  sees seal backlog through the same `size_bytes` sum. The cost: a large
  seal can delay a client's v3 verify; backpressure then routes new client
  files to v2 and new agent files to the parts protocol, which is the
  designed relief. A seal costs roughly twice a verify per byte but is
  summed at plaintext size, so one user's 20 GiB hour can hold a node's
  single slot for about 14 minutes (2 x `VerifyAttachment.timeout_ms`
  bound). **Known limit, accepted for launch (owner decision
  2026-12-18):** seal bytes are summed unweighted. Follow-up issue (filed
  with the backend PR): weight seal jobs in `VerifyLane`'s byte sum (for
  example 2x `size_bytes`, one named constant) once seal telemetry gives the
  real ratio. `VerifyLane`'s moduledoc and gauge labels say "verify and
  seal".
- **Open sessions**: staged sessions count toward the server route's cap
  of 4 open sessions per user (`Uploads` `@max_open_sessions`, the agent
  surface's existing number, one constant), not the 200 client-sealed cap.
  Staged rows are `direct: true` (for `pending_attrs`), so today's
  `open_query` would count them as direct: its server term becomes `not
  direct or server_seal` and its direct term `direct and not server_seal`.
  That bounds parked plaintext per user to 4 files (plus any terminal rows
  whose storage delete failed, each alerted), each also bounded by 20 GiB
  and the plan's max file size.
- **Quota** counts plaintext `size_bytes`: a staged session counts as
  pending bytes from start until it commits or ends (`open_sessions`
  treats it as open while `completed_at` is null, which stays null through
  sealing).
- **Constant time**: every lookup is by session PK or a small partial
  index. Supersede: `(user_id, vault_id, path_hmac) WHERE server_seal AND
  completed_at IS NULL AND superseded_at IS NULL AND seal_error IS NULL`
  (live staged sessions only). Plaintext pointer: `(inserted_at) WHERE
  staging_key IS NOT NULL` and `(user_id) WHERE staging_key IS NOT NULL`,
  over rows whose staging bytes may still exist (at most 4 open or sealing
  per user plus alerted cleanup failures; terminal rows leave it the moment
  their storage delete succeeds, so 24 h of kept terminal rows never
  inflate it). The expiry sweep pages its existing `updated_at` index plus
  one paged pass over the `inserted_at` pointer index; the staged-age gauge
  reads its minimum; `drop_staged/2` reads the `user_id` one. No query
  scans `attachments` or `attachment_uploads`.

## 8. Small files (E5)

> **Overridden 2026-12-24.** Staged uploads take any size from 1 byte
> (`staged_min_bytes` = 1) and the tool leads with them, so no agent upload
> crosses the web server. The single-request route stays as the fallback when
> staged is off or storage is unreachable, and for an empty file (no bytes to
> keep off the server; staged answers `400 use_single_request`). Files the
> single request would take have their own cap of 50 open sessions per user:
> a session stays open until it is sealed, so the cap of 4 would refuse a
> folder of small files. They are sealed on
> their own queue, `attachment_seal_small` (2 per worker node), which no larger
> file can enter, and the job reads the stored object back before it commits
> the row. So an overwrite shows the old file until the new one is proven, and
> never `verify_pending`; a file that does not read back ends `failed` and the
> old one stays. Larger files keep the lane and the verify job of sections 5
> and 7. The cost is that a small file is readable only after its seal job.
>
> Deploys: a worker on an older release does not run this queue, so uploads
> accepted by a new web node wait until the new worker is up. Once the oldest
> has waited 120 s, new small starts answer `503 sealing_busy` until the queue
> drains (section 7). After a rollback
> such jobs stay queued and the session expires (24 h); the path keeps its old
> file. The text below is the original reasoning.

Files of `size_bytes <= BodyLimits.max_bytes` (11,000,000) keep the single
raw `POST /api/attachments`; staged start refuses them with `400
{error: "use_single_request"}`. Why:

- Latency: one request, row live and verified on return, versus start, at
  least two PUTs, complete, an Oban hop to the seal, an Oban hop to the
  verify, each behind any lane wait. The file is readable seconds to
  minutes later instead of immediately.
- Cost saved is negligible below 11 MB: the ALB and web-task share of an
  11 MB body is tiny next to the 4 extra requests and two jobs.
- Compression saving on files that small is small in absolute bytes.
- One rule, enforced in one place, so the seal lane carries only files
  where it pays. The threshold is `BodyLimits.max_bytes` itself, not a new
  constant, so the two routes never leave a gap or overlap.

## 9. Fallbacks and compatibility (E6)

- **Old agents and scripts**: the single-request route and the parts
  protocol are unchanged and stay forever. They remain the fallback for
  every refusal in section 7, for self-host and for agents that cannot
  reach S3.
- **Self-host and local adapters: unchanged.** Staged uploads are offered
  only when `Direct.supported?/0` is true **and** a staging bucket is
  configured (`STORAGE_STAGING_BUCKET`, read once into
  `:storage_staging_bucket`; `Storage.staging_bucket/0` returns nil when
  unset). Self-host sets neither the variable nor the flag, so the tool
  never offers staged uploads, staged start answers
  `staged_unavailable/disabled`, and agents keep the server route. An
  operator who opts in later needs a second bucket with the section 10
  settings (self-host docs).
- **Agent sandboxes**: some MCP clients run code in sandboxes whose egress
  allows only listed hosts; a PUT to the S3 host may fail with a network
  error. The tool text says: on a network error to the storage host,
  `DELETE` the session and use the parts protocol. No server-side
  detection is possible.

### `get_attachment_upload_target` output

Additive only. When staged uploads are offered for this credential and
account (flag on, `Direct.supported?/0`, `multipart?/0`, staging bucket
configured), the prose gains a
**LARGE FILES (over max_body_bytes)** section before the parts protocol:

```
LARGE FILES (over <max_body_bytes> bytes), preferred: direct to storage.
  1. POST <base>/api/attachment-uploads/staged
     (json: path, size_bytes, mtime, optional mime_type, client_upload_id,
      part_sha256: base64 SHA-256 of each 8 MiB part, first parts only)
     -> 201 {upload_id, part_size, part_count, urls}
  2. PUT each url with exactly that part's bytes, headers
     content-length and x-amz-checksum-sha256 as signed (no auth header).
     More urls: POST .../staged/<upload_id>/part-urls {parts: [{n, sha256}]}.
     Per part: openssl dgst -sha256 -binary | base64
  3. POST .../staged/<upload_id>/complete -> 202 sealing (or 200 if identical).
     Poll GET <base>/api/attachment-uploads/<upload_id> until committed.
  409 staged_unavailable, or a network error reaching the storage host:
  DELETE the session and use the parts protocol below.
```

The structured output gains optional `staged_uploads_url`,
`staged_part_size`, `staged_min_bytes` (1 since 2026-12-24) and
`staged_max_bytes` (the hourly v3 budget, 20 GiB, or the plan's cap if
lower; larger files use the parts protocol); no
existing field changes or becomes required. The tool description gains one
clause ("direct-to-storage for large files when offered").

## 10. Security

**What is new: plaintext attachment bytes in S3.** The v3 spec's goal says
S3 only ever holds our ciphertext. Staged uploads are an owner-approved
exception (2026-12-18), kept in **their own private bucket** (owner
decision 2026-12-18) so nothing about the attachments bucket (versioning,
90-day noncurrent copies, bucket-wide CORS, backups) ever touches
plaintext. The server already sees agent plaintext on the server route
today; S3 seeing it is the new exposure.

**The staging bucket** (one per environment, section 14):

- Versioning **never enabled** (no `aws_s3_bucket_versioning` resource; an
  infra test asserts it). Every delete is permanent, so the app needs no
  version ids, no `DeleteObjectVersion` and no noncurrent rule.
- Lifecycle, whole bucket: expiration 1 day; abort incomplete multipart
  upload 1 day.
- **No CORS configuration.** Agents PUT with presigned URLs from scripts,
  `curl` or SDKs, not from web pages; CORS is enforced only by browsers
  (S3 evaluates it only for requests carrying an `Origin` header, and a
  non-browser client sends none and needs no preflight), so a non-browser
  presigned PUT works with no CORS rule. A browser page holding a part URL
  is refused, which is what we want; a browser-based agent falls back to
  the parts protocol (section 9).
- SSE-S3 default encryption; Block Public Access on all four settings.
- Bucket policy: deny any request without TLS (`aws:SecureTransport =
  false`); deny `s3:GetObject*` unless `aws:PrincipalArn` is one of the
  backend principals (one module variable: in prod the `engram-saas-prod`
  IAM user, which signs every app request today, F9, and the ECS task role
  for after engram-infra#65; in staging the `engram-saas-staging` user); a
  role-only list would make every seal 403 today. Deny `s3:GetObject*` with
  `s3:authType = REST-QUERY-STRING` (no presigned reads, even by a bug);
  deny every action with `s3:signatureAge > 600000` (part URLs live 600 s).
- IAM: the backend principals get one statement list (a module output,
  attached to the IAM user and the task role exactly as
  `backend_policy_statements` is today), scoped to **this bucket only**:
  `s3:ListBucket` on the bucket (so a missing key is 404, not 403, and the
  account-delete belt can list a prefix), and `s3:GetObject`,
  `s3:PutObject` (CreateMultipartUpload and UploadPart, which the part URLs
  are signed for), `s3:DeleteObject`, `s3:AbortMultipartUpload`,
  `s3:ListMultipartUploadParts` on `bucket/*`. Nothing else, and no grant
  on the staging bucket to any other principal.
- No replication or AWS Backup selection may include it (noted in the
  Terraform).

**Exposure window, plainly:**

| Case | Plaintext in S3 from | Until |
|---|---|---|
| Normal | first part PUT | seal job step 7, typically seconds to minutes after complete (lane wait at most about 10 min under backpressure, plus seal time, roughly 5 to 20 s per GB, estimate) |
| Superseded, adopted, failed or aborted session | first part PUT | the same request or job: complete-time adopt, abort and terminal paths delete the object (or abort the MPU) at once; a failed S3 call keeps `staging_key` set and the hourly sweep retries (storage first, below) |
| Abandoned before complete | first part PUT | the expiry sweep at 12 h session age (an hourly pass, so at most about 13 h) |
| Seal job never succeeds (bug, discarded job) | first part PUT | the expiry sweep drops any staged session not committed 24 h after start: at most about 25 h |
| App or sweep down, or rolled back to an image that does not know the staging bucket | first part PUT | lifecycle only: 1 day, rounded up to the next midnight UTC, so **at most about 48 h** from MPU initiation for parts, and from the assembled object's creation date for a completed one (AWS dates a multipart object at initiation as far as we know; if it were the completion time, add the 12 h session limit: about 60 h; not verified). The delete is permanent (unversioned). Plus AWS's removal lag (billing stops at expiry; AWS does not promise an exact removal time). |

Worst case: about 25 h while the app runs, about 48 h (60 h if the
creation-date assumption is wrong) when it does not; the designed path is
minutes. The 12 h and 24 h sweep limits stay: they cut the running-app
worst case from 48 h to 25 h, and 12 h guarantees the lifecycle rule (at
least 24 h from start) never deletes bytes a seal still needs. An alert on
staging bytes older than 2 h (section 11) makes the stuck case visible long
before either backstop.

**Storage first, then the row.** Today `Uploads.drop/3` and `adopt/4`
remove or complete the row before a best-effort storage cleanup whose
failure is only logged (F13). For ciphertext that leaks cost; for staged
plaintext it would leak the plaintext with no pointer left. Every staged
terminal path (abort, expire, adopt, supersede, failure, seal step 7)
therefore deletes the staging object or aborts the staging MPU **first**,
and only on success clears `staging_key` (and, where the path removes the
row, removes it); on failure the row stays with `staging_key` set (marked
terminal, out of the open counts), a counter alerts, and the hourly sweep
retries. "Already gone" is success: DeleteObject of a missing key returns
204, and NoSuchUpload from AbortMultipartUpload (F13) is mapped to `:ok`
for staging calls, so the retry loop always converges. A second delete of
a staging key is harmless: no committed row ever references the staging
bucket, so the "only the caller that removed the row touches storage" rule
of `drop/3` does not apply to staging keys.

**Vault and account delete.** One new `Uploads.drop_staged(user,
vault_or_all)`: for each session with `staging_key IS NOT NULL` (the
pointer index, a handful of rows), abort the staging MPU or delete the
staging object, storage first as above. Callers:

- `CleanupVault` calls it before `purge_remainder`'s final transaction, and
  its `upload_session_blobs` (F14) skips `server_seal` rows, whose
  `storage_key` / `s3_upload_id` name the staging bucket and would
  otherwise be aborted or deleted in the attachments bucket (a no-op that
  logs a NoSuchUpload warning and leaves the plaintext).
- Account delete (`Accounts.Lifecycle`, step 3, before the step 4
  cascade) calls it for all vaults, then runs one best-effort
  `delete_prefix("<user_id>/")` on the staging bucket as a belt.

Deletion never blocks on staging cleanup: if a storage call fails, the
vault or account delete proceeds, the failure counter alerts, and the
1-day lifecycle bounds the bytes to the outage row above. A seal job
running across the delete finds its row gone and deletes the staging key
from its args (section 5 step 1).

**Other controls:**

- Key `<user_id>/<upload_id>` in the staging bucket: UUID segments only, no
  names in keys, URLs or S3 access logs. The staging bucket is not in
  `Storage.user_prefixes/1` (that list is the attachments bucket's); its
  account-delete coverage is `drop_staged` plus the belt above.
- Write only through presigned UploadPart URLs pinned to one key, part
  number, MPU id, length and SHA-256, valid 600 s. The app never presigns a
  GET, HEAD or plain PUT on the staging bucket (unit test on `Seal` and
  `Direct`; the lint in `test/lint/` fails any `sign_url` call with the
  staging bucket option and a method other than an UploadPart PUT).
- SSE-S3 at rest. SSE-KMS adds a KMS call per request and raises the bar
  only against an AWS-side reader without KMS access; see open question 2.
- Part URLs reach the agent's context (and an LLM transcript); a leaked one
  can only re-upload the same bytes (pinned length and SHA-256) within
  600 s, and only from a non-browser client.
- Logs, telemetry and Sentry never carry part checksums, the digest, URLs
  or keys (capture tests, as for `sealed_lens` in the v3 spec).
- Tenancy: session lookups are tenant-scoped (RLS); a foreign `upload_id`
  is 404 with no URL.

**Length side channel (v3 spec D4).** D4's rationale said MCP agents write
only through the server route. With this spec their uploads are compressed
too. It is the same exposure D4 already accepted for client-sealed files,
not a new kind: agents do mix outside bytes (fetched web pages, tool
output, prompt-injected text) with vault content in the files they write,
exactly like the third-party plugins D4 names. What differs: the network
sees agent PUTs at plaintext size (parts are plaintext), so the on-path
observer gains nothing; the AWS-side observer sees the sealed object's
compressed size, but during staging it can read the plaintext itself, the
larger exposure this section already accepts. Sealed sizes are still never
served. D4 stands; its bullet is updated in the v3 spec when this lands.

## 11. Observability

- `[:engram, :attachments, :staged_seal]`: plaintext and sealed bytes,
  duration, result (`committed | superseded | adopted | hash_mismatch |
  staging_expired | failed`), by mime class only.
- Gauge: age of the oldest session with `staging_key IS NOT NULL` (the
  pointer index, so it means "plaintext may still be in S3": open, sealing
  and cleanup-failed sessions count, kept terminal rows whose bytes are gone
  do not), alert at 2 h. This is the plaintext-exposure alarm. A counter of
  staged storage-cleanup failures (rows kept for retry, and failures inside
  vault or account delete) alerts on any non-zero hour.
- Existing: v3 lane-wait gauge (20 min alert), verify failure counter by
  format (now also seeing server-sealed rows), `direct_start` counter with
  a `kind: staged` tag.

## 12. Rollout, flags, rollback (E7)

- **`mcp_staged_uploads`**: `ServiceConfig` boolean, `:db_fallback`, in
  `FlagKeysTest`, default off. Off: the tool does not offer staged uploads,
  staged start answers `staged_unavailable/disabled`, open staged sessions
  still complete and seal (no plaintext left waiting for the backstop).
  Staged uploads also need `STORAGE_STAGING_BUCKET` set (section 9); an
  image with the flag on and no bucket configured answers `disabled`.
- **Rollback** is the flags PR turning it off, shipped with its pre-built
  green revert PR. Sealed rows are plain v3 in the attachments bucket, so
  every release at or above the v3 `release_floor` reads and verifies them;
  the floor is unchanged.
- **Image rollback below this PR.** The older image knows neither staged
  sessions nor the staging bucket. Open staged sessions are orphaned: their
  seal jobs name an unknown worker and are discarded after retries. Their
  `storage_key` / `s3_upload_id` (NOT NULL columns, so they carry the
  staging key and MPU id) are acted on in the attachments bucket by the
  older code: its expiry sweep, abort and `CleanupVault` abort a
  nonexistent MPU (a logged NoSuchUpload) and delete a nonexistent key (a
  delete marker that the expired-marker rule removes). The key
  `<user_id>/<upload_id>` never matches a real attachment key
  (`<user_id>/<vault_id>/objects/<id>`, `storage.ex:265-268`) or another
  root, so nothing real is touched, and the orphan sweep of the
  attachments bucket never sees staging keys (round 1's unverified orphan
  sweep question is moot). The older image cannot reach the plaintext: the
  staging bucket's lifecycle removes it, at most about 48 h (section 10,
  outage row). Staged sessions keep `part_plan`, `segment_index` and
  `sealed_size` null until sealed, so an older `Direct.complete` or
  `part_urls` cannot commit or presign one (its ListParts on the
  attachments bucket answers NoSuchUpload, its v3 clauses raise on the null
  plan: an error, never a write). Old `VerifyLane` sums the discarded seal
  jobs' `size_bytes` while they retry, which can briefly route new client
  files to v2; harmless.
- **Order**: backend PR merged (flag off, no staging bucket configured) ->
  staging infra PR (staging bucket, policy, IAM, `STORAGE_STAGING_BUCKET` in
  `staging-fastraid/env.tf`) -> staging flag on -> staging matrix ->
  backend PR released to prod -> prod infra PR (bucket, policy, IAM, ECS
  env var; Todd's yes) -> prod flag PR (an infra PR that touches prod, so
  also Todd's yes). The staging bucket is its own module instantiated per
  environment, so the staging PR changes nothing in the prod plan.

### Staging matrix

Extend `e2e/headless/direct_attachments.ts` with an MCP-token client (an
OAuth grant from the existing MCP E2E fixture) and an API-key client.

| Case | Expected |
|---|---|
| MCP token on `/attachment-uploads/direct` | 403 (unchanged) |
| MCP token, 40 MB text file, staged | 202 sealing, then committed v3 row; `?raw=1` byte-identical; `sealed_size` well below 40 MB |
| 40 MB JPEG | committed v3, raw-sealed segments |
| 0 bytes staged | `400 use_single_request`; same file via `POST /attachments` works (any size from 1 byte since 2026-12-24) |
| Part PUT short, long, or wrong checksum | 403 / 400 from S3 |
| One part never PUT, then complete | `409 missing_parts: [n]`; PUT it, complete succeeds |
| Read during sealing (overwrite) | previous version served |
| Read after seal, before verdict | `503 verify_pending`, `Retry-After: 5` |
| Plugin writes the same path while sealing | plugin version live; staged session `superseded`; sealed object deleted |
| Overwrite of a row still pending verify; its verdict lands while the seal runs (fixture) | staged bytes live (a verdict moves `seq`, not `storage_key`); not `superseded` |
| Retried `complete` after the 202 | same status; one CompleteMultipartUpload, one seal job |
| Staged A completes, staged B to the same path completes before A's seal commits | B's bytes live; A `superseded` (B is the later complete) |
| Staged B completes and commits, then staged A (started earlier) completes | A's bytes live (A is the later complete) |
| A's seal commit races B's complete (fixture holds A at the commit) | exactly one of them live, always the later complete; never B superseded by A |
| Retried staged start with the same `client_upload_id` | same session returned, no `upload_id_conflict` |
| S3 delete fails on abort or expire (fixture) | session row kept, terminal, `staging_key` set, out of the cap; failure counter up; next sweep deletes staging, clears `staging_key`, then the row goes on the idle pass |
| Vault delete with an open and a sealing staged session | staging MPU aborted and staging object gone (staging bucket); no NoSuchUpload warning in the attachments bucket; seal job ends, no row, no staging object |
| Rotation started during a seal (fixture) | commit snoozes, then commits without a reseal |
| Staged start over 20 GiB | `409 staged_unavailable/too_large` |
| Same bytes as the live row | complete `200` with the row; no seal job; staging gone |
| Kill the worker mid-seal | job restarts from segment 0; final MPU of the cut run aborted; row commits once |
| Staging object deleted under a sealing session (fixture) | `failed: staging_expired`; no row |
| Hand-tampered staging object of equal length (fixture via admin path) | `hash_mismatch`; no row |
| Lane behind (`v3_backpressure_age` lowered) | staged start `409 staged_unavailable/busy`; parts protocol works |
| Small seals not drained (worker down, oldest waits over 120 s) | small staged start `503 sealing_busy` with `Retry-After`, no session; works again once drained |
| Budget spent | `409 staged_unavailable/budget` |
| Flag off mid-session | open session seals; next start refused |
| Self-host database adapter | tool shows no staged section; staged start `disabled` |
| Account hard delete with an open staged session | staging MPU aborted and no object left under `<user_id>/` in the staging bucket |
| After every case | no object and no multipart upload left in the staging bucket older than the case (ListObjectsV2 and ListMultipartUploads, run by the test with the CI principal, not the app's) |
| Staging bucket policy and config | presigned GET on a staging key: 403; unsigned GET: 403; non-TLS request: 403; 11-minute-old part URL: 403; the app's principal can still ranged-GET and ListParts a staging key; `GetBucketVersioning` reports never enabled; `GetBucketCors` reports none; a part PUT from `curl` with no `Origin` succeeds |
| Memory | seal of a 64-segment 32x file: binary delta under 64 MiB |

## 13. Module plan (DRY)

| Module | Change |
|---|---|
| `Engram.Attachments.Direct` | `start/4` gains a `seal: :server` mode (server-generated file key, no `sealed_lens`, staging bucket and key, staged cap, staged replay rule of section 4); `part_urls/4` fixed-stride clause without overhead, ordered before the v3 plan clauses, signing on the staging bucket; `complete/3` reads ListParts, seals the part sums into `part_sums_ct`, base capture and supersede under the path lock, enqueue seal instead of commit, idempotent on `staged`. Same gates, capacity, multipart, signing, ListParts code. |
| `Engram.Attachments.Seal` (new) | Owns server-side v3 sealing and the only code that opens `part_sums_ct`: the segment callback on the existing bounded fetcher (`read_back_digest`'s), per-part check, packing via the core, index, final MPU, commit hand-off, staging delete. Column-scoped session writes only (section 5). |
| `Engram.Workers.SealAttachment` (new) | Thin Oban shell on `attachment_verify_v3`; its unique policy registered in `Engram.Jobs`. |
| `Engram.Attachments.Uploads` | `mark_completed` claim extended with `superseded_at IS NULL AND seal_error IS NULL`; `commit/6` takes the `{id, storage_key}` base compare option; `drop/3`, `adopt/4`, `expire/1`, `status/3`, `abort/3` know staged sessions and clean staging **storage first** (row kept, `staging_key` set, on failure); new `drop_staged/2` (the one staging cleanup both delete paths call); `open_sessions/2` counts staged sessions under the server cap and skips terminal ones (the v3 budget subquery is unchanged and keeps counting them). |
| `Engram.Workers.CleanupVault` | Calls `Uploads.drop_staged/2` before the final transaction; `upload_session_blobs` skips `server_seal` rows. |
| `Engram.Accounts.Lifecycle` | Step 3 calls `Uploads.drop_staged/2` for all vaults, then a best-effort staging-bucket `delete_prefix("<user_id>/")`. |
| `Engram.Workers.AttachmentUploadExpiry` | Second paged pass on the `staging_key IS NOT NULL` `inserted_at` index: open at 12 h, uncommitted at 24 h, committed or terminal with bytes left (retry the delete). Kept terminal rows go on the existing 24 h idle pass. |
| `Engram.Attachments.Upload` | Changeset branch: `server_seal` sessions have format 3 and null plan, index and sealed size until sealed. |
| `Engram.Attachments.VerifyLane` | Docs and gauge labels only (seal jobs are already summed by queue). |
| `Engram.Storage` and `Storage.S3` | `staging_bucket/0` (`:storage_staging_bucket`, nil when unset), `staging_key/2` = `<user_id>/<upload_id>`, `staging_opts/0` = `[bucket: staging_bucket()]`. The S3 adapter's calls used on staging (`create_multipart`, `sign_url`, `list_parts`, `complete_multipart`, `abort_multipart_upload`, `get_range`, `delete`, `delete_prefix`) take an optional `bucket:` that defaults to today's `bucket/0`, so there is one adapter, not a second one; staging abort maps NoSuchUpload to `:ok`. `upload_part` gains a `checksum_sha256` option. No `delete_version`, no change to `@user_roots`. |
| `config/runtime.exs` | `STORAGE_STAGING_BUCKET` -> `:storage_staging_bucket`, beside `STORAGE_BUCKET`. |
| `engram_core::segment` | `digest_from_chunk_sums`, `Packer::closes` (with `plan` rebuilt on it). NIFs for both. |
| `Engram.MCP.Handlers` / `Tools` | Tool prose and optional output fields. |
| Router, `AttachmentStagedController` (new, thin) | Routes under `token_surface: :mcp`; maps refusals to agent-facing codes. |
| Migration (additive) | `attachment_uploads`: `server_seal boolean default false`, `staging_key` (nullable: set while staging bytes may exist, cleared after the storage delete succeeds), `sealed_key`, `sealed_upload_id`, `sealed_version_id`, `part_sums_ct`, `seal_base_id`, `seal_base_storage_key`, `sealing_at`, `superseded_at`, `seal_error`; partial indexes `(user_id, vault_id, path_hmac) WHERE server_seal AND completed_at IS NULL AND superseded_at IS NULL AND seal_error IS NULL`, `(inserted_at) WHERE staging_key IS NOT NULL`, `(user_id) WHERE staging_key IS NOT NULL`. The NOT NULL `storage_key` / `s3_upload_id` carry the staging key and MPU id (section 12 explains why that is harmless to older code); the commit points the attachment row at `sealed_key`. |

**Interface other specs may rely on** (unchanged by review unless noted):
staging key `<user_id>/<upload_id>` in the staging bucket
(`Storage.staging_bucket/0`, `Storage.staging_key/2`); session state
`staged` with per-part SHA-256 for 8 MiB parts (= v3 segments), held
sealed in `part_sums_ct` and opened only through `Engram.Attachments.Seal`
(review round 2: stored sealed, not as a raw column); seal entrypoint
`Engram.Workers.SealAttachment` on queue `attachment_verify_v3`, unique on
`upload_id`, args `%{"upload_id" => id}` plus `"user_id"`, `"vault_id"`
and `"size_bytes"` (review round 2: an enqueuer must pass all four;
`size_bytes` feeds `VerifyLane`); logic in `Engram.Attachments.Seal`; flag
`mcp_staged_uploads`.

Not duplicated: no second verify, reader, budget, lane, quota check,
packer, digest, storage adapter or staging cleanup; no second
upload-session table.

## 14. Infra needs (staging first; prod items each need Todd's yes)

A new module `modules/upload_staging_bucket` (inputs: bucket id and ARN,
backend principal ARNs; output: `backend_policy_statements`), so the
attachments bucket module is untouched and each environment instantiates
it on its own:

1. Bucket `engram-saas-prod-upload-staging-<account_id>` in
   `main/envs/prod/s3.tf` (no `prevent_destroy`: it only ever holds
   transient bytes; `force_destroy` true). Staging:
   `engram-staging-upload-staging-<account_id>` in
   `main/envs/staging/attachments_s3.tf`.
2. Module contents (section 10): versioning never enabled (asserted by a
   test), SSE-S3, Block Public Access (all four), lifecycle (expiration 1
   day, abort incomplete MPU 1 day, whole bucket), no CORS resource, bucket
   policy (deny non-TLS, deny `s3:GetObject*` outside the backend
   principals, deny presigned `s3:GetObject*`, deny `s3:signatureAge >
   600000`).
3. IAM: the module's `backend_policy_statements` (bucket-scoped
   `ListBucket`; `GetObject`, `PutObject`, `DeleteObject`,
   `AbortMultipartUpload`, `ListMultipartUploadParts` on `bucket/*`)
   attached in prod to the `engram-saas-prod` IAM user (the principal the
   app signs with today) **and** the ECS task role, as for the attachments
   bucket; in staging to the `engram-saas-staging` user.
   `tests/test_attachments_bucket_principals.sh` gains the staging-bucket
   statements on both prod principals. No change to the attachments
   bucket's policy, IAM, CORS or lifecycle.
4. App config: prod ECS task env `STORAGE_STAGING_BUCKET` (beside
   `STORAGE_BUCKET`, `ecs.tf:483`); staging `engram-saas` container env in
   `main/envs/staging-fastraid/env.tf` (beside `STORAGE_BUCKET`, F10). The
   self-host container (MinIO) gets nothing.
5. No new task, no KMS key, no CORS anywhere.

## 15. Cost

Per GB of agent upload (us-east-1 list prices, estimates, MCP upload
volume not measured):

| Item | New path | Today (parts protocol) |
|---|---|---|
| S3 PUT requests ($0.005 / 1000) | 128 staging parts + up to about 200 sealed parts + 4 MPU calls (ListParts is billed as a LIST, same price): about $0.0017 | 128 sealed parts + MPU calls: about $0.0007 |
| S3 GET requests ($0.0004 / 1000) | 128 seal reads + 128 verify reads: about $0.0001 | 128 complete read-back reads: about $0.00005 |
| S3 DELETE | free | none |
| Staging bucket | no charge for the bucket itself; requests and storage are in the rows above | none |
| Staging storage | minutes of 1 GB: under $0.0001 | none |
| Data transfer | agent to S3 free; S3 to worker free (Gateway endpoint, F9) | agent to ALB, web task to S3 (free via endpoint) |
| ALB | none | about 1 GB processed, one LCU-hour share per GB per hour (about $0.008) |
| Fargate | worker CPU about 5 to 20 s per GB (compress, seal, digest) plus verify about 10 s per GB, inside the existing lane slot: no new tasks | web task CPU for v2 seal and read-back, and a web connection held for the whole upload |
| Storage after | v3: text-like files several times smaller | v2: plaintext size + 28 bytes per segment |

Net dollars are roughly neutral (about $0.001 more in requests per GB,
less ALB, less storage for text). The real gains are operational: no long
uploads pinned to web tasks and ALB idle timeouts, and agent uploads
compressed like client ones.

## 16. Work breakdown (one initiative)

- **Backend PR** (`engram-app/Engram`): everything in section 13, flag
  off. TDD; failing tests first, among them: an MCP token can start, PUT
  and complete a staged upload (fails today: no route); the digest from
  part checksums equals `Digest` over the bytes (golden); `Packer::closes`
  streaming equals `plan` (golden); seal of a staged file opens through
  `Format.reader` byte-identical; a segment whose SHA-256 differs from its
  part sum ends `hash_mismatch` with no row; a newer write during sealing
  ends `superseded`; a verify verdict on the base row during sealing does
  **not** supersede (fails with a `seq` base); the staging object is
  deleted on every terminal path and `staging_key` cleared only after;
  staging NoSuchUpload counts as done; staged start refuses `size <=
  max_body_bytes`; staged sessions count toward the cap of 4 and the v3
  hourly budget, and a superseded one keeps counting in the budget; seal
  jobs land on `attachment_verify_v3` and count in `VerifyLane` bytes; the
  lint refuses a staging GET presign; every staging storage call carries
  the staging bucket option (no staging key ever reaches the attachments
  bucket); `CleanupVault` aborts a staged MPU in the staging bucket, not
  the attachments bucket (fails today); account delete aborts a staged
  MPU; memory delta under 64 MiB; a staged storage-delete failure keeps the
  row and the next sweep retries it (fails today: `drop/3` deletes the row
  first); the seal commit refuses a session superseded under the path
  lock; a retried staged start replays; a retried complete enqueues
  nothing; a crash after the final CompleteMultipartUpload commits without
  a reseal; a rotation finishing mid-seal leaves the session's rewrapped
  key in place and the commit succeeds on the next run.
- **Follow-up issue** (filed with the PR): weight seal bytes in
  `VerifyLane` (section 7 known limit).
- **Infra PR (staging)**: section 14 for staging, `STORAGE_STAGING_BUCKET`
  in `staging-fastraid/env.tf`; staging flag on.
- **Infra PR (prod)**: section 14 for prod, Todd's yes.
- **Flags PR (prod)** with its pre-built revert PR.

## 17. Open questions for Todd

1. Prod infra in section 14 (new private staging bucket with its 1-day
   lifecycle, policy and bucket-scoped IAM for the app's IAM user and task
   role; `STORAGE_STAGING_BUCKET` on the prod task). Default: yes, staging
   first.
2. Staged plaintext encrypted at rest with SSE-S3 (as `exports/`), not
   SSE-KMS. Default: SSE-S3.
3. Accept the plaintext exposure window of section 10: minutes normally,
   at most about 25 h while the app runs, about 48 h (60 h if AWS dates an
   assembled object at completion) when the app is down or rolled back,
   alerted at 2 h. Default: yes.

Settled 2026-12-18 by the spec owner: the dedicated unversioned staging
bucket (round 1's question 6) and accepting unweighted seal bytes in the
lane for launch with a follow-up (round 1's question 5). Round 1's
question 3 was withdrawn.

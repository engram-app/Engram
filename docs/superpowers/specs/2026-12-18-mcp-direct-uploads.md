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
a private staging area, and a background job seals it.

| # | Decision | Section |
|---|---|---|
| E1 | **Staged session**: start, presigned plaintext part PUTs into `staging/<user_id>/<uuid>`, complete, then an Oban seal job streams one segment at a time, seals v3 with the existing core, writes the sealed object, commits the row through the existing direct commit, and permanently deletes the staging object. | 3, 5 |
| E2 | **Plaintext parts are exactly the v3 segments.** Part size is `PART_SIZE` (8 MiB), which is also the digest chunk, so part `n` is segment `n-1` and its SHA-256 is the digest's chunk hash. Every presigned part pins `Content-Length` and `x-amz-checksum-sha256`; the server derives the file's plaintext digest from the checksums S3 reports in ListParts. The agent never computes Engram's custom digest. | 4 |
| E3 | **No row until sealed; then the standard pending read-back.** Complete records the session as `staged`; the seal job commits the row pending (`verified = nil`) with the usual `VerifyAttachment` job on the v3 lane. While sealing, the path still serves its previous version (or 404 for a new file); between the seal commit and the verdict, reads get the existing `503 verify_pending` + `Retry-After: 5`. A newer write to the path while sealing wins (compare-and-set at the seal commit). | 6 |
| E4 | **One v3 lane, one budget.** Seal jobs run on queue `attachment_verify_v3` beside v3 verifies, so `VerifyLane` backpressure, the 20 GiB/hour per-user v3 budget, the queue limit and the memory table all cover them with no new knob. Quota counts plaintext `size_bytes`. | 7 |
| E5 | **Small files stay on the single-request route.** Staged start refuses files up to `BodyLimits.max_bytes` (11,000,000 bytes); those keep the one raw `POST /api/attachments`. | 8 |
| E6 | **Fallbacks are the server routes.** Flag off, lane behind, budget spent, storage adapter without presign (self-host local/database), a live row that failed verify, or an agent sandbox that cannot reach the S3 host: the agent uses the existing parts protocol (`/api/attachment-uploads`), which stays forever. | 9 |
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
| F9 | Prod and staging attachments buckets share `modules/attachments_bucket` (engram-infra `origin/main` at 045b439d; the 91081ad1 checkout first cited here was stale): versioning on, SSE-S3, public access blocked; lifecycle abort incomplete MPU 7 d, noncurrent 90 d, expired delete markers removed, `exports/` (the one plaintext class) expires at 8 d with noncurrent 1 d; **a bucket policy already exists** (deny non-TLS on the whole bucket, deny `s3:signatureAge > 600000` on `*/*/objects/*`); **CORS is bucket-wide** (web and Obsidian origins plus `http://localhost`, GET/PUT/HEAD). The backend statements (`backend_policy_statements`, one list) are attached to **both** the `engram-saas-prod` IAM user and the ECS task role: Get/GetVersion/Put/Delete/AbortMultipartUpload on `bucket/*`, `ListMultipartUploadParts` on `*/*/objects/*` only, no `DeleteObjectVersion`. The app signs with the IAM user's static keys today (`STORAGE_ACCESS_KEY_ID` in the task secrets, preferred by `runtime.exs:155`); moving to the task role is engram-infra#65. A Gateway VPC endpoint for S3 exists. | `modules/attachments_bucket/main.tf`, `envs/prod/s3.tf`, `ecs_iam.tf:122-133`, `ecs_secrets.tf:236-248`, `network.tf:102` |
| F10 | `Storage.user_prefixes/1` lists every per-user storage root; account hard delete wipes only those, and a new per-user key class must add its root. The wipe is `delete_prefix/1`: ListObjects plus DeleteObjects of **current** versions only (a versioned bucket keeps each as a noncurrent version) and it never aborts in-progress multipart uploads. | `storage.ex:9-11, 298-340`, `storage/s3.ex:69-90`, `accounts/lifecycle.ex:205` |
| F11 | `AttachmentUploadExpiry` drops sessions idle 24 h (`updated_at`) through `Uploads.expire/1`, hourly, paged. | `workers/attachment_upload_expiry.ex` |
| F12 | `Uploads.drop/3` (abort, expire, terminal refusals) and `Uploads.adopt/4` remove or complete the session row **first**, then clean storage best-effort: an S3 failure is logged and nothing retries it. | `uploads.ex:709-735, 769-784, 894-907` |
| F13 | `attachment_uploads.user_id` and `.vault_id` are `on_delete: :delete_all`: a vault or account delete removes session rows with no storage cleanup. | `priv/repo/migrations/*create_attachment_uploads*` |
| F14 | `Direct`'s start replay compares the stored wrapped file key with the request's (`same_key?/3`); the v3 `sealed_len/2` clause matches any `format: 3` map, plan or not; `S3.upload_part/4` sends no checksum; `Engram.Jobs.unique/1` takes a key registered in its `@unique` map, not inline options. | `direct.ex:534-577, 917-924`, `storage/s3.ex:402-415`, `jobs.ex:253-269` |

## 3. Design overview

```
Agent                                 Phoenix (web)                    S3            Worker
 | POST /attachment-uploads/staged --> gates, budget, lane, quota,
 |   {path, size_bytes, mtime,         server file key (wrapped),
 |    part_sha256: [first batch]}      CreateMPU on staging/<user>/<uuid>
 | <-- {upload_id, part_size, part_count, urls}
 | PUT parts (pinned length + sha256) -------------------------------> checks
 | POST .../part-urls {parts} -------> more URLs (same pins)
 | POST .../complete ----------------> ListParts: sizes, checksums -> digest,
 |                                     identical? adopt; else CompleteMPU,
 |                                     session staged + SealAttachment job
 | <-- 202 {status: "sealing"}
 |                                                    ranged GET 8 MiB <-- per segment:
 |                                                                         digest, seal_v3,
 |                                                    UploadPart sealed -> pack to parts
 |                                                    CompleteMPU final <- index, commit
 |                                                                         pending + verify
 |                                                    DeleteObject(ver) <- staging gone
 | GET /attachment-uploads/<id> -----> sealing | committed | superseded | failed
```

Reused, not duplicated (section 13 lists every module): `Direct` gates,
capacity, multipart, part signing, ListParts and complete gates;
`Uploads.commit/6` with `pending_attrs`; `Verify` and `VerifyAttachment`;
`VerifyLane`; `Format` readers; the v3 core (`seal_v3`, `Packer`,
`Index`); `AttachmentUploadExpiry`; `Storage.user_prefixes/1`.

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

One file per start call (agents upload one file at a time; the call runs
through `Direct.start/4` as a one-item batch, so all of F3 applies). The
existing status and abort routes dispatch on the session kind, so agents
learn no second resume vocabulary.

**Replay.** The server generates the file key, so `Direct`'s replay rule
(same wrapped key, F14) can never match a retried staged start. A staged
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
  otherwise match a staged row (format 3, plan null, F14) and raise; the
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
  `create_multipart/3`, staging key instead of object key).
- **Max session age 12 h** for staged sessions (part URLs refused after it,
  complete refused after it): the 1-day lifecycle rule (section 10) counts
  from MPU initiation and rounds up to the next midnight UTC, so a staging
  object lives at least 24 h; 12 h leaves at least 12 h for complete and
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
- The digest is stored on the session **sealed under the file key**
  (`envelope::seal` format 0, AAD `"attachments\0staged-digest\0" ||
  upload_id(16)`), not raw: a raw unkeyed digest in Postgres would be a
  confirm-this-known-file oracle for anyone reading the table.
- The seal job recomputes the digest from the plaintext it actually reads
  (it feeds `Digest` per segment anyway) and must match; a mismatch is
  terminal `hash_mismatch` and commits nothing. S3's checksums make this
  unreachable unless S3 or our code is wrong; it is the brief's "plaintext
  digest checked against what the agent declared", where the declaration
  is the per-part checksums the agent signed.

## 5. The seal job (E1)

`Engram.Workers.SealAttachment`, queue `attachment_verify_v3`, unique on
`upload_id` (a new `SealAttachment` entry in `Engram.Jobs`' `@unique` map,
`fields: [:worker, :args]`, `keys: [:upload_id]`, every state including
`executing`, no period, as the verify policy; `unique/1` takes only a
registered key, F14), args `{upload_id, user_id, vault_id, size_bytes,
staging_key, staging_version_id}` (`size_bytes` is what `VerifyLane` sums;
the staging key is a UUID path, no name, and lets the job delete the
plaintext even when the session row has vanished, see step 1). Timeout: `2 *
VerifyAttachment.timeout_ms(size_bytes)` (compress costs more than inflate;
the factor is one named constant, confirmed by the PR's bench). The logic
lives in a new `Engram.Attachments.Seal` (owner of server-side v3 sealing);
the worker is a thin shell.

Per run:

1. Load the session (PK, tenant-scoped; job uniqueness covers
   `executing`, and the commit's `completed_at IS NULL` check under the
   path lock makes a Lifeline-rescued duplicate commit at most once).
   `committed`, `superseded` or
   `failed`: only ensure the staging object is deleted (from the job args),
   then done (idempotent after a crash between commit and delete). **Row
   gone** (aborted, expired, vault or account deleted, F13): delete the
   staging object by version from the args, abort any final MPU this run
   opened (held in memory), done. Rotation in progress on the session's
   DEK version: snooze (the rotation rewraps session rows, so the next run
   reads the new wrap). `assembled_at` already set (a previous run
   completed the final object and crashed before the commit): skip to
   step 6, no reseal.
2. Unwrap the file key. If a previous run left an uncompleted final MPU id
   on the session, abort it. CreateMultipartUpload on a fresh
   `Storage.object_key/3` with `checksum: :sha256`; record its key and id on
   the session (new columns `sealed_key`, `sealed_upload_id`; see the
   migration row of section 13 for why `storage_key` still names the
   staging object here).
3. For segment `i` in `0..count-1`: ranged GET of `[i * 8 MiB, ...)` of the
   staging object pinned to its version id (one GET ahead, so at most two
   plaintext segments are held); `digest_update`; `segment_seal_v3(plain,
   file_key, upload_id, i, count)` (the codec choice, ratio cap and AAD are
   the core's, unchanged); append to the part buffer; ask the packer whether
   the part closes; if so `UploadPart` with its SHA-256 checksum and record
   `{last_seg, len}`. Drop the plaintext before the next segment. The
   ranged GETs reuse the bounded fetcher `Attachments.read_back_digest/3`
   already runs (sealed bytes in flight capped, one ordered consumer),
   given a per-segment callback, instead of a second fetch loop. A final
   MPU created with `checksum: :sha256` rejects parts without one, and
   `S3.upload_part/4` sends none today (F14): the adapter gains a
   `checksum_sha256` option, and the complete passes each part's value.
4. `digest_final` must equal the sealed digest on the session (section 4).
5. `segment_index_seal(sealed_lens, file_key, upload_id, size_bytes)`;
   `CompleteMultipartUpload` (checksummed complete, existing); write
   `part_plan`, `sealed_size`, `segment_index`, `sealed_key`,
   `sealed_version_id`, `assembled_at` on the session.
6. Commit through `Direct`'s `commit/5` (so `Uploads.commit/6`,
   `pending_attrs`, the `VerifyAttachment` job on `Verify.queue_for/1` = the
   v3 lane, in one transaction), with the compare-and-set of section 6; the
   row takes `sealed_key` / `sealed_version_id` as its storage key and
   version. The content hash is computed here under the user's **current**
   content-hash key from the digest just recomputed, so a key change since
   complete does not trip the stale-key rule. `{:error,
   {:rotation_in_progress, _}}` at the commit (a rotation started during
   the seal; the in-memory file key is still right, only the session's
   wrap moved) snoozes and retries **the commit only** on the next run
   (step 1's `assembled_at` branch); it never reseals or aborts the
   completed object.
7. `DeleteObject` of the staging object **with its version id** (a
   permanent delete; without it the versioned bucket keeps a noncurrent
   plaintext copy). Failure retries the job from step 1, which only
   deletes. A superseded or failed run also deletes its own final object
   or aborts its final MPU (ciphertext; without `DeleteObjectVersion` on
   object keys it stays as a noncurrent version for 90 days, a storage
   cost accepted as for any overwritten attachment).

**Packing is the core's.** The worker must not reimplement `Packer::plan`
in Elixir (Rust-first rule). `Packer` gains a streaming form,
`Packer::closes(part_len_so_far, is_last) -> bool`, and `plan` is rewritten
on top of it; the existing golden vectors pin that `plan` is unchanged, and
a new test pins that streaming the same `sealed_lens` yields `plan`'s
parts. The NIF exposes it as a cheap inline call.

**Retries restart from segment 0.** Sealed nonces are random, so a partial
final MPU cannot be resumed without persisting every sealed length; the
job aborts it and starts over. Bounded by attempts (max 5, then terminal
`failed`, staging deleted). Per-part checkpoints are a follow-up only if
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
  takes**, the session records its base (the live row's `{id, seq}` at
  that path, or none) and marks older `staged` (completed, not committed)
  sessions on the same `(user_id, vault_id, path_hmac)` superseded (partial
  index on staged sessions, so one indexed lookup). The seal commit, under
  that lock, first locks its own session row and requires `superseded_at
  IS NULL AND completed_at IS NULL`; then it compares: identical bytes now
  live adopts (existing `identical_or_changed`); otherwise a live row that
  differs from the base answers `superseded`, the sealed object is deleted
  (ciphertext, never referenced) and nothing is written. Without the shared
  lock, an older session's seal could commit between a newer complete's
  base read and its supersede, and the newer upload would then lose to its
  own predecessor. So a plugin edit or a later agent complete made while a
  seal runs is never overwritten by the slower seal.
- **Terminal sessions leave the counts.** A `superseded` or `failed`
  session keeps its row (the status route reports it, with
  `seal_error`) but is excluded from `open_sessions/2` (`open_rows` gains
  `superseded_at IS NULL AND seal_error IS NULL`), so it no longer holds one
  of the 4 slots or pending quota; the expiry sweep deletes it 24 h later.
  Its staging object is deleted **before** the state is written (section
  10, storage first).
- **DELETE during sealing** (the abort route) marks the session failed
  (`seal_error = aborted`) and deletes the staging object; the running seal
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
  bound); weighting seal bytes in the lane sum is open question 5. `VerifyLane`'s moduledoc and gauge labels say "verify
  and seal".
- **Open sessions**: staged sessions count toward the server route's cap
  of 4 open sessions per user (`Uploads` `@max_open_sessions`, the agent
  surface's existing number, one constant), not the 200 client-sealed cap.
  Staged rows are `direct: true` (for `pending_attrs`), so today's
  `open_query` would count them as direct: its server term becomes `not
  direct or server_seal` and its direct term `direct and not server_seal`.
  That bounds parked plaintext per user to 4 files, each also bounded by
  20 GiB and the plan's max file size.
- **Quota** counts plaintext `size_bytes`: a staged session counts as
  pending bytes from start until it commits or ends (`open_sessions`
  treats it as open while `completed_at` is null, which stays null through
  sealing).
- **Constant time**: every lookup is by session PK or the `(user_id,
  vault_id, path_hmac)` partial index on staged sessions; the expiry sweep
  pages its existing `updated_at` index, plus one paged pass over a partial
  index `(inserted_at) WHERE server_seal AND completed_at IS NULL` for the
  staged age limits (section 10); the staged-age gauge reads the minimum of
  that same index (a set bounded by 4 per user). No query scans
  `attachments` or `attachment_uploads`.

## 8. Small files (E5)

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
- **Self-host / adapters without presign**: `Direct.supported?/0` is false
  (database adapter, local storage), so the tool never offers staged
  uploads and staged start answers `staged_unavailable/disabled`. A
  self-host S3 or MinIO adapter presigns, but the flag defaults off; an
  operator turning it on must add the staging lifecycle rule themselves
  (stated in the self-host docs).
- **Agent sandboxes**: some MCP clients run code in sandboxes whose egress
  allows only listed hosts; a PUT to the S3 host may fail with a network
  error. The tool text says: on a network error to the storage host,
  `DELETE` the session and use the parts protocol. No server-side
  detection is possible.

### `get_attachment_upload_target` output

Additive only. When staged uploads are offered for this credential and
account (flag on, `Direct.supported?/0`, `multipart?/0`), the prose gains a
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
`staged_part_size`, `staged_min_bytes` (= `max_body_bytes + 1`) and
`staged_max_bytes` (the hourly v3 budget, 20 GiB, or the plan's cap if
lower; larger files use the parts protocol); no
existing field changes or becomes required. The tool description gains one
clause ("direct-to-storage for large files when offered").

## 10. Security

**What is new: plaintext attachment bytes in S3.** The v3 spec's goal says
S3 only ever holds our ciphertext. Staged uploads are an owner-approved
exception (2026-12-18) of the same kind as `exports/`: a short-lived
plaintext object class with its own prefix and lifecycle. The server
already sees agent plaintext on the server route today; S3 seeing it is the
new exposure.

**Exposure window, plainly:**

| Case | Plaintext in S3 from | Until |
|---|---|---|
| Normal | first part PUT | seal job step 7, typically seconds to minutes after complete (lane wait at most about 10 min under backpressure, plus seal time, roughly 5 to 20 s per GB, estimate) |
| Superseded, adopted, failed or aborted session | first part PUT | the same request or job: complete-time adopt, abort and terminal paths delete by version (or abort the MPU) at once; a failed S3 call keeps the row and the hourly sweep retries (storage first, below) |
| Abandoned before complete | first part PUT | the expiry sweep at 12 h session age (an hourly pass, so at most about 13 h), else lifecycle abort-incomplete-MPU (1 day, rounded to midnight UTC: at most about 48 h; parts of an aborted MPU are not versioned) |
| Seal job never succeeds (bug, discarded job) | first part PUT | the expiry sweep drops any staged session not committed 24 h after start, deleting by version: at most about 25 h |
| App or sweep down too (outage) | first part PUT | lifecycle only. In this **versioned** bucket, current-version expiration (1 day, rounded up to midnight UTC: up to about 48 h) only adds a delete marker; the bytes become a noncurrent version, removed by the 1-day noncurrent rule (again rounded up: up to about another 48 h). **At most about 4 days**, plus AWS's removal lag (AWS stops billing at expiry but does not promise an exact removal time). |

Worst case is therefore about 25 h while the app runs and about 4 days if
the app and its sweep are down as well; the designed path is minutes. An
alert on staged sessions older than 2 h (section 11) makes the stuck case
visible long before either backstop. A dedicated **unversioned** staging
bucket would cut the outage case to about 48 h, make every app delete
permanent without `DeleteObjectVersion`, keep `staging/` out of the
bucket-wide CORS rule and the 90-day noncurrent rule, and let the policy
deny reads on the whole bucket; open question 6.

**Storage first, then the row.** Today `Uploads.drop/3` and `adopt/4`
remove or complete the row before a best-effort storage cleanup whose
failure is only logged (F12). For ciphertext that leaks cost; for staged
plaintext it would leak the plaintext with no pointer left, until the
lifecycle backstop. Every staged terminal path (abort, expire, adopt,
supersede, failure, seal step 7) therefore deletes the staging object by
version, or aborts the staging MPU, **first**, and only on success deletes
or finalizes the row; on failure the row stays (marked terminal, out of
the open counts) and the hourly sweep retries. A second delete of a
staging key is harmless: no committed row ever references one, so the
"only the caller that removed the row touches storage" rule of `drop/3`
does not apply to staging keys.

**Vault and account delete.** Session rows cascade with the vault and the
user (F13), and the account wipe deletes only current versions and never
aborts multipart uploads (F10). So before either delete, the deleting code
calls one new `Uploads.drop_staged(user, vault_or_all)`: for each staged
session (at most 4 per user, by the partial index) abort the staging MPU
or delete the staging object by version, storage first as above. The
`staging/<user_id>/` prefix wipe in `delete_user_blobs/2` stays as a belt.
A seal job running across the delete finds its row gone and deletes the
staging object from its args (section 5 step 1).

**Controls:**

- Key `staging/<user_id>/<uuid>`: UUID segments only, no names in keys,
  URLs or S3 access logs. `staging/` is added to `Storage.user_prefixes/1`,
  so account hard delete wipes it (F10).
- Write only through presigned UploadPart URLs pinned to one key, part
  number, MPU id, length and SHA-256, valid 600 s. The app never presigns a
  GET, HEAD or plain PUT on `staging/` (unit test on `Seal` and `Direct`;
  the lint in `test/lint/` fails any `sign_url` call with a staging key and
  a method other than an UploadPart PUT).
- Bucket policy (extends the existing one in `modules/attachments_bucket`,
  F9, which already denies non-TLS on the whole bucket): deny
  `s3:GetObject*` on `staging/*` unless `aws:PrincipalArn` is one of the
  backend principals, **both** the `engram-saas-prod` IAM user (which
  signs every app request today) and the ECS task role (after
  engram-infra#65), listed from one module variable so dropping the user
  later is one edit; a role-only carve-out would make every seal 403
  today. Deny `s3:GetObject*` on `staging/*` with `s3:authType =
  REST-QUERY-STRING` (no presigned reads even by a bug); deny
  `s3:signatureAge > 600000` on `staging/*` (the existing statement covers
  only `*/*/objects/*`, which a `staging/<user>/<uuid>` key does not
  match).
- IAM (`backend_policy_statements`, the one list both principals get):
  `s3:ListMultipartUploadParts` today covers only `*/*/objects/*`, so
  staged complete's ListParts would be AccessDenied: add `staging/*` to
  it; add `s3:DeleteObjectVersion` on `staging/*` only.
- SSE-S3 at rest (bucket default). SSE-KMS adds a KMS call per request and
  raises the bar only against an AWS-side reader without KMS access; see
  open question 2.
- Versioning: every app delete of a staging object is by version id
  (`s3:DeleteObjectVersion`, granted on `staging/*` only), including
  `drop_staged` and the expiry sweep; the prefix wipe of account delete
  is not, so it is a belt only. The lifecycle rule also expires noncurrent
  versions on `staging/` after 1 day, so no 90-day plaintext copy can
  exist.
- CORS is bucket-wide and cannot exclude a prefix (F9: web and Obsidian
  origins plus `http://localhost`, PUT allowed), so a page on those
  origins holding a staging part URL could PUT through it. That adds
  nothing: the URL already pins key, part, MPU, length and SHA-256, and
  whoever holds it can PUT from curl. Part URLs reach the agent's context
  (and an LLM transcript); a leaked one can only re-upload the same bytes
  within 600 s.
- No replication or backup covers the bucket today (none in
  `engram-infra`); any future replication or AWS Backup selection must
  exclude `staging/` (noted in `s3.tf`).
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
- Gauge: oldest staged session not yet committed (`server_seal AND
  completed_at IS NULL`, by `inserted_at`, so open and sealing sessions
  both count), alert at 2 h past the open phase. This is also the
  plaintext-exposure alarm. A counter of staged storage-cleanup failures
  (rows kept for retry) alerts on any non-zero hour.
- Existing: v3 lane-wait gauge (20 min alert), verify failure counter by
  format (now also seeing server-sealed rows), `direct_start` counter with
  a `kind: staged` tag.

## 12. Rollout, flags, rollback (E7)

- **`mcp_staged_uploads`**: `ServiceConfig` boolean, `:db_fallback`, in
  `FlagKeysTest`, default off. Off: the tool does not offer staged uploads,
  staged start answers `staged_unavailable/disabled`, open staged sessions
  still complete and seal (no plaintext left waiting for the backstop).
- **Rollback** is the flags PR turning it off, shipped with its pre-built
  green revert PR. Sealed rows are plain v3, so every release at or above
  the v3 `release_floor` reads and verifies them; the floor is unchanged.
  An image rollback below this PR orphans open staged sessions: their seal
  jobs reference an unknown worker and are discarded after retries. Because
  a staged session's `storage_key` / `s3_upload_id` name the staging object
  and its MPU (section 13), the older image's own cleanup still reaches the
  plaintext: its expiry sweep drops the row at 24 h idle and aborts the MPU
  or deletes the staging object (without a version id, so the bytes become
  noncurrent and go at the 1-day `staging/` noncurrent rule, at most about
  48 h more). Staged sessions keep `part_plan`, `segment_index` and
  `sealed_size` null until sealed, so an older `Direct.complete` or
  `part_urls` cannot commit or presign one (its v3 clauses raise on the
  null plan: a 500, never a write). Not verified: that the older image's
  orphan sweep tolerates a session `storage_key` outside `<user>/`; the PR
  checks it.
- **Order**: backend PR merged (flag off) -> staging infra PR (lifecycle,
  policy, IAM) -> staging flag on -> staging matrix -> backend PR released to
  prod -> prod infra PR (Todd's yes) -> prod flag PR (an infra PR that
  touches prod, so also Todd's yes). Prod and staging share
  `modules/attachments_bucket`, so a module edit shows in both plans: the
  staging step either applies only `envs/staging` first or puts the
  staging rules behind a module variable that prod leaves off until its
  own PR.

### Staging matrix

Extend `e2e/headless/direct_attachments.ts` with an MCP-token client (an
OAuth grant from the existing MCP E2E fixture) and an API-key client.

| Case | Expected |
|---|---|
| MCP token on `/attachment-uploads/direct` | 403 (unchanged) |
| MCP token, 40 MB text file, staged | 202 sealing, then committed v3 row; `?raw=1` byte-identical; `sealed_size` well below 40 MB |
| 40 MB JPEG | committed v3, raw-sealed segments |
| 11,000,000 bytes staged | `400 use_single_request`; same file via `POST /attachments` works |
| Part PUT short, long, or wrong checksum | 403 / 400 from S3 |
| One part never PUT, then complete | `409 missing_parts: [n]`; PUT it, complete succeeds |
| Read during sealing (overwrite) | previous version served |
| Read after seal, before verdict | `503 verify_pending`, `Retry-After: 5` |
| Plugin writes the same path while sealing | plugin version live; staged session `superseded`; sealed object deleted |
| Staged A completes, staged B to the same path completes before A's seal commits | B's bytes live; A `superseded` (B is the later complete) |
| Staged B completes and commits, then staged A (started earlier) completes | A's bytes live (A is the later complete) |
| A's seal commit races B's complete (fixture holds A at the commit) | exactly one of them live, always the later complete; never B superseded by A |
| Retried staged start with the same `client_upload_id` | same session returned, no `upload_id_conflict` |
| S3 delete fails on abort or expire (fixture) | session row kept, terminal, out of the cap; next sweep deletes staging by version, then the row |
| Vault delete with an open and a sealing staged session | both staging MPU/object gone by version; seal job ends, no row, no staging object |
| Rotation started during a seal (fixture) | commit snoozes, then commits without a reseal |
| Staged start over 20 GiB | `409 staged_unavailable/too_large` |
| Same bytes as the live row | complete `200` with the row; no seal job; staging gone |
| Kill the worker mid-seal | job restarts from segment 0; final MPU of the cut run aborted; row commits once |
| Staging object deleted under a sealing session (fixture) | `failed: staging_expired`; no row |
| Hand-tampered staging object of equal length (fixture via admin path) | `hash_mismatch`; no row |
| Lane behind (`v3_backpressure_age` lowered) | staged start `409 staged_unavailable/busy`; parts protocol works |
| Budget spent | `409 staged_unavailable/budget` |
| Flag off mid-session | open session seals; next start refused |
| Self-host database adapter | tool shows no staged section; staged start `disabled` |
| Account hard delete with an open staged session | staging MPU aborted (ListMultipartUploads on the prefix is empty) and no version left under the prefix |
| After every case | no object **version** and no multipart upload left under `staging/` older than the case (ListObjectVersions and ListMultipartUploads, by the test) |
| Bucket policy | presigned GET on a staging key: 403; unsigned GET: 403; 11-minute-old part URL: 403; the app's own principal can still ranged-GET and ListParts a staging key |
| Memory | seal of a 64-segment 32x file: binary delta under 64 MiB |

## 13. Module plan (DRY)

| Module | Change |
|---|---|
| `Engram.Attachments.Direct` | `start/4` gains a `seal: :server` mode (server-generated file key, no `sealed_lens`, staging key, staged cap, staged replay rule of section 4); `part_urls/4` fixed-stride clause without overhead, ordered before the v3 plan clauses; `complete/3` digest from ListParts checksums, base capture and supersede under the path lock, enqueue seal instead of commit. Same gates, capacity, multipart, signing, ListParts code. |
| `Engram.Attachments.Seal` (new) | Owns server-side v3 sealing: the segment callback on the existing bounded fetcher (`read_back_digest`'s), packing via the core, index, final MPU, commit hand-off, staging delete. |
| `Engram.Workers.SealAttachment` (new) | Thin Oban shell on `attachment_verify_v3`; its unique policy registered in `Engram.Jobs`. |
| `Engram.Attachments.Uploads` | `commit/6` accepts the base compare-and-set option (own row `superseded_at IS NULL` under the path lock); `drop/3`, `adopt/4`, `expire/1`, `status/3`, `abort/3` know staged sessions and clean staging **storage first** (by version, row kept on failure); new `drop_staged/2` for vault and account delete; `open_sessions/2` counts staged sessions under the server cap and skips terminal ones. |
| `Engram.Accounts.Lifecycle`, vault delete path | Call `Uploads.drop_staged/2` before the rows cascade. |
| `Engram.Workers.AttachmentUploadExpiry` | Second paged pass on the staged `inserted_at` index: open at 12 h, uncommitted at 24 h, terminal rows 24 h after they ended. |
| `Engram.Attachments.Upload` | Changeset branch: `server_seal` sessions have format 3 and null plan, index and sealed size until sealed. |
| `Engram.Attachments.VerifyLane` | Docs and gauge labels only (seal jobs are already summed by queue). |
| `Engram.Storage` | `staging_key/2`, `staging/` in `@user_roots`; S3 adapter `delete_version/2` and a `checksum_sha256` option on `upload_part`. |
| `engram_core::segment` | `digest_from_chunk_sums`, `Packer::closes` (with `plan` rebuilt on it). NIFs for both. |
| `Engram.MCP.Handlers` / `Tools` | Tool prose and optional output fields. |
| Router, `AttachmentStagedController` (new, thin) | Routes under `token_surface: :mcp`; maps refusals to agent-facing codes. |
| Migration (additive) | `attachment_uploads`: `server_seal boolean default false`, `staging_key`, `staging_version_id`, `sealed_key`, `sealed_upload_id`, `sealed_version_id`, `digest_ct`, `seal_base_id`, `seal_base_seq`, `sealing_at`, `superseded_at`, `seal_error`; partial indexes `(user_id, vault_id, path_hmac) WHERE server_seal AND completed_at IS NULL` and `(inserted_at) WHERE server_seal AND completed_at IS NULL`. Until the commit, a staged session's existing `storage_key` / `s3_upload_id` hold the **staging** key and MPU (also copied to `staging_key`), so every existing cleanup path, and an older image after a rollback, aborts or deletes the plaintext; the commit moves the row onto `sealed_key`. |

Not duplicated: no second verify, reader, budget, lane, quota check,
packer or digest; no second upload-session table.

## 14. Infra needs (prod; each needs Todd's yes, staging first)

1. Lifecycle rule `expire-staging` on prefix `staging/` in the prod
   attachments bucket: expiration 1 day, noncurrent version expiration 1
   day, abort incomplete multipart upload 1 day (shorter rules win on
   overlap, as for `exports/`).
2. Three `staging/*` statements added to the **existing** bucket policy in
   `modules/attachments_bucket` (section 10: read deny outside the backend
   principals, presigned-read deny, `signatureAge`). The TLS deny already
   covers the whole bucket; the v2 TLS and `signatureAge` statements for
   `*/*/objects/*` already exist (the earlier draft's open question 3 is
   moot).
3. `backend_policy_statements` (attached to both the IAM user and the ECS
   task role): `s3:ListMultipartUploadParts` extended to `staging/*` (today
   `*/*/objects/*` only, so without it staged complete fails), and
   `s3:DeleteObjectVersion` on `staging/*` only. `PutObject` for UploadPart
   already covers `bucket/*`. `tests/test_attachments_bucket_principals.sh`
   gains the new statements.
4. No CORS change (it is bucket-wide, section 10), no new task, no KMS key.
   A new bucket only if open question 6 is answered yes.

## 15. Cost

Per GB of agent upload (us-east-1 list prices, estimates, MCP upload
volume not measured):

| Item | New path | Today (parts protocol) |
|---|---|---|
| S3 PUT requests ($0.005 / 1000) | 128 staging parts + up to about 200 sealed parts + 4 MPU calls: about $0.0017 | 128 sealed parts + MPU calls: about $0.0007 |
| S3 GET requests ($0.0004 / 1000) | 128 seal reads + 128 verify reads: about $0.0001 | 128 complete read-back reads: about $0.00005 |
| S3 DELETE | free | none |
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
  `Format.reader` byte-identical; a mismatched staging object ends
  `hash_mismatch` with no row; a newer write during sealing ends
  `superseded`; the staging object is deleted by version on every terminal
  path; staged start refuses `size <= max_body_bytes`; staged sessions
  count toward the cap of 4 and the v3 hourly budget; seal jobs land on
  `attachment_verify_v3` and count in `VerifyLane` bytes; the lint refuses
  a staging GET presign; `user_prefixes/1` includes `staging/`; memory
  delta under 64 MiB; a staged storage-delete failure keeps the row and
  the next sweep retries it (fails today: `drop/3` deletes the row first);
  vault and account delete abort a staged MPU before the cascade; the seal
  commit refuses a session superseded under the path lock; a retried
  staged start replays; a crash after the final CompleteMultipartUpload
  commits without a reseal.
- **Infra PR (staging)**: lifecycle, policy, IAM; staging flag on.
- **Infra PR (prod)**: section 14, Todd's yes.
- **Flags PR (prod)** with its pre-built revert PR.

## 17. Open questions for Todd

1. Prod infra in section 14 (lifecycle on `staging/`, three statements on
   the existing bucket policy, `ListMultipartUploadParts` and
   `DeleteObjectVersion` on `staging/*`). Default: yes, staging first.
2. Staged plaintext encrypted at rest with SSE-S3 (as `exports/`), not
   SSE-KMS. Default: SSE-S3.
3. (Withdrawn in review round 1: the TLS and `signatureAge` statements
   already exist on `origin/main`.)
4. Accept the plaintext exposure window of section 10 (minutes normally,
   at most about 25 h while the app runs, about 4 days if the app is down
   too, alerted at 2 h). Default: yes.
5. Weight seal jobs in `VerifyLane`'s byte sum (for example 2x plaintext)
   so backpressure reflects their real cost, or accept that one user's
   hourly budget can hold a node's v3 slot for about 14 minutes. Default:
   accept for launch, revisit with seal telemetry.
6. Put staging in a dedicated **unversioned** bucket (same module, its own
   lifecycle and policy, no CORS) instead of `staging/` in the versioned
   attachments bucket: outage worst case about 48 h instead of about 4
   days, no `DeleteObjectVersion` grant, no prefix carve-outs. Costs one
   bucket (free) and a second bucket name in config. Default (reviewer):
   yes; the rest of this spec reads the same with "staging bucket" for
   `staging/`.

# Direct-to-S3 attachment transfer, client-sealed (design spec)

_2026-12-09. Spec only, no production code. Builds on content format v2
(`docs/context/attachment-chunked-upload.md`)._

## 1. Goal and decision record

Goal (Todd, 2026-12-09): attachment bytes stop passing through Phoenix. The
plugin and web app upload to and download from S3 directly. Encryption,
privacy and security are hard requirements, not tradeoffs.

Decision (Todd, 2026-12-09): **clients seal and open format v2 segments
themselves.** S3 only ever holds our ciphertext. The rejected alternative,
plaintext to S3 under SSE-KMS, would drop app-layer encryption for
attachments.

Decisions (orchestrating session, 2026-12-09, under Todd's "security is a
must" direction): full `VerifyAttachment` read-back of every direct upload,
not last-segment only, because a mid-file sealing bug would otherwise ship
an unopenable file; it runs in Oban off the request path, S3 to worker
in-region. Direct open-session cap: 200 per user.

What this is not: end-to-end encryption. The server can still unwrap every
file key (the user DEK wraps it). Never market this as E2E. Section 9 keeps
the door open.

## 2. Facts this rests on

| # | Fact | Source |
|---|---|---|
| F1 | Today every attachment byte crosses Phoenix: upload `POST /api/attachments` (plugin, web small files) and `/api/attachment-uploads` parts (web large files); download `GET /api/attachments/*path?raw=1` (both clients) decrypts and streams. | `plugin/src/api.ts:839,883`, `frontend/src/api/chunked-upload.ts`, `attachments_controller.ex:663` |
| F2 | The plugin never uses the parts protocol, so files over the 11 MB request ceiling cannot sync from Obsidian. | `grep attachment-uploads plugin/src` is empty |
| F3 | Format v2: random 256-bit file key per write, wrapped by the user DEK with AAD bound to the attachment id; one AES-256-GCM segment per part, `nonce(12) || ct || tag(16)`, segment AAD = upload id + index + count + final flag. | `Engram.Attachments.SegmentedCipher` |
| F4 | `content_hash` is `HMAC(user content-hash key, plaintext)`, computed at complete by reading every part back from S3. Both clients treat it as opaque and compare it only with other server values. | `uploads.ex:472`, `plugin/src/sync.ts` (`serverHash`) |
| F5 | Part size is fixed at 8 MiB, at most 10,000 parts. S3 allows 5 MiB to 5 GiB per part (last part smaller), 10,000 parts. | `uploads.ex:37`, AWS S3 quotas |
| F6 | Prod attachment bucket: versioned, SSE-S3 (AES256), noncurrent versions expire after **90 days** (rule `expire-noncurrent-versions`, raised from 30 for Engram #2159; 1 day under `exports/`), abort-incomplete-multipart 7 days after initiation. No `expired_object_delete_marker` rule, so a delete marker written over a key that holds no version stays forever. No CORS rule, no `aws:SecureTransport` deny. | `engram-infra/main/envs/prod/s3.tf` (lifecycle at :62-121) |
| F7 | A presigned SigV4 URL can sign `x-amz-checksum-sha256`; S3 then rejects a body whose SHA-256 differs. A checksum pins the bytes but not their size relative to what was declared: the server cannot tie a client-supplied hash to a length. Browsers forbid *setting* `Content-Length` but send it from the body, so signing `content-length` into the URL makes S3 reject any other size (verify per runtime on staging). Multipart SHA-256 checksums are composite (hash of part hashes), not a whole-object hash, and need `ChecksumAlgorithm=SHA256` at CreateMultipartUpload plus each part's `ChecksumSHA256` at complete. | AWS "Checking object integrity", CompleteMultipartUpload API |
| F10 | ExAws S3 2.6.1 cannot do the multipart checksum flow: `list_parts` parses only number, ETag and size; `complete_multipart_upload` sends only number and ETag. `sign_url/2` (used by export) is the one presign helper today and signs GET only. | `deps/ex_aws_s3/lib/ex_aws/s3.ex:1903`, `parsers.ex:122`, `storage/s3.ex:245` |
| F11 | The prod task role allows `GetObject, PutObject, DeleteObject, AbortMultipartUpload` only: no `s3:GetObjectVersion` (needed for a `versionId` GET), no `s3:ListMultipartUploadParts` (needed for ListParts). | `engram-infra/main/envs/prod/ecs_iam.tf:137`, `s3.tf:112` |
| F12 | Storage keys are `<user>/<vault>/objects/<upload_id>`. A completed session row is deleted 24 h later, and the sweep drops any open session idle 24 h by `updated_at`, which only `put_part` bumps today. | `storage.ex:181`, `workers/attachment_upload_expiry.ex:22` |
| F13 | Phoenix logs request params minus `filter_parameters` = `password, token, secret, code, authorization` (substring match). `file_key` and `plaintext_digest` match none. | `config/config.exs:571` |
| F14 | The single-request route (`POST /api/attachments`, the plugin's only upload today and the fallback) still writes format v1 rows with the v1 hash. `identical_or_changed/4` adopts the live row when hashes match, and the plugin's force push skips the upload when the server hash equals the one it recorded (`serverStillHasOurBytes`). | `attachments.ex:95,527,3049`, `plugin/src/sync.ts:3200` |
| F8 | NIST SP 800-38D caps random-IV GCM at 2^32 invocations per key. A per-file key with at most 10,000 segments is far inside it. | NIST SP 800-38D §8.3 |
| F9 | Presigned URLs are bearer credentials and leak through logs, `Referer`, browser history and Sentry breadcrumbs. | AWS presigned URL prescriptive guidance, Sentry data-scrubbing docs |

## 3. Design overview

```
Client                         Phoenix                          S3
  | seal parts locally (key, client upload id)
  | start(sizes, digests) ---->  checks, wrap key, CreateMPU
  | <---- upload_id, part URLs (signed SHA-256 + length per part)
  | PUT ciphertext part ----------------------------------------> verifies checksum
  | complete(digest) --------->  ListParts verify, CompleteMPU, commit row
  |
  | download(path) ----------->  unwrap file key, presign GET (versionId pinned)
  | <---- url, file_key, segment meta
  | GET (Range ok) ----------------------------------------------> ciphertext
  | open segments locally
```

Phoenix keeps every decision (auth, plan, quota, executable blocklist, rotation
gate, tenancy, path encryption, the row commit). S3 carries only bytes.

## 4. Crypto

- **Format unchanged: v2 as is.** Random per-segment nonce, AAD layout and
  overhead stay byte-identical, so the server, existing rows and client-sealed
  rows share one reader. A counter nonce (Tink, age STREAM) would remove the
  collision bound, but F8 shows the bound is not close, and a format v3 would
  cost a second reader. Not worth it.
- **The client generates the file key** (WebCrypto `getRandomValues`, 32
  bytes) and sends it in `start` over TLS. The server wraps it under the DEK
  (AAD = claimed attachment id), stores only the wrapped form, and drops the
  plaintext. Why client-generated: the upload response never carries a key,
  and it is the same shape a future E2E mode needs (section 9). A client
  could pick a weak key; that only weakens its own user's file. The server
  rejects anything but exactly 32 bytes. The wrap AAD is the attachment id
  start picks (the live row's id, else a new one), not a client value; if
  another row wins the path before complete, complete rewraps to the winner's
  id as today (`Uploads.commit_attachment`).
- **AES-GCM runs in WebCrypto** (hardware AES on every target). **Segment
  framing, AAD encoding, part-size math and the plaintext digest live in
  `native/engram_core`** (Rust, shared by the NIF and the plugin/web WASM
  build), per the Rust-first rule. `SegmentedCipher` moves its AAD and framing
  onto the NIF in the same change so there is one source of truth. AAD fields
  are fixed-width big-endian.
- **Reader rules** (enforced in `engram_core`, used by every client and the
  server): index in `0..count-1`, each index once, exactly one final segment,
  and it is the last; anything trailing is a failure. AAD alone does not
  enforce this.
- **`content_hash` v2** = `HMAC(content-hash key, plaintext_digest)` where
  `plaintext_digest = SHA-256(u32be chunk_count || SHA-256(chunk_1) || ... )`
  (`chunk_count` is a 4-byte big-endian unsigned integer, the same byte
  order as the AAD fields)
  over plaintext chunks of `HASH_CHUNK = 8 MiB`, a fixed constant in
  `engram_core` that is independent of the transfer part size: changing the
  part size later never rehashes a file. A 0-byte file has `chunk_count = 0`
  and no chunk hashes. Per-chunk hashing needs no incremental SHA-256
  (WebCrypto has none) and parallelises. The client computes it and sends it
  at complete; the server applies the HMAC. The server route (MCP, API
  clients) computes the same digest through the same `engram_core` function,
  so both routes agree.
  - Trust: the digest is a client claim the server cannot check without
    reading the bytes. It is only ever compared within one user's vault
    (change detection, the `base_hash` gate), so a lying client only confuses
    itself. It must never be used for cross-user dedup.
  - Integrity is not the same as trust. Dropping the read-back means a
    client sealing bug (wrong key, AAD or index) commits a row no reader can
    open, and F14 would make it unrepairable: a re-upload of the same file
    hashes equal, so complete would adopt the broken row and the plugin's
    force push would skip the upload. So every direct complete enqueues an Oban
    `VerifyAttachment` job that range-reads and opens every segment
    (S3 to the worker in-region, no transfer charge; about 1 ms of AES-GCM
    per MB; one GET per 8 MiB segment) and recomputes the v2 hash. On a
    failed open or a hash mismatch it sets `verified = false` and **keeps
    the client's claimed `content_hash` (H)**. The hash is not poisoned:
    H is the only value a device can match to prove its local bytes are the
    row's bytes (see the heal rule below), and poisoning it would leave no
    device able to heal the row. What makes the next upload a real write is
    `verified = false` itself, through **one predicate**: `blob_present?/1`
    (`Engram.Attachments`) returns false for a row with `verified = false`,
    before any HEAD. An unverified row is a row whose blob is missing, the
    #2159 rule. Every gate that decides "keep the live row" already asks
    that predicate: `identical_or_changed/4` before the lock, `own_write/2`
    under the lock through `{:verify_blob, live}` in `commit_row/8` (so a
    concurrent heal, or one that reaches the lock with no probed row,
    rewrites instead of answering `{:unchanged, live}`), and the chunked
    route's complete. No gate gets its own `verified` check. The plugin's
    force-push skip (`serverStillHasOurBytes`) likewise treats an
    unverified row as "the server lacks our bytes".
  - **Every write sets `verified` explicitly, in one place.** The shared
    `write_row/5` (`Engram.Attachments`, reached through `commit_row/8` by
    every write path) does `Map.put_new(attrs, :verified, true)` on the
    attrs of every insert *and* every in-place update. That is **key
    presence**, not truthiness: `attrs[:verified] || true` or
    `Map.get(attrs, :verified, true) || true` would turn the direct
    build's `nil` into `true` and skip verify entirely. Only the
    direct complete's build (`Uploads.commit_attachment` for a session with
    `direct = true`) passes `verified: nil` and `verify_requested_at: now`.
    Every other write leaves `verify_requested_at` null. So the
    single-request route, the chunked parts route, MCP writes and the heal
    re-upload all end `verified = true`, also when they replace a pending
    or failed row. Why not the column default: a changed write updates the
    same row id in place (`Attachment.changeset |> Repo.update()` in
    `write_row/5`), a default applies only on INSERT, and the server-route
    attrs carry no `verified` key, so the old `nil` or `false` would
    survive the write: a server-route edit of a pending row would answer
    503 forever (the old job's locked read misses the new
    `storage_key`, and a server write enqueues no job), and a heal over a
    failed row would still answer 410. Writes that keep the row's bytes
    (an adopt `{:unchanged, live}`, a move, a restore, a DEK rewrap) do not
    touch `verified`: the bytes did not change, so the verdict still
    belongs to them.
  - Only a real verdict marks a row unverified: a segment that fails to
    open under a correctly unwrapped key, a reader-rule failure, or a hash
    mismatch. A transient S3 error retries the job (Oban parameters under
    "Verify queue"). An unwrap failure snoozes the job (60 s, capped, see
    "Verify queue") and never marks the row. Every `false` stores why, in a new `verify_failure` enum column:
    `open_failed` (a segment or reader rule failed), `hash_mismatch`, and
    from the give-up path `s3_forbidden`, `s3_missing` or
    `retries_exhausted`, and `needs_reupload` (the stale-key rule below).
    The reason is for operators and the re-verify
    path; it is not part of any predicate (`blob_present?/1` treats every
    `false` alike) and is cleared by every write.
  - **A verify never runs across a DEK rotation.** The attachment
    `content_hash` is keyed on the current DEK (`Crypto.dek_content_hash_key/1`,
    `attachments.ex:94-95`), and the rotation's `finalize_attachment`
    (`user_dek_rotation.ex` ~:855-865) rewraps the file key and metadata but
    leaves `content_hash` on the old key. A job that recomputed the hash
    after a rotation would get a value under the new key, never equal to
    H, and brand a correct file `false`. Two gates close it:
    - **Rotation start waits for pending verifies.** `RotationLock.acquire/1`
      locks the user row `FOR UPDATE` inside its transaction (after its
      advisory lock, before `set_locked`), then checks, under the user's
      tenant (`Repo.with_tenant`; the acquire's own unscoped read would see
      zero attachment rows under RLS), for any row with `verified IS NULL
      AND storage_key IS NOT NULL` (live or tombstone; a GC'd tombstone has
      no `storage_key` and no job, so it never blocks). If one exists the
      acquire returns `{:error, :verify_pending}`, and `RotateUserDek`
      snoozes 60 s exactly as it does for `:rotation_in_progress`; the mix
      task reports it. The `FOR UPDATE` matters: a direct complete holds
      the user row `FOR SHARE` (`rotation_gate/3`) until it commits, so the
      acquire waits for any in-flight commit and its check sees that
      commit's pending row; every commit after the lock is set is refused
      `rotation_in_progress`. Index: `attachments (user_id) WHERE verified
      IS NULL AND storage_key IS NOT NULL`.
    - **Starvation bound: drain after 10 minutes.** A user in a long
      first sync keeps creating pending rows, so the check above alone
      could defer a rotation for as long as the sync runs. The first
      deferred acquire commits `users.dek_rotation_requested_at =
      coalesce(dek_rotation_requested_at, now())` (the acquire returns
      `{:error, :verify_pending}` after committing that one column, not
      through `Repo.rollback`). Once it is more than 10 minutes old, direct
      start and direct complete refuse that user with `503 {code:
      "rotation_in_progress"}` and `Retry-After` (complete reads it under
      the same users-row `FOR SHARE` as `rotation_gate/3`, so it is
      ordered against the acquire's `FOR UPDATE`); `part-urls` refuses
      the same way. **This 503 is a fallback trigger** (section 8 step
      4), unlike the rotation 409: the server route is not refused by the
      drain and creates no pending row, so the user's uploads keep working
      and stop extending the deferral. On start or `part-urls`, and on
      complete for a session S3 has not assembled, the client aborts the
      direct session and falls back. A session S3 already assembled
      (`assembled_at`) is not abandoned: its bytes are in S3, so the client
      retries complete after `Retry-After`. Verify jobs are **not** refused by it (only by
      `dek_rotation_locked_at`), so the pending rows drain; the next
      acquire finds none, sets the lock and clears
      `dek_rotation_requested_at`. A value older than **16 hours** (past
      the worst case below; it was 6 hours, raised because the
      slow-failure bound is about 15.5 hours) is ignored and reset by the
      next acquire, so an abandoned rotation cannot block direct uploads
      forever. Server-route
      writes are never refused by it: they create no pending row.
      **Worst-case delay** from the first deferral to the rotation start:
      10 minutes, plus the time for the last pending row to resolve. That
      is normally the verify itself (about 5 to 10 s per GB, behind that
      user's already-committed rows at 4 jobs per node). Under a
      persistent failure it is the give-up bound from "Re-enqueue, then
      give up": about 5 hours 20 minutes for files up to 1 GB, about 15
      hours 20 minutes for an 80 GB file whose attempts all time out. So
      the rotation starts at most about 5.5 hours (small files) or 15.5
      hours (the largest files) after it was first deferred.
    - **The job checks under the same gate.** Its verdict transaction
      (below) runs `rotation_gate(user, dek_version)` with the user row
      `FOR SHARE`, `dek_version` being the user's current version that the
      job read when it started and hashed under. A refusal snoozes the job
      (60 s, capped) with no write.
  - **Hash key version: compare only like with like.** Every write
    records `content_hash_key_version`, the DEK version its
    `content_hash` was made under: `write_row/5` sets it from the
    `dek_version` that `commit_row/8` was called with, which
    `rotation_gate(user, dek_version)` (`attachments.ex:374`) has just
    confirmed is still current under the users-row `FOR SHARE`, so it is
    the version the caller hashed under. The direct complete hashes H
    under the current key at step 2 and records the same. The rotation's
    `finalize_attachment` does not touch either column, so they stay
    consistent (H and its version stay old together). Existing rows get
    `NULL` (unknown). The verify job (and the give-up and re-verify paths,
    which run through it) branches on it:
    - **Row's key version equals the user's current `dek_version`:**
      compare as described above; a mismatch is `false` /
      `hash_mismatch`.
    - **It differs or is `NULL`** (a rotation landed after the write:
      the drain flag lapsed, or an operator re-verifies an old F row):
      the hash was never confirmed under its own key version and can no
      longer be. Such a row (pending, given up, or `hash_mismatch`) is
      **never marked verified**. The job, and `reverify` with or without
      `force`, set `verified = false` with `verify_failure =
      needs_reupload`, read no S3 bytes, and send **no servable upsert**:
      - A row that was already F only changes its reason: no seq, no
        event. Its earlier `blob_missing` announce already reached the
        uploader, and the 410 heal path is unchanged.
      - A pending row becoming F takes the normal failed-verdict
        transaction, whose only event is the existing `blob_missing`
        announce (it carries H and serves nothing). It is kept because a
        pending row was never announced: without it no device would ever
        download the row, hit the 410 and heal it.
      The uploader then re-uploads through the server route (heal proof:
      its `serverHash` is H, unchanged). A web upload with no open tab
      shows "upload failed, retry" and the user re-adds the file.
      **No re-key path exists.** An earlier draft re-keyed such rows
      (opened every segment, recomputed the hash under the new key, marked
      them verified). It was removed because it trusts unconfirmed bytes:
      a seal that opens cleanly but holds the wrong plaintext would be
      marked verified and broadcast with a new hash, and every device,
      the uploader included, would download it over its correct copy.
  - The job is keyed to the row version it was enqueued for, not the row
    id alone. A changed write updates the same row id in place with a new
    `storage_key` (`Uploads.commit_attachment`), so a job that read the
    row late, or matched by id alone, would brand a newer legit write broken.
    Job args: `user_id`, `attachment_id`, `storage_key`,
    `storage_version_id`, `content_hash` (no key material, no digest, no
    path). It reads the row (wrapped key, `dek_version`), unwraps, and
    reads and opens every segment of the pinned version outside any
    transaction (a 10 GB read is minutes; no connection is held).
  - **The verdict is one transaction with one locked read.** Through the
    same `SeqGate.with_vault` and `Repo.shed_on_bound` wrapper
    `commit_row/8` uses, and in the writers' lock order (vault row via
    `lock_seq!`, then the users row `FOR SHARE` through the rotation gate,
    then the attachment row; `commit_txn` and `delete_settled/4` take the
    vault row before touching the attachment row, so the job never
    inverts it): `SELECT ... FOR UPDATE` the row by `attachment_id` with
    the four fields matching and `verified IS NULL`, with **no**
    `deleted_at` condition. No row: the write moved on, the row was
    already decided, or `AttachmentBlobGC` cleared a tombstone's
    `storage_key` (its finalize step); the job ends with no write, and a
    GC'd tombstone keeps `nil` (harmless: no blob, excluded from the alert
    and the rotation check). Otherwise branch on the locked row's
    `deleted_at`:
    - **Live:** take the next seq, set `verified` (`true` or `false`) and
      clear `verify_requested_at`. The path for the announce is read from
      this row (a move keeps `storage_key`, so a verdict after a move
      announces the current path).
    - **Tombstone** (the user deleted the path during the verify window;
      soft delete keeps `storage_key`, `delete_settled/4`): set `verified`
      and clear `verify_requested_at` with **no seq bump and no
      broadcast**. Announcing a tombstone would send an upsert for a
      deleted path (`true`: every online device fails "Apply failed") or a
      `blob_missing` whose heal, on an uploader that has not applied the
      delete yet, would bring the deleted file back.
    One locked read, not two conditional updates: with a live update then
    a tombstone update, a restore committing between them would make both
    miss and leave a live pending row with no job. The `FOR UPDATE` makes
    a concurrent delete or restore wait for the verdict, or the verdict
    wait for them, and the branch sees the committed state. A later
    restore (`restore_attachments/3`) of a decided tombstone serves the
    right state: verified, or `410 blob_missing`. After a delete the
    uploader has usually dropped its copy too, so its heal proof fails and
    a restored `false` row stays 410 with a visible issue on each device.
  - **The verdict commits first, then announces.** The broadcast (live
    branch only) runs after the transaction returns, as `commit_row/8`
    calls `broadcast_attachment` after its gated transaction. Emitting
    inside would let a peer GET the row while `verified` is still `nil` in
    committed state, get 503 and drop the event. A 429 shed retries the
    job. A crash between the commit and the emit loses only the live event:
    the row already holds the higher seq, so the next seq-replay delivers
    it, the same window every attachment write has today; the job's retry
    finds no row with `verified IS NULL` and ends without a second
    announce.
  - An unverified row is never served, by any route, and it uses the
    **existing** missing-blob contract, not a new one: the server download
    route (`GET /api/attachments/*path?raw=1`, also MCP reads and every
    client while the flag is off) answers `410 {error: "attachment content
    missing", code: "blob_missing", reason: "unverified"}` before sending
    any header (`fetch_error/2` in `AttachmentsController`), and
    `download-targets` answers the same per item (`{code: "blob_missing",
    reason: "unverified", content_hash: H}`, no URL, no key). `reason` is
    for logs only; clients branch on `code`. So every plugin build already
    in the field treats it as terminal (`issue-store.ts`) and runs its
    existing heal through the single-request route, with no plugin
    release.
  - **A row whose verify is pending is not served either.** `verified` is
    three-state: the column is added with default `true` so every existing
    row is verified without a row rewrite, and every later write sets it
    explicitly (above); only direct complete writes `nil` (pending). For a pending row,
    `?raw=1` answers `503 {code: "verify_pending"}` with `Retry-After`, and
    `download-targets` the same per item. Why not serve it: a seal that opens cleanly but holds the wrong
    plaintext only shows up as a hash mismatch. A device that pulled those
    bytes during the pending window would record `serverHash = H` and pass
    the heal predicate below, then "heal" the wrong bytes back as a
    verified write that overwrites the uploader's correct file. With
    pending rows unserved, the only device that can hold a copy matching
    H is the one that uploaded it.
  - **No device hears of a direct write before it can be served**, with
    two exceptions that self-heal. A move (`move_settled`) or a restore
    (`restore_attachments/3`, which broadcasts `upsert`) of a pending row
    emits its event as today: an online peer GETs, gets 503 and drops it,
    and the verdict's higher seq delivers the file later. Suppressing those
    events would make the move or restore itself invisible to peers that
    already hold an older copy, so they are left as they are. A
    direct complete that writes `verified = nil` sends no broadcast (it
    commits the row with a seq as any write does, so the feed stays
    complete). The verify job's `verified = true` verdict takes a
    new, higher seq in its transaction and broadcasts the attachment
    upsert after that transaction commits, exactly as the `verified =
    false` update does below: one
    broadcast per write, as today, moved from complete to the verdict, and
    one extra seq per direct write. Why this is required for shipped plugins: no plugin build
    retries a failed pull. A live upsert whose apply throws is logged
    ("Apply failed") and dropped (`plugin/src/sync.ts`, the WebSocket
    upsert handler's catch), and seq-replay logs "skipped", counts it
    failed and still advances the cursor (`catchupViaSeqReplay` ->
    `walkOpLog` `onRow`/`onPage`). Shipped builds have no hash-based
    attachment re-pull either. So a broadcast at complete would make every
    online device GET a pending row, get 503, drop it, and never fetch the
    file. Why the cursor is now safe: a device can still meet a pending
    row only through seq-replay (a catch-up that runs between complete and
    the verdict). That GET fails
    and the cursor moves past it, but the verdict (true or false) always
    gives the row a new, higher seq, so the next catch-up or the live
    upsert meets it again, servable or as `blob_missing`. The changes feed
    must **not** filter pending rows out: pull-all-delete and
    replace-remote read a path missing from the feed as a server delete,
    and would trash the device's older copy.
  - Expected verify time (estimate, not measured): about 5 to 10 s per GB
    with 8 concurrent segment GETs in-region, plus about 1 s of AES-GCM per
    GB, plus Oban queue wait. A 10 GB file is about 1,280 GETs and one to
    two minutes; MCP reads and other devices get 503 or nothing for that
    long.
  - **Verify queue.** Worker `Engram.Workers.VerifyAttachment`, queue
    `attachment_verify: 4` (per node; Oban OSS limits are per node), so a
    large file does not stall small ones and memory stays bounded: each
    job holds at most 8 concurrent 8 MiB segment reads, about 64 MiB, so 4
    jobs are about 256 MiB of the 2 GiB worker task. `ObanQueueConfigTest`
    gets the ceiling as a tripwire.
    - `max_attempts: 8`; `backoff/1` = `Engram.Jobs.capped_backoff(30,
      attempt - 1, 600, 0.1)` (30 s doubling to a 10-minute cap, up to 10%
      jitter): the 7 waits sum to 2,130 s, at most about 39 minutes with
      jitter. `timeout/1` scales with the file: 2 minutes + 15 s per GB of
      `size_bytes` (a job arg), so 2.25 minutes for 1 GB and 22 minutes
      for the 80 GB maximum; a small file cannot hold a 20-minute attempt.
    - Snoozes are capped. In Oban 2.24 a snooze does not spend an attempt
      (`snooze_job/3` sets `scheduled` and increments `meta.snoozed`,
      `deps/oban/lib/oban/engines/basic.ex:274-288`), so an unbounded
      snooze would stay `scheduled` (a unique state) forever: every cron
      insert would conflict and the give-up would never run. Each snooze
      is 60 s; once `meta["snoozed"]` reaches 10, the job returns
      `{:error, :snooze_cap}` instead of snoozing, which spends attempts
      and ends in `discarded`, and the cron takes it from there (the
      give-up path).
    - **Job lifetime**, worst case: 10 minutes of snoozes + 8 attempts x
      `timeout` + about 39 minutes of backoff. Up to 1 GB: at most 10 + 18
      + 39 = 67 minutes, inside the 75-minute cron threshold. 80 GB with
      every attempt timing out: 10 + 176 + 39 = 225 minutes. Each attempt
      a deploy kills adds up to 60 minutes in `executing` until Lifeline
      rescues it; the bounds below assume no such kill. While a job
      lives, the cron's insert is a unique conflict and nothing is
      counted, so a long life delays the give-up but never causes a wrong
      one. Without these pins Oban's defaults (20 attempts)
      keep a persistent failure `retryable` for about 12 days, every cron
      insert conflicts, the give-up never runs, and the row answers 503
      for that long.
    - Uniqueness is registered in `Engram.Jobs` (`@unique`, the one home of
      every policy; `JobsOptionsSourceTest` rejects an inline `unique:`):
      `Engram.Workers.VerifyAttachment => [keys: [:attachment_id,
      :storage_key], period: :infinity, states: [:available, :scheduled,
      :executing, :retryable]]`, the `BackfillLinkKeys` shape plus
      `:executing` (that policy leaves it out; this one must not). Per
      row version, no time window: Oban's default 60 s period would let a
      job `executing` or `retryable` for longer than a minute (a 10 GB
      verify is 1 to 2 minutes) be duplicated and counted, and three such
      counts during a transient S3 outage would give up on correct bytes.
    - The job is inserted **in the commit transaction** of the direct
      complete (Oban's repo is `Engram.Repo`), so a crash after the commit
      cannot leave a pending row with no job.
  - **Alert.** A cron worker (`Oban.Plugins.Cron`, every 5 minutes, on
    the `maintenance` queue) reports the age
    of the oldest live pending row, `min(verify_requested_at) WHERE
    verified IS NULL AND storage_key IS NOT NULL AND deleted_at IS NULL`,
    alerting above **75 minutes**. The `storage_key IS NOT NULL` term is
    required: Postgres uses a partial index only when the query's WHERE
    implies the index predicate, and without it every run would scan the
    whole `attachments` table across tenants. The alert test runs `SET
    LOCAL enable_seqscan = off` in its transaction and then asserts an
    index scan on the partial index through `EXPLAIN`. Without that
    setting the planner picks a sequential scan on a small test table even
    when the index applies, so the test would flake or be weakened; with
    it, the test fails only when the predicate stops implying the index,
    the regression it exists to catch. Do not remove the setting. Why 75, not 15: a
    deploy stops the worker node after the 45 s Oban grace, and a verify
    cut there stays `executing` until `Oban.Plugins.Lifeline` rescues it
    (60 minutes, its default); a 15-minute alert would page on every
    deploy that interrupts a large verify. Cost: a file whose verify a
    deploy interrupted is unservable for up to about an hour.
    `verify_requested_at` is the ordering column because a move bumps
    `updated_at` and `inserted_at` is the first write, not the pending
    one. Index: `attachments (verify_requested_at) WHERE verified IS NULL
    AND storage_key IS NOT NULL`, shared with the re-enqueue below. The
    read spans tenants, so it runs on `Engram.Repo.Maintenance` as the
    `engram_maintenance` role (admitted by the table's `maintenance_all`
    policy), never on the app pool: under `engram_app` with no tenant set,
    RLS returns zero rows and the alert would never fire. The flag kill
    switch does not stop verify jobs; pending rows still resolve.
  - **Re-enqueue, then give up.** The same cron run pages, on the
    maintenance pool and from the same index, through every row with
    `verified IS NULL AND storage_key IS NOT NULL` (live or tombstone;
    tombstones block a rotation) whose `verify_requested_at` is older than
    75 minutes: keyset on `(verify_requested_at, id)`, pages of 100, until
    none are left or a 50-second time budget is spent (the next run, 5
    minutes later, continues). For each row it inserts a
    `VerifyAttachment` through Oban, **one `Oban.insert` per row**, which
    runs on `Engram.Repo` (the app pool; `oban_jobs` has no RLS), never on
    the maintenance pool. Not `insert_all`: the Basic engine's
    `insert_all_jobs/3` is a plain `insert_all` with `on_conflict:
    :nothing` and no unique check (`deps/oban/lib/oban/engines/basic.ex:91-96`,
    Oban 2.24.2), so it would duplicate live jobs and count them; each
    single insert's unique check is one probe on Oban's GIN index on
    `args`. Per page, the rows whose insert was not a unique conflict get
    **one bulk counter update**, a separate maintenance-pool statement
    `UPDATE attachments a SET verify_reenqueues = a.verify_reenqueues + 1,
    verify_requested_at = now() FROM unnest($ids, $keys) AS v(id, key)
    WHERE a.id = v.id AND a.storage_key = v.key AND a.verified IS NULL`:
    matching `storage_key` keeps a newer direct write
    (which reset the counter to 0) from inheriting the old version's
    count, and `verified IS NULL` keeps a just-decided row from being
    marked pending again. Crash point 16 covers the gap between the two.
    A row with `verify_reenqueues >= 3` gets a job with `give_up: true`
    instead (`>=`, because the bulk update also counts a give-up insert,
    so a give-up whose verdict missed leaves the row at 4) (same unique keys, so it conflicts with any live job).
    The give-up job sends one best-effort `HeadObject` (5 s timeout) on
    the pinned version to name the reason (`s3_forbidden` on 403,
    `s3_missing` on 404, `retries_exhausted` on anything else, including a
    failed HEAD, so the give-up never depends on S3 answering), then runs the verdict transaction above with
    `false` and that reason (a tombstone still takes the silent branch).
    The row then answers `410 blob_missing`, and a direct start for the
    path is refused until a server-route write replaces it. Why give up
    rather than retry forever: a pending row answers 503, which no client
    heals, and it blocks the user's DEK rotation.
    - **Throughput** (estimate, not measured): about 5 ms per row (one
      unique probe and insert), so a 50-second run handles about 10,000
      rows, and the 5-minute period about 120,000 rows an hour. Cost per
      run: one index read per page, one insert per eligible row, one bulk
      update per page.
    - **Stuck-row bound.** A cycle is the time from one counted
      re-enqueue to the next: `max(75 minutes, job lifetime)` plus up to
      one cron period (5 minutes). A row is given up after 4 cycles (the
      original job, then 3 counted re-enqueues). Up to 1 GB: 4 x 80 = 320
      minutes, about 5 hours 20 minutes. 80 GB with every attempt timing
      out: 4 x (225 + 5) = 920 minutes, about 15 hours 20 minutes. A
      backlog of N eligible rows adds `ceil(N / 10,000) - 1` cron periods
      per cycle: an outage that strands 10,000 rows is handled in one run
      per cycle; 100,000 rows add about 45 minutes per cycle. The 16-hour
      drain cap (section 4) covers the 80 GB bound with a backlog of up to
      about 10,000 rows; a larger outage can outlast it, after which the
      drain flag lapses and is set again by the next deferred acquire.
  - **What the user sees after a give-up, plainly.** A plugin uploader
    still holds the file: its heal re-uploads it through the server route,
    verified, at the cost of one re-upload. A web upload: the file shows
    as "upload failed, retry" in the web file view. If the tab that
    uploaded it is still open, it still holds the `File` and "retry"
    re-uploads it through the server route. Otherwise no device has the
    bytes, and the user has to add the file again. The S3 bytes may be
    fine, which is why the operator path below exists.
  - **Operator re-verify.** `Engram.Attachments.Verify.reverify/2`,
    taking `{:attachment, id}` or `{:user, user_id}` and options: a reason
    list (default `[:s3_forbidden, :s3_missing, :retries_exhausted]`; the
    real verdicts `open_failed` and `hash_mismatch` only with `force:
    true`). Callable from a remote console (`bin/engram rpc`) and wrapped
    by `mix engram.reverify_attachments --attachment ID | --user ID`, the
    same shape as `mix engram.rotate_user_dek`. It first runs
    `rotation_gate(user, nil)` with the users row `FOR SHARE` and refuses
    with `{:error, :rotation_in_progress}` while a rotation holds the
    lock; otherwise a row set pending mid-rotation would be rewrapped
    under it. A matching row whose `content_hash_key_version` differs from
    the current version (or is `NULL`) is not set pending: in the verdict
    lock order it gets `verify_failure = needs_reupload`, no seq, no
    event, and the task lists it as "needs re-upload" (the stale-key rule
    above). Only rows whose key version is current are re-verified. Per
    matching live F row with a current key version,
    in the verdict's lock order (vault `lock_seq!`, users `FOR SHARE`, row
    `FOR UPDATE`, re-checking `verified = false` and the reason): set
    `verified = NULL`, `verify_failure = NULL`, `verify_reenqueues = 0`,
    `verify_requested_at = now()`, and insert a `VerifyAttachment` in the
    same transaction. No seq and no event (a pending row is not
    announced); the verdict announces as usual. A heal that lands first
    simply replaces the row. Use after fixing the cause of an outage, for
    example a missing IAM permission (F11).
  - The uploader's own web view of a pending row shows it as
    "processing"; the plugin uploader already has the file locally. The
    plugin uploader records `serverHash = H` and the file's fnv hash from
    the complete response, exactly as `pushAttachment` records them today;
    without that record the heal proof below can never pass on the one
    device that holds the bytes.
  - New-build downloads through `download-targets` turn a per-item
    `blob_missing` or `verify_pending` into the same error objects
    `getAttachment` throws today (status 410 with `code: "blob_missing"`,
    or 503), so `isBlobMissing`, the `applyAttachmentChange` catch and the
    replay's skip path behave exactly as they do for `?raw=1`.
  - **The failed verify is announced.** The verdict transaction that sets
    `verified = false` also bumps the vault's change seq in its
    transaction, and after commit broadcasts an attachment upsert for the
    path carrying H and `blob_missing: true`, the way any attachment write
    does. Without it
    nothing reaches the uploader: it never downloads its own write (its
    echo is suppressed and its `serverHash` already equals H), so the one
    device that can heal would stay idle. New plugin builds check the
    `blob_missing` flag **first** in the WebSocket upsert handler, before
    the `pushing` echo skip, the recently-pushed skip (`files.has(path,
    "pushed")`, `ECHO_COOLDOWN_MS` = 5 s) and the hash skip
    (`serverHash === content_hash`), and route it into
    `handleBlobMissing(path, H, ...)`, the same entry point a 410 on
    download uses, with no doomed download. Otherwise the hash skip alone
    drops it on the uploader every time, since its `serverHash` is H.
    Seq-replay needs no change: its attachment rows go straight to
    `applyAttachmentChange`, which fetches, gets the 410 and enters
    `handleBlobMissing`; that covers an uploader that was offline when
    verify failed. **Shipped builds need no release:** they have no direct
    upload code, so they are never the uploader of a direct write. On
    other devices they hold no copy matching H (pending rows are never
    announced), so the hash skip does not fire: they download, get the
    410, fail the heal proof and park a visible issue, keeping any older
    local copy. When the uploader's heal lands, its server-route write
    broadcasts and they download it, which clears the issue. The web app: if the tab that uploaded still holds the
    `File`, it re-uploads through the server route on its own; otherwise
    the file shows as "upload failed, upload it again" in the web file
    view, because no browser holds the bytes.
  - **Who heals, exactly.** The plugin's existing absent-blob heal
    (`handleBlobMissing`, `plugin/src/sync.ts`, 410 `blob_missing`,
    #2159/#2160), unchanged: it re-uploads only when it can prove
    its local bytes are the row's bytes, meaning the synced state's
    `serverHash` (the server hash recorded at this device's last converge,
    for the uploader the H returned by its own complete) equals H **and**
    the local file still hashes to the fnv hash recorded with it. Any other
    device (an older copy, an edited copy, no copy) never uploads for this
    row; it parks a visible issue and keeps its local file untouched. The
    same per-row-hash attempt budget, per-pass cap and in-flight claim
    apply. This is the guard against the data-loss case: plugin attachment
    pushes carry no `base_hash` (last writer wins), so a device holding the
    previous version must not "heal" over a newer edit. Pending heals past
    the per-pass cap are drained by `drainPendingBlobHeals`, which already
    walks `blob_missing` issues, so no second category exists. Once the
    heal write lands the row is verified and the issue clears on the next
    listing.
  - **That re-upload goes through the server route, never direct.** The
    device holding the file is usually the uploader, on the same build with
    the same sealing bug, so a direct retry would loop (one full upload and
    one full verify read per cycle, forever). Every heal push (from
    `healMissingBlob`) goes to the server route (server-sealed, born
    verified), never direct: the single-request POST up to its 11 MB cap,
    the chunked `/api/attachment-uploads` parts route above it (section 8
    step 4), so no file size is stranded.
    The server enforces it too: direct start refuses, per file, any path
    whose live row has `verified = false` (only a direct write can set
    that), with `{error: "direct_refused_unverified", via: "server"}`, until
    a server-route write replaces the row and it is verified again. Direct
    complete checks it twice: before `CompleteMultipartUpload` (section 5
    step 3, step 2), which saves the S3 assembly, and **authoritatively
    inside `commit_txn` under the vault lock**, for direct builds only, as
    a terminal `{:error, :direct_refused_unverified}` (assembled drop).
    Placement matters: `commit_txn` reads `existing` (`attachments.ex:343`)
    under the path advisory lock but before `lock_seq!` (`:364`), and the
    verdict takes the vault row, not the path lock. So the refusal
    re-reads `verified` for `existing.id` right after `lock_seq!`; the
    vault lock serializes it with the verdict, which a check on the
    earlier read would miss (the quota lock sits in that window). The
    second check is what holds: a verdict can land between step 2 and the
    commit, and a retry of an assembled session skips step 2. Without it
    `own_write/2` writes (`blob_present?` is false for F) and the row goes
    F to P again, one more full verify and, if it fails, another heal
    attempt against the same per-hash budget.
  - New plugin builds send the heal push with `base_hash = H` through the
    server route's existing `base_hash` gate (`base_hash_gate/4` in
    `commit_row/8`). If another device wrote the path after the failed
    verify, the heal is a `409 version_conflict` and stops instead of
    overwriting that newer write (plugin pushes are otherwise last writer
    wins). Shipped builds heal without it, as today (#2159). A
    verify-failure counter tagged with the client version lets us catch a
    bad build.
  - The client sends the unkeyed `plaintext_digest`, a fingerprint of the
    file: it is redacted like the key (section 7) and never stored.
  - Rows get `content_hash_version` (1 = old, 2 = new). A byte-identical
    re-upload over a v1-hash row counts as one changed write. No backfill.
  - The v2 hash ships in every server write path (single-request, chunked,
    MCP) unconditionally and before the direct flag, through one shared
    function on the NIF. Otherwise each fallback from direct to the server
    route (section 8 step 4) flips the hash version and turns an unchanged
    file into a changed write and a broadcast to every device.

## 5. Upload protocol

All under `/api/attachment-uploads` (existing prefix, F1). Existing routes keep
working for the server route.

1. **`POST /api/attachment-uploads/direct`** `{uploads: [{client_upload_id,
   path, size_bytes, mime_type?, mtime, file_key, part_sha256: [..]}]}`, up to
   50 files and 64 MiB of sealed parts per call. Per file: the existing start
   checks (plan, size, quota with open sessions at declared sizes, executable
   blocklist, rotation gate, and the unverified-path refusal of section 4),
   wrap the key, `CreateMultipartUpload` with `ChecksumAlgorithm=SHA256`,
   presign one `UploadPart` URL per part with that part's ciphertext SHA-256
   **and its exact sealed length** (`part_bytes(n) + 28`) signed in.
   Response per file: `{upload_id, part_size, urls: [..], expires_at}` or a
   per-file refusal with the same status codes as today.
   - **Every direct upload is multipart, including one-part and 0-byte
     files.** There is no presigned `PutObject`. The last (here: only) part
     of an upload may be under 5 MiB, so a one-part upload of a 1 KB file is
     valid. Why: a presigned `PutObject` URL can be replayed until it
     expires, and in a versioned bucket (F6) each replay parks a new
     version for 90 days that no delete can remove without
     `s3:DeleteObjectVersion`. A replayed `UploadPart` only replaces the
     same part number, so nothing piles up; after complete or abort it
     returns `NoSuchUpload`. No object version exists until
     `CompleteMultipartUpload` succeeds, so an abandoned or rejected session
     is cleared by `AbortMultipartUpload` alone (sweep, terminal refusal,
     and the 7-day rule) and leaves no bytes behind. `Uploads.drop/3`'s
     unassembled branch also calls `delete_object` on the key after the
     abort (kept: it removes an object a crash left between
     `CompleteMultipartUpload` and the `assembled_at` write, section 5 step
     3); on a key with no version that writes only a delete marker, which
     the `expired_object_delete_marker` lifecycle rule removes (section 8
     step 3). Without that rule every abandoned or refused direct session
     would leave a permanent marker. Cost: two extra S3 requests per
     small file (section 11).
   - A 0-byte file is one part holding one 28-byte sealed segment (empty
     plaintext, index 0, count 1, final), not zero parts.
   - Open-session cap: today's 4 cannot hold one 50-file call. Direct
     sessions get their own count cap (default 200 per user, a product
     number), and their declared bytes count against the quota exactly as
     open sessions do today, so pending bytes never exceed the plan. The
     session row gets a `direct` boolean. The chunked route's count of 4
     (`@max_open_sessions` in `Uploads.check_capacity/3`) counts only
     server-route sessions (`direct = false`), and the direct cap only
     direct ones, so an open 50-file direct batch never makes a chunked
     fallback answer `too_many_uploads`. The pending-bytes sum stays over
     both. Start and part-urls sit behind the existing per-user rate
     limiter.
   - **Abort before fallback.** A client that gives up on a direct session
     first calls the existing `DELETE /api/attachment-uploads/:id`
     (`Uploads.abort/3`), whose drop runs `AbortMultipartUpload` for a
     direct session (or the assembled branch, step 3), so its declared bytes leave the quota before the
     fallback start counts them. Without that, a 1 GB fallback with 1.5 GB
     of headroom would see 2 GB pending and get a 402 the plugin shows as
     the upgrade card. Abort on a completed session is already a no-op, so
     an abort racing a complete that succeeded cannot touch the live row.
     If the abort itself fails (offline, or a read-only vault, where
     DELETE is a write), the 24 h sweep reclaims the session as before.
   - The batch is checked in one pass, not by looping today's `start/3`: one
     `fetch_existing` over all `path_hmac`s, one `settle`, one capacity sum,
     one advisory lock, one multi-row insert, and the S3 CreateMultipartUpload
     calls run concurrently (bounded). Looping would cost about 150 queries
     and 50 sequential S3 round trips (about 1.5 s) per 50-file call.
   - `client_upload_id` is a client UUIDv4 and becomes `upload_id`, because
     segment AAD binds the upload id and the client seals before it can PUT.
     **It is never the storage key.** The storage key comes from a server
     UUID (`Storage.object_key(user, vault, server_id)`). Reason (F12): a
     completed session row is deleted after 24 h, so a client that retries
     an old id would pass the unique index, PUT over the live attachment's
     object and, on abort, delete it.
   - Start is idempotent per `client_upload_id`: a retry with the same id,
     path, size and key (compared after unwrapping, constant time) returns
     the same *open* session with fresh URLs. Any other reuse is 409. Without
     this a lost start response leaks a session that holds quota and a cap
     slot for 24 h. A retry that finds the session **assembled** (S3 done,
     not committed) gets `{upload_id, assembled: true}` and no URL: the
     multipart upload no longer exists, so a part PUT would get
     `NoSuchUpload`; the client goes straight to complete, which commits
     from the marker (step 3). A retry that finds the session already completed gets
     the committed row, as a retried complete does (`committed/3`), and
     **never a URL**: its storage key is now the live row's object, and a
     new multipart upload completed on that key would write a new current
     version over it. The lookup is scoped to user and vault (`Uploads.fetch/3`); an
     id held by another tenant's session is a plain 409.
   - The client seals, hashes and keeps the sealed bytes until they are PUT
     (a re-seal draws a new random nonce, so it would not match the signed
     checksum). That is why a call is bounded by sealed bytes (64 MiB), not
     only by file count: 50 files of 8 MiB would be 400 MiB in memory on a
     phone. A large file is sealed in batches: `part_sha256` covers the first
     N parts, and **`POST /api/attachment-uploads/:id/part-urls`**
     `{parts: [{n, sha256}]}` presigns the rest. A client that lost its
     sealed bytes re-seals and asks `part-urls` with the new digest.
   - `part-urls` bumps the session's `updated_at`. Part PUTs go to S3, which
     the sweep cannot see (F12), so this is what keeps a long upload alive;
     a 10-minute TTL forces at least one call per 10 minutes of upload.
     `part-urls` has the same 64 MiB-per-call bound and refuses a session
     that is not open (open = `assembled_at` and `completed_at` both null),
     and one older than 6 days: the bucket's abort-incomplete-multipart
     rule (F6) kills any multipart upload 7 days after initiation, however
     active, so a session cannot outlive it. A refused upload that old
     restarts as a new session.
   - The sweep's drop of a direct session is `AbortMultipartUpload` on its
     multipart id, or for a session already assembled at complete, the
     assembled branch of `Uploads.drop/3` (step 3 below).
2. **PUT** each sealed part (`UploadPart`) to its URL with `x-amz-checksum-sha256`. URL TTL
   10 minutes. A failed PUT re-asks `part-urls` for that part. The signed
   length is what bounds abuse: without it a client could declare 1 KB and
   store 5 GiB per part, 10,000 parts per upload, uncounted until the sweep
   or the 7-day rule.
3. **`POST /api/attachment-uploads/complete`** `{uploads: [{upload_id,
   plaintext_digest}]}`, up to 50 uploads **and at most 10,000 parts in
   total** per call (so at most 10 `ListParts` pages per request; a client
   splits a batch that is over either cap, and an over-cap call is a 413
   before any S3 call). No client ETags: the server takes them from
   `ListParts`. Per upload, in this order:
   1. `ListParts` (paged, 1,000 parts per page); every part's size equals
      `part_bytes(n) + 28`; the sum equals the expected sealed size.
   2. **Every commit gate, before S3 completes:** the quota re-check, the
      rotation gate against the session's `dek_version`, the vault's write
      level (read-only), the `dek_version` match, and the unverified-path
      refusal (live row `verified = false`, section 4). Then the
      **identical check**: the server already has the digest, so it computes
      H here; if the live row holds H with the same mime type and
      `blob_present?/1` holds (a pending or verified row), the session is
      completed onto the live row (`adopt/4`'s session update) and only
      then is the multipart upload aborted, best effort (the 24 h expiry
      of that completed session repeats the abort for a direct session
      that never assembled; `NoSuchUpload` counts as done). No object version
      is written, no seq, no event, no new job: the live row's own job (if
      pending) decides for both. The response is the live row, so the
      uploader records `serverHash = H`. Without this check the duplicate
      would be assembled first and `adopt/4`'s `delete_object` would park
      its bytes as a noncurrent version for 90 days, outside the quota.
      Refusals split by whether a retry can succeed:
      - **Retryable, session and multipart upload kept:** `409
        rotation_in_progress`, a `dek_version` mismatch (the rotation's
        `attachment_uploads` sweep rewraps the session and the retry
        re-reads it), a `429` from `shed_on_bound`, a transient database
        or S3 error, and missing parts (`{missing_parts: [..]}`, the
        chunked route's answer; the client PUTs them and completes again).
        The client retries complete; only its abort (DELETE), the 24 h
        sweep or the 7-day lifecycle rule ever run `AbortMultipartUpload`
        for these. Aborting here would make every complete that lands
        during a DEK rotation re-upload every part (up to 10,000 parts,
        80 GB).
      - **Terminal, session dropped (`Uploads.drop/3`, which aborts the
        multipart upload, so no version is written):** quota
        `storage_cap_reached` (402, as the chunked route's `refuse/4` does
        today: the bytes do not fit, and a retry of the same file cannot
        change that), `403 read_only_vault`, `direct_refused_unverified`,
        and any part whose size is not `part_bytes(n) + 28` or a sum that
        is not the expected sealed size (a client bug; S3's signed length
        makes it unreachable for an honest client).
   3. `CompleteMultipartUpload` with each part's ETag and `ChecksumSHA256`,
      then record `assembled_at` and the returned `x-amz-version-id` on the
      session row: the chunked route's existing marker
      (`Uploads.assemble/3`, ungated by the rotation lock), not a new one.
      These are two steps, so a crash can fall between them: a retry that
      finds no `assembled_at` and gets `NoSuchUpload` from `ListParts`
      sends `HeadObject` on the session's storage key (unique per session,
      section 5 step 1, so no other writer can have put it there). A 200
      whose `Content-Length` equals the expected sealed size means S3
      finished: record `assembled_at` and the HEAD's version id, then go to
      step 4. A 404 means the upload was aborted (sweep or the 7-day rule):
      drop the session as terminal; the client restarts the file.
   4. The existing shared commit (`commit_row/8`: quota re-check, rotation
      gate, `dek_version FOR SHARE`, idempotent `completed_at`, and for a
      direct build the authoritative F refusal after `lock_seq!`,
      section 4), storing `storage_version_id`, `verified: nil`,
      `verify_requested_at`, `verify_reenqueues = 0` and `verify_failure
      = NULL` on the row, and
      inserting the `VerifyAttachment` job in the same transaction
      (section 4). No broadcast here (section 4). A `{:unchanged, live}`
      from `own_write/2` (a concurrent identical write that landed after
      step 2) takes `adopt/4` and enqueues nothing.
   A retried complete on a session with `assembled_at` set skips steps 1-3
   and goes straight to step 4, so a refusal or crash between S3 and the
   commit is retryable instead of meeting `NoSuchUpload`. Step 4's
   refusals split as in step 2: retryable ones keep the assembled session;
   terminal ones drop it through the existing assembled branch of
   `Uploads.drop/3`, which deletes the object unless a row references the
   key. In the versioned bucket that delete leaves the bytes as a
   noncurrent version for 90 days (F6). That case is bounded: only a
   terminal refusal that arises between step 2 and step 4 (a concurrent
   write filling the quota, the vault turning read-only, a failed verdict
   landing on the live row) or an abandoned
   assembled session reaches it, and its size is at most the declared
   size, already counted against the quota while the session was open.
   No read-back on the request path. A complete that fails with a
   transport error is retried first (complete is idempotent,
   `committed/3`); the client aborts and falls back only after that, so a
   complete that actually succeeded is never followed by a second,
   server-route write of the same file. A complete retry answered `404`
   (the session completed and its row was since overwritten or deleted,
   so `committed/3` finds no row at that key, or the session row expired)
   is **not** a fallback trigger: the client treats the upload as done and
   lets the next sync pass compare the path, so it never writes its file
   over a newer write. The S3 calls of one batch run concurrently
   (bounded); each commit keeps its per-path lock.
   - F10: the S3 adapter builds CreateMultipartUpload, ListParts and
     CompleteMultipartUpload with checksums itself (raw `ExAws.Operation.S3`
     plus its own parsers), and presigning extends the existing
     `Storage.sign_url/2` with method, signed headers and `version_id`,
     rather than adding a second presign helper.

First sync of 1,000 small images: 20 start calls, 1,000 client `UploadPart`
PUTs, 20 complete calls, zero attachment bytes through Phoenix. Server-side
S3 calls: 1,000 each of Create, ListParts and Complete (cost in section 11).

Part size stays 8 MiB (fits mobile memory, 80 GB file ceiling). The rule
lives in `engram_core` as a function of `size_bytes` (`max(1, ceil(size /
8 MiB))` parts, so 0 bytes is one part) so a later change is one edit, and
it never touches the hash (`HASH_CHUNK` is its own constant, section 4). `Uploads.part_bytes/2`, `check_part/3`, the `part_count` division in
`start/3` and the segment range math in `Attachments.segment_stream` are
repointed to it in the same change.

## 6. Download protocol

- **Who may call the direct endpoints** (start, part-urls, complete,
  download-targets): every credential that may write attachments through
  the server route today, meaning the web session, the plugin device
  token and API keys (the plugin still supports API-key sign-in,
  `plugin/src/auth.ts:72-97`, `settings.apiKey`). Only third-party OAuth
  grants (MCP agents) are refused, with 403: an agent cannot run the
  client crypto, and it keeps the server route, which never hands out a
  file key. An API key could already read every file's plaintext through
  `?raw=1`, so handing it file keys grants nothing new. Mechanism: the
  existing `require_session_allow_plugin` pipeline (`RequireSession,
  allow_api_key: true, allow_device_token: true`, which rejects OAuth
  grants), reused rather than adding a new one.
  - The socket advertises `direct_attachments` only on connections whose
    credential the direct routes accept, so a client is not told to use a
    route that will refuse it. As a second guard, clients treat a 403 from
    any direct route as a fallback trigger (section 8 step 4), not as a
    sync failure, **except** `403 read_only_vault`: the server route
    refuses that too, so it stays the terminal refusal it is today, with
    no fallback attempt.
  - `download-targets` only reads, so it joins `@read_only_posts` in
    `EngramWeb.ReadOnlyRoutes` (the one list `VaultPlug` consults).
    Otherwise every POST counts as a write, and a read-level key or a
    read-only vault would get a 403 on every download and always fall
    back. Start, part-urls, complete and the abort DELETE stay writes.
- **`POST /api/attachments/download-targets`** `{paths: [..]}` or `{ids:
  [..]}`, up to 100. Per v2 row: `{url, file_key, upload_id, segment_size,
  segment_count, size_bytes, content_hash, mime_type, mtime, updated_at}`.
  - `url` is a presigned GET pinned to the row's `storage_version_id`, TTL 10
    minutes. Pinning fixes the known gap where an overwrite kills an
    in-progress download: the old version stays readable until it expires
    (90-day noncurrent rule, F6), so a download that started keeps working.
    Tradeoff: a deleted file stays fetchable for at most the URL TTL by
    whoever already holds that URL and key.
  - The version id is stored by **every write path**, never looked up per
    request: direct complete takes it from `CompleteMultipartUpload`, the
    chunked server route from its own complete, and the single-request
    route and MCP writes from the `PutObject` response (`x-amz-version-id`).
    A HEAD per row would be 100 S3 calls per 100-path request. Only a row
    written before the column existed gets one HEAD the first time it is
    served, and the id is saved.
  - Rows come from `Attachments.scoped_live`: a deleted or foreign row is a
    per-item 404 with no URL and no key.
  - v1 rows (whole-file seal) answer `{via: "server"}`, and the client uses
    `GET ?raw=1` as today. Section 8 retires them.
- The client fetches, opens segments in `engram_core` + WebCrypto, and checks
  the reader rules. `Range` maps to whole segments
  (`i * (segment_size + 28)`).
- **Resume and expiry.** A presigned GET lives 10 minutes, and S3 can also
  403 it earlier (the `signatureAge` deny, or task-role credentials near
  rotation). The client never reuses a link past its `expires_at`: a
  resumed or Range download, or any GET that gets a 403, first re-asks
  `download-targets` for that path. If the fresh answer has the same
  `storage_version_id` and `upload_id`, it continues from the next whole
  segment. If either differs (the file changed meanwhile), it discards the
  partial download and restarts the file from segment 0 on purpose, rather
  than splicing segments of two versions (which the AAD would reject
  anyway, as a reader-rule error).
- **Downloads never write the vault file until the whole file opened.**
  Segments are written to a temp file outside the synced tree (the
  plugin's own data folder, which its vault watcher ignores; in the web
  app, memory or a blob). Only after the final segment opens and the
  reader rules pass is the vault file replaced, through the same write the
  current download path uses, so its own-write suppression still applies
  and the watcher does not see the download as a local edit. A failure at
  any segment deletes the temp file and leaves the old local file as it
  was. The plugin's vault-switch fence (`vaultFence`) is checked again
  right before placing, as the current download path does, so a download
  that outlives a vault switch places nothing. This also covers a `verified = nil` row that later fails verify,
  and an overwrite during a download (the pinned version finishes and is
  placed, then the newer change is applied as its own download).
- Web viewer: images and PDFs already go through `getBlob`, so they decrypt
  into a blob URL. Video/audio streaming via a Service Worker is out of scope.

## 7. Boundary hardening (all required before the flag goes on)

- Responses carrying `file_key` or presigned URLs: `Cache-Control: no-store`,
  never logged, never in error bodies, never in telemetry metadata. Concretely
  (F13): add `file_key` and `plaintext_digest` to Phoenix `filter_parameters`
  (the start request carries the raw file key in its params), a Logger filter
  on `X-Amz-Signature`, and the same keys in the backend Sentry scrubber.
- Sentry: scrub `X-Amz-*` query strings and `file_key` in `beforeSend` and
  breadcrumbs (web) and the plugin's error reporter. Web sets
  `Referrer-Policy: no-referrer`. Clients use `fetch`, never navigation, for
  S3 URLs.
- Bucket (engram-infra): CORS allowing only `https://app.engram.page`,
  `app://obsidian.md`, `capacitor://localhost` and `http://localhost`.
  `app://obsidian.md` is desktop Obsidian (Electron). The last two are the
  Obsidian mobile app: the plugin runs inside it, and it is a Capacitor
  shell whose web view sends `Origin: capacitor://localhost` on iOS and
  `http://localhost` on Android. The plugin's `requestUrl` bypasses CORS,
  but any plugin call that uses `fetch` (for example a streamed or Range
  download, which `requestUrl` buffers whole) is a CORS request from that
  origin. CORS grants no access by itself: every S3 request still needs a
  presigned URL. Verify each runtime's real `Origin` on staging (section 10).
  Methods `GET, PUT, HEAD`, `AllowedHeaders` `x-amz-checksum-sha256,
  content-type, range`. No `ExposeHeaders` (the server reads ETags from
  ListParts). Bucket policy: deny `aws:SecureTransport = false`; deny
  `s3:signatureAge > 600000` **only on `Resource:
  arn:aws:s3:::<bucket>/*/*/objects/*`**, the attachment keys
  (`Storage.object_key/3` = `<user>/<vault>/objects/<id>`). Export links
  under `exports/` are signed for 1 h (`Accounts.Export`,
  `@download_url_ttl_seconds 3_600`) and stay outside the deny, as do
  `revisions/` keys (all UUID segments, never `objects`). Keep Block Public
  Access and SSE-S3 under our layer.
- The ECS task role that signs URLs gains `s3:GetObjectVersion` and
  `s3:ListMultipartUploadParts` (F11); without them every pinned GET and
  every ListParts is a 403. A presigned URL is already pinned to one key and
  method by its signature. If narrower scope is wanted, the same
  `*/*/objects/*` resource pattern can bound these two actions to
  attachment keys. The role is **not** granted `s3:DeleteObjectVersion`:
  that would let a compromised task erase the version history that is our
  delete recovery.
- Quota abuse: declared sizes count at start (as today); S3 rejects any body
  not matching the signed checksum and signed length; complete re-verifies
  sizes; the 24 h sweep and 7-day lifecycle rule abort the rest. Without a
  URL there is no write. Because every direct upload is multipart (section
  5), a replayed part URL overwrites the same part, and an abandoned or
  rejected session is aborted with no object version, and a duplicate of
  the live row's bytes is adopted before S3 assembles it (section 5 step
  3), so direct-upload bytes park as noncurrent versions only when a
  terminal refusal lands between the pre-S3 gates and the commit, or an
  assembled session is abandoned: at most the declared size, counted
  against the quota while open, for 90 days. Every other version a direct
  client can create is a completed write, which passes every complete
  check and counts as a normal changed write. A CloudWatch alarm on the bucket's noncurrent
  bytes stays as a backstop.
- Server route stays for MCP agents, API keys and self-host database storage
  (cannot presign, F1 in the chunked doc). Self-host MinIO gets direct mode.
  The server route may keep `PutObject` for its own writes: it hands out no
  URL, so there is nothing to replay.

## 8. Rollout

1. `engram_core`: framing, AAD, reader rules, part-size rule, plaintext
   digest; golden vectors generated from today's `SegmentedCipher` so client
   and server output are byte-identical. `SegmentedCipher` repointed to it.
   The v2 hash goes live in every server write path here, before any flag,
   and the single-request route (and MCP writes) start writing v2 rows
   segmented by the same part-size rule, one segment per 8 MiB, so a 10 MB
   file is two segments and the `i * (segment_size + 28)` Range math holds
   for every row. A 0-byte file is one 28-byte sealed segment. From here
   there is one row format, and no new v1 rows appear (F14). Every server
   write stores `storage_version_id` (section 6).
2. Backend: direct start/part-urls/complete, download-targets,
   `content_hash_version`, socket feature flag `direct_attachments`, kill
   switch. Pre-built rollback PR per the flag rule. **Kill switch
   semantics:** with the flag off, direct start refuses every file with
   `{via: "server"}` and download-targets answers every row `{via:
   "server"}` (the server reads v2 rows itself). `part-urls` and `complete`
   stay open for sessions already started, so in-flight uploads finish
   instead of orphaning; whatever is not finished is aborted by the 24 h
   sweep as usual.
3. Infra: CORS, bucket policy, task role scope (staging first), and an
   `expiration { expired_object_delete_marker = true }` block in the
   attachments bucket's `expire-noncurrent-versions` rule (no tag filter,
   which that setting does not allow), so the delete markers that
   `Uploads.drop/3` writes over never-assembled keys are removed once no
   version sits under them.
4. Web, then plugin. In the same step, before direct goes on for it, the
   plugin implements the existing chunked `/api/attachment-uploads` parts
   route (server-sealed), which also closes F2 with the flag off. Each
   client falls back to the server route when the flag is off or not
   advertised, a direct call fails with a transport error, a direct route
   answers 403 other than `read_only_vault` (for example a credential it
   does not accept), or start refuses a path as
   `direct_refused_unverified` (section 4), or start, `part-urls` or the
   complete of an unassembled session answers `503 rotation_in_progress`
   (the rotation drain, section 4; a session S3 already assembled retries
   complete instead). Before falling back after a
   successful start the client aborts the direct session (section 5,
   "Abort before fallback"). `409 rotation_in_progress` on start or
   complete (a rotation holds the lock) is not a fallback trigger: the
   server route is refused by the same lock, so the client keeps the session and retries after the backoff it
   uses today (the session's wrapped key is rewrapped by the rotation's
   `attachment_uploads` sweep, and the client's plaintext file key does
   not change). A retried complete after S3 already assembled goes
   straight to the commit (`assembled_at`, section 5 step 3). The fallback
   for a file over 11 MB is always the chunked parts route, never the
   single-request POST (`JSON_BODY_MAX_BYTES`, `plugin/src/api.ts`), so
   no file size is left without a working route.
5. Staging soak, then prod flag on.
6. Later: an Oban job re-seals v1 rows to v2 (server reads each once) so every
   download goes direct; then the `{via: "server"}` branch goes. The re-seal
   keeps `content_hash` and its version and sends no broadcast: a changed
   hash makes every device re-download that file, which across a vault is
   one download per attachment per device.

## 9. Not in scope

- E2E (server cannot read files): wrap the client-generated file key to a
  user/device public key instead of the DEK. This design keeps that a key
  wrap change, not a protocol change. Breaks server-side features that read
  attachments (indexing, MCP reads).
- CloudFront with signed URLs in front of downloads: cheaper egress and edge
  caching at scale; needs a signing key pair and spend. Revisit once direct
  downloads are live and egress is measured.

## 10. Tests that must exist

- Golden vectors: a part sealed in WASM opens in the NIF and vice versa; a
  swapped, duplicated, truncated or trailing segment fails in both. The
  digest vectors cover 0 bytes (`chunk_count` 0), exactly 8 MiB, and 8 MiB
  plus one byte, and stay equal when the part-size constant is changed in
  the test.
- 0-byte file through both routes: one part, one 28-byte segment, opens to
  empty, same `content_hash`.
- Multipart only: a replayed part URL after complete gets `NoSuchUpload`;
  an abandoned session after the sweep leaves no object *Version* on the
  key (`ListObjectVersions` returns no `Version` entry; a lone
  `DeleteMarker` is expected, and on staging the lifecycle rule removes
  it within its run).
- Complete refuses terminally, dropping the session and leaving no object
  version: wrong part size, sum mismatch, foreign upload id, over quota,
  read-only vault, a live row with `verified = false`, more than 10,000
  parts in one call (413 before any S3 call).
- Complete refuses retryably, keeping the session and the multipart
  upload: a missing part, then the part is PUT and the retry completes
  without re-uploading the other parts; a rotation mid-flight (`409`),
  then the retry after the rotation completes, and `ListParts` still
  works.
- Identical direct upload: a direct complete whose H equals the live
  (pending or verified) row's is adopted with no `CompleteMultipartUpload`,
  no new object version, no seq, no job.
- Every write sets `verified`: a single-request write, a chunked write, an
  MCP write and a heal over a `nil` row and over a `false` row all end
  `verified = true` with `verify_requested_at` null and serve; the old
  job then changes nothing.
- Verdict after delete: delete the path while pending; a `true` and a
  `false` verdict each set `verified` on the tombstone, bump no seq and
  send no event; a restore then serves (true) or answers 410 (false).
- Verdict announce order: a peer that receives the verdict's upsert and
  GETs immediately gets 200, never 503 (the broadcast runs after commit).
- Crash after `CompleteMultipartUpload`: kill the complete between S3 and
  the `assembled_at` write; the retry gets `NoSuchUpload`, HEADs the key,
  records the marker and commits. With the object absent, the session is
  dropped and the client restarts.
- Transactional enqueue: a direct complete whose transaction rolls back
  leaves no `VerifyAttachment` job; one that commits always has one.
- Start retry on an assembled session returns `assembled: true` and no
  URL; `part-urls` on it is refused.
- Start: a retried `client_upload_id` with the same params returns the same
  session; one with other params is 409; an id whose session expired after
  completing never touches the live attachment's object.
- Staging, per runtime (web, desktop Obsidian `app://obsidian.md`, mobile
  Obsidian on iOS and Android, plugin `requestUrl`): a PUT whose
  body is longer or shorter than the signed length is rejected by S3.
- `VerifyAttachment`: a part sealed with the wrong key or index marks the
  row unverified, and the next upload of the same bytes is a changed write.
  A job for a broken write whose row was overwritten by a good write before
  it ran changes nothing on the new row. An unverified row gets no URL.
- Start retry on a completed session returns the committed row and no URL.
- Unverified loop break: a direct write fails verify; the next direct start
  for that path is refused `direct_refused_unverified`; the client uploads
  through the server route; the row ends `verified = true` and direct start
  for that path is accepted again. Repeated for a 20 MB file from the
  plugin: the fallback goes through the chunked parts route and verifies.
- Failed verify keeps the claimed hash: the row keeps H with `verified =
  false`, and an identical-hash upload over it is a write, not an adopt.
- Heal predicate: two plugin devices, one holding the previous version and
  one holding the uploaded bytes (recorded `serverHash` = H). Only the
  second re-uploads; the row ends verified with the new bytes; the first
  never uploads and keeps its file.
- Server download route on an unverified row: `?raw=1` and MCP reads
  answer `410 blob_missing` (`reason: unverified`) before any body byte,
  and download-targets answers the same per item.
- Shipped plugin heals: a plugin build from current `main`, flag off,
  heals a `verified = false` row it uploaded (410 then the existing heal
  through the single-request route).
- Failed verify is announced: the uploader device makes no download; verify
  fails inside the 5 s echo window with the uploader's `serverHash` equal
  to H; the upsert flagged `blob_missing` still reaches `handleBlobMissing`
  and the heal push lands within one sync pass, with no restart.
- Verified write is announced: a second device on a build from current
  `main`, online at complete, receives nothing at complete and lands the
  file once verify passes, with no restart. A seq-replay that met the row
  while pending fetches it on the next catch-up.
- Assembled retry: a rotation starts between `CompleteMultipartUpload` and
  the commit; the retried complete commits. If the client aborts instead,
  `ListObjectVersions` shows no current version on the key. A gate refusal
  before S3 complete leaves no version at all.
- Oldest-pending alert fires on a stalled verify queue (over 75 minutes), run as
  `engram_maintenance` against rows of two tenants (it reads both), and
  ignores tombstones.
- One adoption rule: an identical-hash upload over a `verified = false`
  row whose object exists rewrites the row and leaves it verified, both on
  the pre-lock path (`identical_or_changed/4`) and on the concurrent locked
  path (`own_write/2` via `verify_blob`), and no HEAD is made for it.
- Verify job and rotation: complete a direct upload, start a DEK
  rotation: the acquire returns `:verify_pending` and the rotation job
  snoozes; run the verify job: the row ends `true`, never `false`; the
  rotation then starts. A transient S3 error retries the job. A direct
  commit racing the acquire: either the commit is refused
  `rotation_in_progress` or the acquire sees its pending row.
- Stuck pending row: discard the job, age the row past 75 minutes, run
  the cron: a job is re-enqueued (a second run while it is pending is a
  unique conflict, no count); after 3 counted re-enqueues the `give_up`
  job sets F, announces `blob_missing`, and direct start is refused.
- Verdict vs restore: delete during pending, restore while the job holds
  its locked read; the verdict takes the branch the committed state
  shows, and the row never ends live pending with no job.
- Verdict on a GC'd tombstone: clear `storage_key` as `AttachmentBlobGC`
  does, run the job: no write, the job ends.
- Key presence: a direct complete's row is `verified = nil` with a job
  (asserted on the row, not through a reader that treats nil as passed).
- F refusal on the assembled path: a verdict sets F after step 2; the
  retried complete of the assembled session is refused
  `direct_refused_unverified` after `lock_seq!` and the row stays F. Also
  with the verdict committing while the complete waits on the quota lock
  (between the `existing` read and `lock_seq!`): still refused.
- Move and restore of a pending row emit their events; a peer's 503 is
  dropped and the file lands at the verdict.
- Verify retry bound: for a file up to 1 GB, a job that raises on every
  attempt (S3 403) reaches `discarded` within 75 minutes of its insert.
- Unique per row version: a cron run while the original job is
  `retryable` and older than 60 s is a unique conflict and counts
  nothing; `Engram.Jobs.unique/2` returns the registered policy for
  `VerifyAttachment`.
- Give-up reason and re-verify: force an S3 403 until give-up; the row is
  F with `verify_failure = s3_forbidden`; fix the permission and run
  `reverify({:attachment, id})`; the row ends `true` and is announced.
  `reverify` skips `hash_mismatch` rows without `force: true`.
- Counter update: a direct write lands between the cron's read and its
  counter update; the new row keeps `verify_reenqueues = 0`. A row
  decided in that window is not set pending again.
- Rotation drain: keep one direct upload pending per minute for 15
  minutes while a rotation is requested; after 10 minutes direct start
  and complete answer 503 `rotation_in_progress`, the pending rows drain,
  and the rotation starts. A `dek_rotation_requested_at` older than 16
  hours does not refuse anything.
- Alert query plan: with `SET LOCAL enable_seqscan = off`, `EXPLAIN` of
  the alert and re-enqueue queries shows an index scan on the
  `verify_requested_at` partial index.
- Stale key, never verified: rotate the DEK, then run `reverify(force:
  true)` on a `hash_mismatch` row: it stays F with `verify_failure =
  needs_reupload`, no seq, no event, listed as "needs re-upload", and no
  S3 read is made. The same for a given-up row (`s3_forbidden`). For a
  pending row whose rotation ran after the drain cap lapsed, the job sets
  F `needs_reupload` with only the `blob_missing` announce (no servable
  upsert), and the uploader's heal lands through the server route. In no
  case does a stale-key row end `true`. `reverify` during a rotation
  returns `rotation_in_progress` and changes nothing.
- Drain fallback: with the drain on, direct start, `part-urls` and the
  complete of an unassembled session answer 503 and the client aborts and
  writes through the server route; an assembled session retries complete
  and commits once the rotation is done.
- Give-up selector: a row at `verify_reenqueues = 4` whose give-up missed
  gets another give-up job, not a normal verify.
- Key version on write: every write path stores the `dek_version` it
  hashed under; a job whose row's version equals the current one and
  whose hash differs still sets `hash_mismatch`.
- Cron paging: 250 eligible rows, one run: all 250 get a job, each page
  issues one counter update, and a second run while the jobs are live
  counts nothing.
- Snooze cap: a job whose unwrap fails every time snoozes 10 times, then
  spends its attempts and is `discarded`; the cron then counts it.
- Timeout: `timeout/1` is 2 minutes + 15 s per GB of `size_bytes`.
- Abort before fallback: start direct for a 1 GB file with 1.5 GB of
  headroom, fail a PUT, fall back: the chunked start is accepted. With a
  50-file direct batch open, a chunked start is not `too_many_uploads`.
- Complete transport error: the client retries complete, and a complete
  that had succeeded produces no second write.
- Read-only: a read-level API key gets download targets; a direct start
  in a read-only vault is `403 read_only_vault` with no fallback attempt.
- Temp-file download: segment 3 of 5 fails to open and the old local file
  is unchanged; no temp file is synced as a vault file; a vault switch
  during the download places nothing.
- Pending rows: a direct row with `verified = nil` answers `503
  verify_pending` on `?raw=1` and download-targets; a shipped plugin build
  that met it drops that event (no build retries a failed pull) and lands
  the file through the verdict's broadcast or, if it was offline, the
  next seq-replay, which meets the verdict's higher seq. Existing
  rows read as verified after the migration.
- Token surfaces: an OAuth grant gets 403 from start, part-urls, complete
  and download-targets and is not advertised `direct_attachments`; the web
  session, the plugin device token and an API key get through.
- 403 fallback: a plugin whose direct call gets a 403 with the flag on
  syncs the attachment through the server route.
- Download resume: a Range resume after the link expired re-asks
  download-targets; same version continues, a changed version restarts
  from segment 0.
- Kill switch: with the flag off, start refuses and download-targets says
  `via: server`, while an already-open session still gets part-urls and
  completes.
- Every write path (single-request, chunked, MCP, direct) stores
  `storage_version_id`; only a pre-column row triggers a HEAD.
- Staging bucket policy: an attachment GET URL 11 minutes old is denied; an
  export URL 30 minutes old still downloads.
- Download target for a foreign or deleted path is 404 and leaks no URL.
- Log and Sentry capture tests: no `file_key`, no `plaintext_digest`, no
  `X-Amz-Signature`.
- Same file through the server route and the direct route yields the same
  `content_hash`.

## 11. Cost (estimates, not verified against the bill)

us-east-1 list prices: PUT/COPY/POST/LIST $0.005 per 1,000 requests,
GET/HEAD $0.0004 per 1,000, internet egress $0.09/GB (first 10 TB), ALB
about $0.008 per GB processed (one LCU-hour per GB). S3 to ECS goes through
the gateway endpoint (`network.tf`), so it has no transfer charge.

| Case | Today (server route) | Direct |
|---|---|---|
| First sync, 1,000 small files | about 1,000 PutObject = $0.005 | Create + UploadPart + ListParts + Complete = 4,000 requests = $0.020, plus 1,000 verify GETs = $0.0004 |
| One 1 GB file (128 parts) | about 130 requests plus the complete read-back (F4, 128 GETs) | about 131 requests = $0.0007, plus 128 verify GETs = $0.00005 |
| Download egress, per GB | ECS to ALB to internet: $0.09 + about $0.008 ALB | S3 to internet: $0.09 |
| Upload ingress, per GB | free, plus about $0.008 ALB | free |

- Requests: direct adds about $0.015 per 1,000 small files (the two extra
  multipart calls plus ListParts). At 1M new files a day that is about $15
  a day.
- Egress is about the same either way. The saving is Fargate CPU and memory
  (no attachment bytes, no AES on the request path) and the ALB bytes,
  neither measured yet.
- `VerifyAttachment` adds one GET per 8 MiB and about 1 ms of CPU per MB on
  the worker; the read-back at complete it replaces cost the same reads on
  the request path.
- The later v1 re-seal (section 8 step 6) reads and rewrites each v1 row
  once: count the rows and batch it behind a rate limit before scheduling.

## 12. Upload state machine

States, per path (rows) and per direct session (sessions). V = live row,
`verified = true`; P = live row, `verified = nil` (pending); F = live row,
`verified = false`; D = tombstone (`deleted_at` set; keeps its
`storage_key` and its `verified`). SO = direct session open (neither
`assembled_at` nor `completed_at`); SA = assembled, not committed; SC =
completed. Each cell: resulting state; event emitted (always after the
transaction commits); what the client sees. "None" = no broadcast. A dash
means the event cannot reach that state, with the reason. "Same H" means
the incoming `content_hash` and mime type equal the live row's.

| Start | Direct start | Part PUT | Complete | Server-route write | Heal re-upload | Move | Delete | Restore | Key rotation | Verify pass | Verify fail | Sweep and cron |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| No row | SO, declared size held in quota; none; URLs | dash: no URL without a session | dash: unknown id, 404 | V; upsert; peers download | dash: a heal needs a 410 row | dash: nothing to move | no seq; none; `absent` | dash: no tombstone | starts; nothing here | dash: no job without a row | dash | nothing |
| V | SO; none; URLs | dash: rows take no PUT | same H: adopt before S3, V unchanged, no seq; none; live row. Else P (new key, `verify_reenqueues = 0`, job in the txn); none; uploader gets `pending`, peers nothing yet | same H with blob: unchanged; none. Else V (new key); upsert; peers download | only for a missing blob (#2159): V; upsert | V at the new path; move; peers rename | D (`true`); delete; peers delete | dash: restore targets tombstones | starts; rewrap, stays V; none (`content_hash` stays on the old key, Known gaps) | stale job: the locked read finds no `verified IS NULL` row, ends | same as pass | dash |
| P | SO (only F refuses); none; URLs | dash | same H: adopt onto P, no job (P's job decides); none; uploader records H. Else P' (new key, new job; old job's locked read misses); none | same H: HEAD, unchanged, stays P; none; client records H. Else V (`put_new` true); upsert; peers download; old job misses | dash: P answers 503, never 410 | P at the new path, job still matches (`storage_key` kept); move; peers without a copy GET 503 and drop it; the verdict announces the new path | D (`nil`); delete; peers no-op (never had it); the job's locked read takes the tombstone branch | dash | **deferred**: acquire returns `:verify_pending`, rotation snoozes 60 s until the verdict; after 10 min of deferral the user's direct start, `part-urls` and unassembled complete answer 503 and the client falls back to the server route, so the pending rows drain; stays P. If the rotation ran anyway (drain lapsed), the job finds a stale key version: F `needs_reupload`, `blob_missing` announce only | V, new seq; upsert after commit; peers download, uploader skips (hash) | F, new seq; upsert `blob_missing` after commit; uploader heals, others park an issue | after 75 min the cron re-enqueues (unique per row version, up to 3 counted); then `give_up`: one HEAD names the reason, F as verify fail with `verify_failure` set |
| F | refused `direct_refused_unverified`; none; client uses the server route | dash | terminal refusal (step 2, and after `lock_seq!` in the commit), session dropped; none; client uses the server route | V, also for same H (`blob_present?` is false); upsert; issue clears | V; upsert; issue clears. New builds send `base_hash = H`: 409 if the path moved on | F at the new path; move; peers rename or get 410 and park an issue | D (`false`); delete; peers delete | dash | starts; rewrap, stays F; 410; H and `content_hash_key_version` stay old, so a later re-verify recomputes instead of comparing | dash: no `verified IS NULL` row | dash: same | cron: not selected. Operator re-verify (give-up reasons only, or `force`; refused while a rotation holds the lock): current key version: P with a new job, no seq, no event. Stale key version: stays F, reason `needs_reupload`, no seq, no event, listed for re-upload |
| D | as no live row: SO; commit takes a new id (`commit_id`); URLs | dash | new live row P, tombstone untouched; none | new row V; upsert | dash | dash: tombstones do not move | no seq; none; `absent` | back to its state: V, P or F at its path; upsert. P: peers GET 503 and drop, the job's locked read now takes the live branch and announces. F: peers get 410; the uploader usually deleted its copy too, so the heal proof fails and the issue stays | pending tombstone with `storage_key`: **deferred** as P. Decided or GC'd: starts, rewrap as today | pending: tombstone `verified = true`, no seq; none; a restore serves | pending: tombstone `verified = false`, no seq; none; a restore answers 410 | `AttachmentBlobGC` after the window clears `storage_key`: a job that arrives later finds no row and ends, the tombstone keeps `nil`, out of the alert and the rotation check; a pending one before that is re-enqueued like P |
| SO | same id and params: same SO, fresh URLs; other params 409 | S3 replaces part n; DB untouched (`part-urls` bumps `updated_at`) | missing part or retryable gate: SO kept, error. Terminal: dropped (abort, delete marker). Same H: SC onto the live row, then abort. Else S3 complete, SA, commit, SC with row P | session unchanged; its complete later writes over it (last writer wins) or adopts | dash: heals never use direct | session unchanged; its complete writes at the session's own path, as the chunked route does today | session unchanged; its complete later inserts a new row, as the server route does today | session unchanged | starts (no row is pending yet); session rewrapped; start and complete 409 meanwhile, session kept; PUTs unaffected. If the rotation is deferred by other pending rows for over 10 min: start, `part-urls` and complete answer 503; the client aborts the session and falls back to the server route | dash | dash | 24 h idle: dropped, abort plus a delete marker the lifecycle rule removes; quota freed |
| SA | `{assembled: true}`, no URL | `NoSuchUpload`; client completes | straight to step 4, including the F refusal after `lock_seq!`. Retryable: SA kept. Terminal: assembled drop (object becomes a 90-day noncurrent version). Success: SC, row P | as SO | dash | as SO | as SO | as SO | complete 409 (lock held) or 503 (drain): SA kept, the client retries complete, no fallback (the bytes are assembled) | dash | dash | assembled drop, as terminal |
| SC | committed row, no URL | `NoSuchUpload` | `committed/3`: the row; 404 if it was overwritten or deleted, which the client treats as done | no session effect | dash | no session effect (`committed/3` matches by id and key, a move keeps both) | no session effect | no session effect | nothing | dash | dash | session row deleted after 24 h; blob untouched (a direct session adopted before S3 also runs `AbortMultipartUpload`, `NoSuchUpload` counts as done) |

### Crash points and recovery

A crash is any stop between two steps: process death, a deploy, an OOM.

1. **Start, after `CreateMultipartUpload`, before the session insert
   commits.** No URL was handed out, so nothing can be PUT. The multipart
   upload is orphaned and the 7-day lifecycle rule aborts it. The client's
   retry with the same `client_upload_id` creates the session (no row
   holds the id). Quota is untouched.
2. **Start, after the session insert, before the response.** The retry
   returns the same session with fresh URLs (idempotent start).
3. **Part PUT, after S3 stored the part, before the client recorded it.**
   The client PUTs it again (same bytes and checksum, same part number
   replaced) or finds it at complete; `ListParts` is the truth.
4. **Complete, after `ListParts`.** Read only; the retry repeats it.
5. **Complete, identical-check adopt.** The session update (completed onto
   the live row) commits before `AbortMultipartUpload`. A crash between
   them leaves a completed session with a live multipart upload: the retry
   answers through `committed/3`, and the 24 h expiry of the completed
   session, or the 7-day rule, aborts the upload.
6. **Complete, after `CompleteMultipartUpload`, before `assembled_at`.**
   The retry's `ListParts` gets `NoSuchUpload`; it HEADs the storage key,
   and a matching size records the marker and the version id and goes to
   the commit (section 5 step 3). A 404 means the upload was aborted: the
   session is dropped and the client restarts the file.
7. **Complete, after `assembled_at`, before the commit transaction
   commits.** The transaction rolls back whole (row, `completed_at`, the
   job insert). The retry goes straight to the commit.
8. **Complete, after the commit, before the response.** Row P, session
   SC and the `VerifyAttachment` job committed together. The retry answers
   through `committed/3`; the job runs.
9. **Verify job, mid-read.** Nothing was written (the reads hold no
   transaction). `Oban.Plugins.Lifeline`
   rescues the job (up to 60 minutes) and it reruns from the first
   segment.
10. **Verify job, after the verdict transaction, before the broadcast.**
    The row holds the verdict and the higher seq; online peers miss the
    live event and receive it on their next seq-replay, the same window
    every attachment write has today. The job's retry matches zero rows
    and ends.
11. **Abort or sweep of SO, after the session delete, before
    `AbortMultipartUpload`.** The quota is already freed; the parts stay
    billed until the 7-day rule aborts them. Bounded by the declared size.
12. **Abort or sweep of SO, after the abort, before `delete_object`.** No
    object and no marker; nothing to clean.
13. **Abort or sweep of SA, after the session delete, before
    `delete_object`.** The assembled object stays current with no row and
    no session pointing at it, and nothing reaps it: `AttachmentBlobGC`
    only reaps tombstones' keys. **Accepted risk**, shared with the
    chunked route today: one declared size per such crash, not counted in
    the quota. Reversing the order would be worse (a crash after the
    delete would leave an assembled session whose retry commits a row with
    no bytes).
14. **Server-route write or heal, after `PutObject`, before the row
    commit.** Unchanged from today: the row was never written, the client
    retries, the orphaned object is the existing behaviour of that route.
15. **Delete.** One transaction (`delete_settled/4`), broadcast after it;
    a crash before the broadcast is the same window as item 10.
16. **Re-enqueue cron, after the job insert, before the counter update.**
    The row keeps its old `verify_requested_at`, so the next run picks it
    again: the unique insert conflicts if the job is still pending, or
    one uncounted re-enqueue happens. At most one extra cycle per crash.
17. **Rotation acquire, after the pending check, before `set_locked`.**
    One transaction under the user row `FOR UPDATE`; a crash rolls it
    back and the rotation job retries. A deferred acquire commits only
    `dek_rotation_requested_at`; a crash before that commit just defers
    the start of the 10-minute clock by one retry.
18. **Operator re-verify, inside its transaction.** The F to P update and
    the job insert commit together or not at all; a crash before commit
    leaves the row F, and the operator reruns it (it re-checks
    `verified = false`).
19. **Give-up job, after its HEAD, before the verdict commits.** Nothing
    written; the job retries (it is unique per row version, so no second
    give-up runs alongside it), and its HEAD is best effort, so only a
    database failure can keep it from finishing.
20. **Cron run, after a page's inserts, before its bulk counter update.**
    Same as 16 for the whole page: the rows keep their old
    `verify_requested_at`, the next run's inserts conflict while the jobs
    live, and at most one cycle per row goes uncounted.

### Known gaps

- **`content_hash` stays on the old key after a DEK rotation**
  (pre-existing, not changed here). Evidence: `finalize_attachment`
  (`user_dek_rotation.ex` ~:855-865) sets metadata, file-key and
  `dek_version` columns only; the server route computes the incoming hash
  with the current key (`attachments.ex:94-95`) and
  `identical_or_changed/4` compares it with plain `==`. So after a
  rotation, re-offering identical bytes through the server route is a
  changed write (one encrypt, one PUT, one upsert per file) rather than a
  no-op. It costs work, not data: the plugin's `serverHash` and
  `base_hash` comparisons are against stored values on the same old key,
  so they still agree. Notes keep their old-key hash on purpose
  (`user_dek_rotation.ex` ~:1216). The direct identical check (section 5
  step 3, step 2) inherits the same behaviour. The verify job is
  protected by recording `content_hash_key_version` on every write: when
  it differs from the user's current version (a rotation since the write,
  for example before an operator re-verify), the job never compares and
  never marks the row verified: it ends F `needs_reupload` and the
  uploader re-uploads through the server route (section 4, stale-key
  rule). The same column would let a later change fix the server route's
  identical check across a rotation; out of scope here.
- Crash point 13 above (orphan assembled object, shared with the chunked
  route).

### What this pass changed in the spec

Holes found while filling the table, each fixed above:

- A start retry on an assembled session returned URLs that could only
  hit `NoSuchUpload`. It now answers `assembled: true` (section 5 step 1).
- The verify job was enqueued after the commit, so a crash between them
  left a pending row with no job. It is now inserted in the commit
  transaction (section 4, verify queue).
- A duplicate direct upload of the live row's bytes was assembled, then
  adopted, and `adopt/4`'s `delete_object` parked a 90-day noncurrent
  version outside the quota. The identical check now runs before S3
  completes (section 5 step 3, step 2).
- A session started before a failed verdict could commit another direct
  write over the F row. Complete now refuses it (section 5 step 3, step 2).
- A heal push could overwrite a newer write from another device. New
  builds send `base_hash = H` (section 4).
- A complete retry answered 404 (row since overwritten) would have made
  the client fall back and write over the newer file. A 404 on a retry is
  now "done" (section 5 step 3).
- The 7-day abort-incomplete rule kills a multipart upload however active
  it is. `part-urls` refuses a session older than 6 days (section 5 step
  1).
- The alert counted tombstones, whose job may legitimately miss after
  `AttachmentBlobGC` clears `storage_key`, and 15 minutes would page on
  every deploy that interrupts a large verify (Lifeline's 60 minutes). It
  now counts live rows only, orders by `verify_requested_at`, and alerts
  at 75 minutes (section 4, alert).
- The verdict's announce reads the path from the row in its transaction,
  so a move during the verify window announces the current path.
- Missing parts and rotation were listed as refusals that leave no
  version; they are now retryable and keep the session (section 10).

Round 7 (review 7575860798), re-walked after the edits:

- A verify running after a DEK rotation recomputed the hash under the new
  key and branded correct files `false`. Rotation start now waits for
  pending verifies, and the verdict re-checks the rotation gate (section 4).
- A pending row with no live job (attempts exhausted, or a restore racing
  two conditional updates) answered 503 forever. The cron re-enqueues and
  gives up to F after 3 tries; the verdict is one locked read that
  branches on `deleted_at` (section 4).
- The F refusal is authoritative inside `commit_txn`, so an assembled
  retry cannot write over F (section 4, section 5 step 3).
- `verified` defaults by key presence (`Map.put_new`), so the direct
  `nil` is never read as passed.
- Move and Restore columns: both announce a pending row early (503, drop,
  then the verdict re-delivers), stated as the two exceptions to "no
  device hears of a direct write before it can be served". A restored F
  row usually stays 410, because the uploader deleted its copy too.
- The re-walk found one more interaction: a pending tombstone also blocks
  rotation, so the re-enqueue covers tombstones that still hold a
  `storage_key`, and the alert, rotation check and cron share one index
  on `verify_requested_at WHERE verified IS NULL AND storage_key IS NOT
  NULL`.

Round 8 (review 7576037038), re-walked after the edits:

- The re-enqueue bound rested on unstated Oban parameters. The worker now
  pins `max_attempts: 8`, a capped backoff (about 39 minutes at most) and
  a timeout (20 minutes then; round 9 makes it scale with size), and
  registers per-row-version uniqueness with no
  time window in `Engram.Jobs`.
- A give-up was indistinguishable from a real verdict and unrecoverable
  for web uploads. It now stores a reason, and an operator re-verify path
  exists; what the web user sees is stated plainly.
- The alert query could not use its partial index. It now carries
  `storage_key IS NOT NULL`, with an `EXPLAIN` test.
- The F refusal now re-reads after `lock_seq!`, the lock the verdict
  takes.
- Rotation starvation: after 10 minutes of deferral the user's direct
  uploads are refused 503 until pending rows drain. Worst case about 5.5
  hours under a persistent S3 failure.
- The cron's job insert goes through Oban on `Engram.Repo`; its counter
  update matches `storage_key` and `verified IS NULL`.
- Re-walk: the F row gained a cron/operator cell (re-verify), SO and SA
  gained the 503 drain refusal, and three crash points were added (18,
  19, and the deferred acquire's commit in 17).

Round 9 (review 7576244848), re-walked after the edits:

- Re-verify across a rotation compared a new-key hash with an old-key H
  and branded correct bytes `hash_mismatch`. Every write now records
  `content_hash_key_version`; on a mismatch of versions the job opens
  every segment and re-keys the hash instead of comparing (replaced in
  round 10 by the stale-key rule: no re-key, F `needs_reupload`). Re-verify
  refuses while a rotation holds the lock. The Known-gaps line is fixed.
- The cron had no stated period and a 100-row cap. It now runs every 5
  minutes and pages through every eligible row (50-second budget), with
  one Oban insert per row (`insert_all` skips uniqueness) and one bulk
  counter update per page.
- `timeout/1` scales with size (2 minutes + 15 s per GB), snoozes are
  capped at 10, and the stuck-row bound is restated: about 5 hours 20
  minutes up to 1 GB, about 15 hours 20 minutes for 80 GB. The rotation
  drain cap is raised from 6 to 16 hours to cover it.
- The `EXPLAIN` test sets `enable_seqscan = off`.
- Re-walk: F x Key rotation now says H keeps its old key version; crash
  point 20 added (cron page between inserts and the bulk update).

Round 10 (review 7576442797), re-walked after the edits:

- One stale-key rule replaces the re-key path: a row whose hash was never
  confirmed under its own key version is never marked verified; it ends F
  `needs_reupload` with no servable upsert, and the 410 heal takes over.
  The re-key path is removed because it trusted unconfirmed bytes.
- The drain 503 is a fallback trigger (start, `part-urls`, unassembled
  complete); assembled sessions retry complete. The "gated the same way"
  sentence now applies only to the rotation 409.
- The give-up selector is `verify_reenqueues >= 3`.
- Cells re-walked: P x Key rotation, F x cron/operator, SO x Key rotation,
  SA x Key rotation.

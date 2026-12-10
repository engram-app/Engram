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
| F6 | Prod attachment bucket: versioned, SSE-S3 (AES256), noncurrent versions expire after 30 days, abort-incomplete-multipart after 7 days. No CORS rule, no `aws:SecureTransport` deny. | `engram-infra/main/envs/prod/s3.tf` |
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
    unverified row as "the server lacks our bytes". Server-route rows are
    born verified.
  - Only a real verdict marks a row unverified: a segment that fails to
    open under a correctly unwrapped key, a reader-rule failure, or a hash
    mismatch. A transient S3 error retries the job. An unwrap failure or
    `rotation_in_progress` (the job read the row around a DEK rotation's
    rewrap) snoozes the job and never marks the row; it re-reads the
    wrapped key from the row when it runs again.
  - The job is keyed to the row version it was enqueued for, not the row
    id alone. A changed write updates the same row id in place with a new
    `storage_key` (`Uploads.commit_attachment`), so a job that read the
    row late, or matched by id alone, would brand a newer legit write broken.
    Job args: `attachment_id`, `storage_key`, `storage_version_id`,
    `content_hash` (no key material, no digest). It reads the object at
    that version, and both the `verified = false` and the `verified = true`
    write are one conditional update matching all four; zero rows updated means the
    row moved on and the job ends. The unwrapped key comes from the row at
    run time and is checked against the same `storage_key`.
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
    three-state: the column is added with default `true`, so every
    existing and every server-route row is verified without a row rewrite;
    only direct complete writes `nil` (pending). For a pending row,
    `?raw=1` answers `503 {code: "verify_pending"}` with `Retry-After`, and
    `download-targets` the same per item. Why not serve it: a seal that opens cleanly but holds the wrong
    plaintext only shows up as a hash mismatch. A device that pulled those
    bytes during the pending window would record `serverHash = H` and pass
    the heal predicate below, then "heal" the wrong bytes back as a
    verified write that overwrites the uploader's correct file. With
    pending rows unserved, the only device that can hold a copy matching
    H is the one that uploaded it.
  - **No device hears of a direct write before it can be served.** A
    direct complete that writes `verified = nil` sends no broadcast (it
    commits the row with a seq as any write does, so the feed stays
    complete). The verify job's `verified = true` compare-and-set takes a
    new, higher seq and broadcasts the attachment upsert, in the same
    transaction, exactly as the `verified = false` update does below: one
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
    long. The `VerifyAttachment` queue has its own concurrency limit so a
    large file does not stall small ones. **Alert:** a periodic metric of
    the age of the oldest row with `verified IS NULL` (a partial index on
    that predicate keeps it one index read), alerting above 15 minutes,
    so a stuck Oban queue pages instead of showing up as files that never
    arrive. The flag kill switch does not stop verify jobs; pending rows
    still resolve.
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
  - **The failed verify is announced.** The conditional update that sets
    `verified = false` also bumps the vault's change seq and broadcasts an
    attachment upsert for the path carrying H and `blob_missing: true`, in
    the same transaction, the way any attachment write does. Without it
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
    a server-route write replaces the row and it is verified again. A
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
     version for 30 days that no delete can remove without
     `s3:DeleteObjectVersion`. A replayed `UploadPart` only replaces the
     same part number, so nothing piles up; after complete or abort it
     returns `NoSuchUpload`. No object version exists until
     `CompleteMultipartUpload` succeeds, so an abandoned or rejected session
     is cleared by `AbortMultipartUpload` alone (sweep, mismatch, and the
     7-day rule) and leaves no bytes behind. Cost: two extra S3 requests per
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
     slot for 24 h. A retry that finds the session already completed gets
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
     that is not open.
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
      level (read-only), and the `dek_version` match. A refusal here aborts
      the multipart upload (no object version is written) and answers the
      gate's error as today.
   3. `CompleteMultipartUpload` with each part's ETag and `ChecksumSHA256`.
      In the same step record `assembled_at` and the returned
      `x-amz-version-id` on the session row: the chunked route's existing
      marker (`Uploads.assemble/3`), not a new one.
   4. The existing shared commit (quota re-check, rotation gate,
      `dek_version FOR SHARE`, idempotent `completed_at`), storing
      `storage_version_id` on the row; then enqueue `VerifyAttachment`
      (section 4). No broadcast here (section 4).
   A retried complete on a session with `assembled_at` set skips steps 1-3
   and goes straight to step 4, so a refusal or crash between S3 and the
   commit (a rotation starting in between, a concurrent commit taking the
   quota, a 429 from `shed_on_bound`) is retryable instead of meeting
   `NoSuchUpload`. A drop of an assembled session (abort or sweep) takes
   the existing assembled branch of `Uploads.drop/3`: it deletes the
   object unless a row references the key. In the versioned bucket that
   delete leaves the bytes as a noncurrent version for 30 days. That case
   is bounded: only refusals that can still arise after step 2 reach it,
   and its size is at most the declared size, already counted against the
   quota while the session was open. No read-back on the request path. A complete that fails with a transport error is
   retried first (complete is idempotent, `committed/3`); the client aborts
   and falls back only after that, so a complete that actually succeeded is
   never followed by a second, server-route write of the same file. Any
   mismatch runs `AbortMultipartUpload` before
   complete, so no object version is ever written. The S3
   calls of one batch run concurrently (bounded); each commit keeps its
   per-path lock.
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
    (30-day noncurrent rule, F6), so a download that started keeps working.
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
  rejected session is aborted with no object version, so no direct-upload
  bytes park as noncurrent versions. The only versions a direct client can
  create are completed writes, which pass every complete check and count
  as normal changed writes. A CloudWatch alarm on the bucket's noncurrent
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
3. Infra: CORS, bucket policy, task role scope (staging first).
4. Web, then plugin. In the same step, before direct goes on for it, the
   plugin implements the existing chunked `/api/attachment-uploads` parts
   route (server-sealed), which also closes F2 with the flag off. Each
   client falls back to the server route when the flag is off or not
   advertised, a direct call fails with a transport error, a direct route
   answers 403 other than `read_only_vault` (for example a credential it
   does not accept), or start refuses a path as
   `direct_refused_unverified` (section 4). Before falling back after a
   successful start the client aborts the direct session (section 5,
   "Abort before fallback"). `409 rotation_in_progress` on start or
   complete is not a fallback trigger: the server route is gated the same
   way, so the client keeps the session and retries after the backoff it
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
  an abandoned session after the sweep leaves no object version
  (`ListObjectVersions` on the key is empty).
- Complete refuses: wrong part size, missing part, checksum mismatch, sum
  mismatch, foreign upload id, rotation mid-flight, more than 10,000 parts
  in one call. A refused upload leaves no object version.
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
- Oldest-pending alert fires on a stalled verify queue.
- One adoption rule: an identical-hash upload over a `verified = false`
  row whose object exists rewrites the row and leaves it verified, both on
  the pre-lock path (`identical_or_changed/4`) and on the concurrent locked
  path (`own_write/2` via `verify_blob`), and no HEAD is made for it.
- Verify job and rotation: a job that runs during a DEK rotation snoozes
  and does not mark the row; a transient S3 error retries.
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
  retries and lands the file after the job sets `verified = true`. Existing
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

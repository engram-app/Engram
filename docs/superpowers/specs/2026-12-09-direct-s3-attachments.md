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
| F7 | A presigned SigV4 URL can sign `x-amz-checksum-sha256`; S3 then rejects a body whose SHA-256 differs. Browsers forbid setting `Content-Length`, so a signed length is not a usable control. Multipart SHA-256 checksums are composite (hash of part hashes), not a whole-object hash. | AWS "Checking object integrity", CompleteMultipartUpload API |
| F8 | NIST SP 800-38D caps random-IV GCM at 2^32 invocations per key. A per-file key with at most 10,000 segments is far inside it. | NIST SP 800-38D §8.3 |
| F9 | Presigned URLs are bearer credentials and leak through logs, `Referer`, browser history and Sentry breadcrumbs. | AWS presigned URL prescriptive guidance, Sentry data-scrubbing docs |

## 3. Design overview

```
Client                         Phoenix                          S3
  | start(sizes, digests) ---->  checks, wrap key, CreateMPU
  | <---- upload_id, part URLs (signed with each part's SHA-256)
  | seal parts locally
  | PUT ciphertext part ----------------------------------------> verifies checksum
  | complete(etags) ---------->  ListParts verify, CompleteMPU, commit row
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
  could pick a weak key; that only weakens its own user's file.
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
  `plaintext_digest = SHA-256(u32 part_count || SHA-256(part_1) || ... )`
  over plaintext parts. Per-part hashing needs no incremental SHA-256 (WebCrypto
  has none) and parallelises. The client computes it and sends it at
  complete; the server applies the HMAC. The server route (MCP, API clients)
  computes the same digest with the same part-size rule, so both routes agree.
  - Trust: the digest is a client claim the server cannot check without
    reading the bytes. It is only ever compared within one user's vault
    (change detection, the `base_hash` gate), so a lying client only confuses
    itself. It must never be used for cross-user dedup.
  - Rows get `content_hash_version` (1 = old, 2 = new). A byte-identical
    re-upload over a v1-hash row counts as one changed write. No backfill.

## 5. Upload protocol

All under `/api/attachment-uploads` (existing prefix, F1). Existing routes keep
working for the server route.

1. **`POST /api/attachment-uploads/direct`** `{uploads: [{client_upload_id,
   path, size_bytes, mime_type?, mtime, file_key, part_sha256: [..]}]}`, up to
   50 files per call. Per file: the existing start checks (plan, size, quota
   with open sessions, 4-open-sessions cap raised for direct sessions to a
   byte budget, executable blocklist, rotation gate), wrap the key,
   `CreateMultipartUpload` (or nothing for a single-part file), presign one URL
   per part with that part's ciphertext SHA-256 signed in. Response per file:
   `{upload_id, part_size, urls: [..], expires_at}` or a per-file refusal with
   the same status codes as today.
   - `client_upload_id` is a client UUIDv4 and becomes `upload_id`, because
     segment AAD binds the upload id and the client seals before it can PUT.
     The server rejects a reused id (unique index, 409).
   - The client seals all parts first, then calls start with their ciphertext
     digests. For a large file that means sealing in batches: `part_sha256`
     may cover the first N parts, and
     **`POST /api/attachment-uploads/:id/part-urls`** `{parts: [{n, sha256}]}`
     presigns the rest. The client holds one sealed batch in memory at a time.
   - Single-part files (most attachments): `PutObject` presigned, no multipart.
2. **PUT** each sealed part to its URL with `x-amz-checksum-sha256`. URL TTL
   10 minutes. A failed PUT re-asks `part-urls` for that part.
3. **`POST /api/attachment-uploads/complete`** `{uploads: [{upload_id, etags:
   [..], plaintext_digest}]}`, up to 50 per call. Per upload: `ListParts`
   (or `HeadObject` for single-part) and check every part's size equals
   `part_bytes(n) + 28` and its checksum equals what was signed; sum equals
   the expected sealed size; `CompleteMultipartUpload`; commit through the
   existing shared commit (quota re-check, rotation gate, `dek_version FOR
   SHARE`, idempotent `completed_at`). No read-back. Any mismatch aborts and
   deletes the object.

First sync of 1,000 small images: 20 start calls, 1,000 S3 PUTs, 20 complete
calls, zero attachment bytes through Phoenix.

Part size stays 8 MiB (fits mobile memory, 80 GB file ceiling). The rule
lives in `engram_core` as a function of `size_bytes` so a later change is one
edit.

## 6. Download protocol

- **`POST /api/attachments/download-targets`** `{paths: [..]}` or `{ids:
  [..]}`, up to 100. Per v2 row: `{url, file_key, upload_id, segment_size,
  segment_count, size_bytes, content_hash, mime_type, mtime, updated_at}`.
  - `url` is a presigned GET pinned to the object's `versionId`, TTL 10
    minutes. Pinning fixes the known gap where an overwrite kills an
    in-progress download: the old version stays readable until it expires
    (30-day noncurrent rule, F6), so a download that started keeps working.
    Tradeoff: a deleted file stays fetchable for at most the URL TTL by
    whoever already holds that URL and key.
  - v1 rows (whole-file seal) answer `{via: "server"}`, and the client uses
    `GET ?raw=1` as today. Section 8 retires them.
- The client fetches, opens segments in `engram_core` + WebCrypto, and checks
  the reader rules. `Range` maps to whole segments
  (`i * (segment_size + 28)`).
- Web viewer: images and PDFs already go through `getBlob`, so they decrypt
  into a blob URL. Video/audio streaming via a Service Worker is out of scope.

## 7. Boundary hardening (all required before the flag goes on)

- Responses carrying `file_key` or presigned URLs: `Cache-Control: no-store`,
  never logged (`redact: true`, Logger filter on `file_key` and
  `X-Amz-Signature`), never in error bodies, never in telemetry metadata.
- Sentry: scrub `X-Amz-*` query strings and `file_key` in `beforeSend` and
  breadcrumbs (web) and the plugin's error reporter. Web sets
  `Referrer-Policy: no-referrer`. Clients use `fetch`, never navigation, for
  S3 URLs.
- Bucket (engram-infra): CORS allowing only `https://app.engram.page`,
  `app://obsidian.md`, `capacitor://localhost` and `http://localhost` (verify
  each runtime's real `Origin`), methods `GET, PUT, HEAD`, `AllowedHeaders`
  `x-amz-checksum-sha256, content-type, range`, `ExposeHeaders` `ETag`. Bucket
  policy: deny `aws:SecureTransport = false`, deny `s3:signatureAge > 600000`.
  Keep Block Public Access and SSE-S3 under our layer.
- The ECS task role that signs URLs is scoped to the attachments prefix only;
  URLs inherit its rights.
- Quota abuse: declared sizes count at start (as today); S3 rejects any body
  not matching the signed checksum; complete re-verifies sizes; the 24 h sweep
  and 7-day lifecycle rule abort the rest. Without a URL there is no write.
- Server route stays for MCP agents, API keys and self-host database storage
  (cannot presign, F1 in the chunked doc). Self-host MinIO gets direct mode.

## 8. Rollout

1. `engram_core`: framing, AAD, reader rules, part-size rule, plaintext
   digest; golden vectors generated from today's `SegmentedCipher` so client
   and server output are byte-identical. `SegmentedCipher` repointed to it.
2. Backend: direct start/part-urls/complete, download-targets,
   `content_hash_version`, socket feature flag `direct_attachments`, kill
   switch. Pre-built rollback PR per the flag rule.
3. Infra: CORS, bucket policy, task role scope (staging first).
4. Web, then plugin (which also gains large-file sync, F2). Each falls back to
   the server route when the flag is off or a direct call fails with a
   transport error.
5. Staging soak, then prod flag on.
6. Later: an Oban job re-seals v1 rows to v2 (server reads each once) so every
   download goes direct; then the `{via: "server"}` branch goes.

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
  swapped, duplicated, truncated or trailing segment fails in both.
- Complete refuses: wrong part size, missing part, checksum mismatch, sum
  mismatch, reused `client_upload_id`, foreign upload id, rotation mid-flight.
- Download target for a foreign path is 404 and leaks no URL.
- Log and Sentry capture tests: no `file_key`, no `X-Amz-Signature`.
- Same file through the server route and the direct route yields the same
  `content_hash`.

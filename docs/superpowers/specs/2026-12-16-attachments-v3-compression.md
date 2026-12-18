# Attachment format v3: compress, then encrypt (design spec)

_2026-12-16. Spec only, no production code. Builds on format v2 and the
direct-to-S3 protocol (`docs/superpowers/specs/2026-12-09-direct-s3-attachments.md`,
"the v2 spec" below); everything not restated here is unchanged from it.
Revised twice the same day after adversarial review and a delta check
(responses in section 14)._

## 1. Goal and decision record

Goal (Todd, 2026-12-16, "spec and build v3"): attachments that compress
(text, JSON, canvas, SVG, CSV, logs) are stored and transferred compressed.
Encryption, privacy and security stay hard requirements: S3 still only ever
holds our ciphertext, every byte still opens only under the per-file key,
no reader may be made to allocate or decode without a bound, and no account
may buy more server CPU or memory per uploaded byte than a stated ratio, or
starve other accounts.

| # | Decision | Section |
|---|---|---|
| D1 | Per-segment zstd inside GCM: one independent zstd frame per 8 MiB plaintext segment, codec byte per segment inside the ciphertext, choice made by the envelope's existing `:auto` rule, level 3, plus a **ratio cap `R_MAX = 32`**: a segment that would compress past 32x is raw-sealed. No dictionaries. | 4 |
| D2 | **The server plans the parts.** The client's first pass learns every segment's sealed length and sends the list at start; the server alone packs it into parts, signs exact part lengths, and seals the list (the segment index) under the file key. The client follows the plan it is given and never runs a packer, so the packing is not a wire contract. Offsets come from the index on the row. | 5 |
| D3 | Every reader decodes into exactly the layout's plaintext length (at most 8 MiB) with the envelope's window cap, one segment at a time; verify streams the digest per segment. Server inflate is bounded by the ratio cap, a cluster-wide per-user hourly v3 budget, a separate v3 verify queue with start-time backpressure (busy queue: the client seals v2), and a per-node, per-segment inflate gate in the one shared v3 reader (wait briefly, never hold a slot across a network send). Per-node memory ceiling stated. Quota stays on plaintext `size_bytes`. | 6 |
| D4 | The length side channel is stated with its real exposure and accepted; no padding, no opt-out by default (Todd question 2, section 14); sealed sizes are never served. | 7 |
| D5 | Format 3 has its own AAD domain and binds the plaintext length; every format branch, explicit or implicit, is enumerated and routed through one format module that fails closed on an unknown version; v1, v2 and v3 are read forever. | 8 |
| D6 | Two flags: `attachments_v3` (write) and `attachments_v3_direct_read` (read-side kill switch). Direct uploads only; server-route writes stay v2. PR 1 ships at least one prod release before the write flag, which sets a rollback floor. | 9 |
| D7 | No re-pack of existing v2 blobs in this initiative. | 10 |

What this is not: end-to-end encryption (unchanged from the v2 spec), and
not a quota change for users (section 6).

## 2. Facts this rests on

| # | Fact | Source |
|---|---|---|
| G1 | The envelope engine already does optional zstd then AES-256-GCM for notes: codec byte inside the ciphertext (0 raw, 1 one zstd frame with content size and checksum), `Mode::Auto` compresses a 64 KiB sample first and keeps zstd only if it saves 10%, inputs under 64 bytes skip zstd, level 3, decode refuses a frame needing a window past `WINDOW_LOG_MAX = 23` (8 MiB), a frame that decodes past its declared size, trailing bytes, or a declared size over the caller's `inflate_max`. Its empty-input and `Mode::None` branch is a *format* choice (format 0), not a codec choice. `seal` returns `(ct \|\| tag, nonce)`. | `native/engram_core/src/envelope.rs` |
| G2 | v2 sealed segment = `nonce(12) \|\| ct \|\| tag(16)`, `OVERHEAD = 28`, AAD = `"attachments\0segment\0" \|\| upload_id(16) \|\| index:u32 \|\| count:u32 \|\| final:u8`; segment `i` at `i * (PART_SIZE + 28)`; `PART_SIZE = 8 MiB`, `MAX_PARTS = 10,000`; `HASH_CHUNK = 8 MiB`; `Digest` is incremental. | `native/engram_core/src/segment.rs` |
| G3 | The wasm build compiles zstd's C sources with the pinned wasi-sdk clang, but no wasm export calls zstd today, so `wasm_guard`'s no-imports check has never seen zstd linked in. | `native/engram_wasm/build.sh`, `engram_core/Cargo.toml` |
| G4 | S3 multipart: every part but the last is 5 MiB to 5 GiB; parts need not be equal; at most 10,000 parts. | AWS S3 limits (F5 in the v2 spec) |
| G5 | Quota is `sum(size_bytes)` over live rows, plaintext size. | `attachments.ex` ~:3354 |
| G6 | Explicit `encryption_version` branches in `lib/`: `attachments.ex:1083` (whole-file read), `:1177` (`segment_stream`), `:1745-1757` (`content_format/1`, copied into tombstones; not 2 becomes v1), `:3555` (`v2_row_attrs/3`), `attachment.ex:179`, `:196` (changeset), `direct.ex:1011` (download target), `crypto/user_dek_rotation.ex:744` (2 rewraps, else recrypts as v1). | `grep -rn encryption_version lib/` |
| G7 | Implicit v2 assumptions (fixed strides, no format read): `Verify.check` (`verify.ex:137`), `read_back_digest/3`, `stored_object/1`, `open_stored_segment/3`, `nothing_trailing/1` (`attachments.ex:1224-1320`), the target fields in `attachment_direct_controller.ex:221-222`. `read_back_digest/3` maps a whole window of plaintexts before hashing them. | those lines |
| G8 | Flags are `ServiceConfig` overrides (`:db_fallback`), flipped by a reviewed flags PR; the socket advertises features per credential. | `service_config/overrides.ex:130,217`, `user_channel.ex:66,83` |
| G9 | `mime_type` and `size_bytes` are plaintext columns; paths are encrypted. | `attachment.ex:46-47` |
| G10 | `segment_open`/`segment_seal` are `sized` NIFs, dirty above 16,384 **input** bytes. Prod has one dirty CPU scheduler, shared with v2 segment opens, server-route seals and keyword encodes, none of them gated. | `native.ex:71-73,103-104` |
| G11 | `attachment_verify: 4` per node, no per-user partition; Oban OSS has no partitioned queues. Verify timeout is 2 min + 15 s per started GB. Oban counts every snooze in `meta["snoozed"]`; the worker errors at 10. | `config.exs:251`, `verify_attachment.ex:24-66` |
| G12 | Client sealing and opening live in two diverged `attachment-segments.ts` copies (web and plugin); `direct-transfer-core/core.ts` (vendored, header-hashed) holds only decision rules. | `frontend/src/lib/`, `plugin/src/` |
| G13 | Prod rollback to an older image is a supported lever (`rewritten_by_older_release?/1`, rollback carry-ins). | `attachments.ex:1013-1048` |
| G14 | Shipped plugins retry exactly one 503: `{code: "verify_pending"}`. `isVerifyPending` keys on that code only, and its comment says any other 503 with Retry-After "is load shedding and stays an error"; `applyAttachmentChange` rewinds the replay cursor only for it, and any other error is counted failed and the cursor moves on, so the file stays missing until the next full `reconcile()`. `getAttachment` does not retry 503s. Checked in code (plugin main 12cc860d). | `plugin/src/issue-store.ts:253-254`, `plugin/src/sync.ts:14794-14808, 11053-11062`, `plugin/src/api.ts:986-1010` |
| G15 | Every server read of an attachment's bytes goes through `get_attachment` (`attachments.ex:926`, whole stream at :1083) or `segment_stream` (:1177): `?raw=1` with and without Range (`attachments_controller.ex:763, 854`), the legacy base64 JSON route `show_json` (:916-940, used by plugin builds without `rawAttachmentDownload`). The controller's `load_content` (:748) and `segment_stream` call (:874) are the only two byte paths; no MCP tool or export module reads attachment bytes. | those lines |
| G16 | The verify unique policy (`Engram.Jobs`, `jobs.ex:204-208`) sets `keys` but not `fields`, so Oban's default fields include `:queue`. The oldest-pending gauge `attachment_verify_oldest_pending_age_seconds` alerts at 75 minutes and is format-blind. | `jobs.ex:204-208`, `prom_ex/reliability.ex:46`, `verify.ex:46` |
| G17 | The prod image is the `sha-<7>` default in `engram-infra/main/envs/prod/variables.tf:25`, rewritten by `deploy-prod.yml` per `release-v*` tag; infra CI already resolves engram tags (`ci.yml:912-941`). No rollback runbook file exists in `engram-infra/docs/`. | those files |

## 3. Design overview

```
Client                                         Phoenix                       S3
 | pass 1: per 8 MiB segment, sealed length (media: 64 KiB sample only)
 | start(format 3, sealed_lens[]) ------------> checks, budget, Packer::plan,
 |                                              wrap key, seal index, CreateMPU,
 |                                              persist plan on the session
 | <- plan: parts [{n, first_seg, last_seg, len}] (no URLs yet)
 | pass 2: seal the plan's first parts, hash them
 | part-urls([{n, sha256}]) ------------------> signs exact planned lengths
 | PUT parts ---------------------------------------------------------> checksum
 | complete(digest) --------------------------> ListParts vs plan, CompleteMPU,
 |                                              commit row P, v3 verify job
 | download-targets(formats [2,3]) -----------> v3 row: url, file_key, sealed index
 | ranged GET by index offsets --------------------------------------> bytes
 | open (wasm reader): GCM in WebCrypto, then inflate to exactly plain_len
```

Unchanged from v2: the per-file key, its wrap, `content_hash` v2 (over
plaintext, so a v2 and a v3 upload of the same file have the same hash and
adopt each other), multipart-only uploads, the verify state machine (v2 spec
section 12), presigned URL rules, boundary hardening, the rotation gates,
the heal path.

## 4. Crypto and compression (D1)

### Segment format v3

- Plaintext segmentation is v2's: `Layout::for_size(size_bytes)`, every
  segment holds exactly 8 MiB except the last; a 0-byte file is one empty
  final segment. `plain_len(i)` is a pure function of `size_bytes` and `i`.
- Sealed segment v3: `nonce(12) || GCM(codec(1) || payload) || tag(16)`,
  `OVERHEAD_V3 = 29`. Codec 0 = raw (payload is exactly `plain_len(i)`
  bytes); codec 1 = one zstd frame with content size and checksum. Any other
  codec byte fails.
- **Codec per segment, not per file**: PDFs and PPTX files mix compressible
  and incompressible regions; one byte per 8 MiB is free. The codec byte is
  inside the ciphertext, authenticated and hidden.
- **The codec choice is the envelope's, not a copy.** Its codec choice
  (under `MIN_ZSTD` raw; `Auto` samples 64 KiB and keeps zstd only if it
  saves 10%; zstd kept only if strictly smaller) is extracted into one
  `pub(crate) fn pick_codec(plain, mode)` used by `envelope::seal` and
  `segment::seal_v3`. The empty-input and `Mode::None` branch stays in
  `envelope::seal` (format 0 is not a codec). `inflate_exact(frame, len)`
  sits next to `decompress` and also requires the declared size to equal
  `len`. Golden vectors of today's envelope output (format 0 empty, format 1
  raw, format 1 zstd) land before the refactor and pass before and after.
- **Ratio cap `R_MAX = 32`** (one constant). `seal_v3` keeps zstd only if
  `payload_len * R_MAX >= plain_len(i)`; otherwise it raw-seals. So every v3
  segment has `sealed_len(i) >= floor(i) = OVERHEAD_V3 + ceil(plain_len(i)
  / R_MAX)`. It caps server inflate per stored byte (section 6). Text, CSV,
  JSON and canvas typically compress 3x to 10x; what exceeds 32x is
  zero-filled or degenerate data, which then costs storage instead of CPU.
  Enforced by the sealer, by the server's plan check at start, and by every
  reader (a segment under its floor is refused before decrypt).
- **Level 3** (`envelope::LEVEL`, one constant): proven under the 2^23
  window cap by the envelope's tests; higher levels cost several times the
  CPU on phones for a few percent.
- **No dictionaries, no cross-segment context**: ranged reads stay possible,
  and no compression state spans segments, files or users.

### Two client passes

- Pass 1 computes each segment's sealed length without keeping bytes: a
  segment the sample rejects (all media) costs a 64 KiB read and compress
  and has length `plain_len + 29`; a compressible segment costs a full read
  and compress.
- Pass 2 compresses again and seals, and computes `plaintext_digest` over
  exactly the bytes it seals. zstd output is deterministic for the same
  input and build, so pass 2 reproduces pass 1's lengths. A length mismatch
  (the file changed, or the core build changed across a reload or an update)
  aborts the session and restarts the file. A same-length change is not
  caught here, but the digest is over the sealed bytes, so verify catches a
  file that changed mid-upload as `hash_mismatch` (v2 behaviour).
- A v3 start call carries at most 256 MiB of total plaintext (a file over
  that starts alone), so pass 1 for one call is bounded and a background
  kill on a phone loses at most that call's pass 1. Pass-1 results are not
  persisted: the worst case is redoing one file's pass 1.
- **Client CPU (estimate, not measured).** Media: about a millisecond per
  8 MiB segment. Compressible data: on the order of 100 to 200 ms per 8 MiB
  segment per pass in wasm on a mid-range phone. PR 1 measures native and
  wasm (node); above 300 ms per segment the client yields between segments,
  and the web app keeps the loop off the UI thread.

### AAD v3 (D5)

`"attachments\0segment\0v3\0" || upload_id(16) || index:u32 || count:u32 ||
final:u8 || plain_len:u32`, fixed width, big-endian.

- The prefix is a domain separator: v2 and v3 segments never open as each
  other.
- `plain_len` is bound because the sealed length no longer implies it; the
  reader takes it from its own layout (`size_bytes`), never from the segment.
- The codec is bound by being inside the GCM plaintext.
- No version byte inside the segment: the format lives on the row and in
  the AAD prefix.

### Reader rules v3 (`engram_core::segment::ReaderV3`, NIF and wasm)

v2's rules (index in range, each once, exactly one final segment and it
comes last, nothing trailing), plus: the sealed index is exactly `4 + 4 *
count + 28` bytes with `count` from the layout (checked before decrypt) and
opens; each segment's sealed length equals its index entry and is at least
`floor(i)`; the decrypted body is non-empty; codec 0 body length equals
`plain_len(i)`; codec 1 goes through `inflate_exact(body, plain_len(i))`;
the index total equals the object size.

### One client implementation

AES-GCM stays in WebCrypto (hardware AES). Everything else is wasm, and TS
never reads a codec byte or checks a length:

- wasm exports: `sealed_len_v3(plain, index)` (pass 1), `frame_v3(plain,
  index) -> body` (codec, ratio cap, `codec || payload`), the v3 AAD,
  `Index::open`, and `ReaderV3`, which TS feeds each decrypted body to and
  which returns the plaintext or a sticky error. No packer on the client.
- The TS glue moves out of both `attachment-segments.ts` copies into
  `direct-transfer-core/segments.ts`, under the same header hash and drift
  workflow as `core.ts`. The v2 path moves there too and uses the wasm v2
  `Reader` instead of TS `openEachSegment`. The plugin deletes its copy and
  vendors the module byte for byte (PR 2).

## 5. Where the bytes are: the server's plan (D2)

| Option | Verdict |
|---|---|
| Fixed-size padded parts | Rejected: removes the saving. |
| Fixed 8 MiB windows of the sealed stream, segments straddling parts | Rejected: re-sealing a straddling segment forces rebuilding the previous part, back to part 1. |
| Header or footer object in S3 | Rejected: one more GET per download and resume, one more object to version and verify. |
| Greedy packing while uploading (draft 1) | Rejected: not resumable, no defined part count, loose length bounds. |
| Client and server both run the packer (draft 2) | Rejected in the delta check: the packer becomes a wire contract between pinned plugin cores and the server, so any later packing change breaks shipped clients. |
| **Server-only plan, returned to the client** | **Chosen.** Costs one extra request per start batch (start no longer carries part hashes). |

### Start and the plan

- Start per file: `{client_upload_id, path, size_bytes, mime_type?, mtime,
  file_key, format: 3, sealed_lens: [u32; count]}`. `count` must equal the
  layout's count and each entry must be in `[floor(i), plain_len(i) + 29]`,
  else `400 bad_segment_plan` before any S3 call. Bounds per call: 50 files,
  256 MiB of plaintext, 10,000 `sealed_lens` entries.
- `Packer::plan(sealed_lens)` (`engram_core`, run only by the server through
  the NIF): segments in order, close a part once it holds at least
  `PART_MIN = 5 MiB`, the last part takes the rest. Non-last parts are 5 MiB
  to about 13 MiB; parts never split a segment; parts <= segments <= 10,000.
  An 80 GB zero file is at least 2.5 GB sealed (ratio cap).
- The session row stores `format = 3`, `part_count = P`, the per-part
  segment ranges and exact lengths, `sealed_size`, and the sealed segment
  index; `part_size` is null. The response is the plan, `[{n, first_seg,
  last_seg, len}]`, and no URLs.
- `part-urls {parts: [{n, sha256}]}` signs each URL for that part's planned
  length and the client's SHA-256 (v2's 64 MiB-per-call bound). The client
  seals a part by sealing segments `first_seg..last_seg`, so `Sealer.seal(n)`
  stays random access by part number, through the plan.
- Because the server owns the plan, it may change `Packer::plan` or
  `PART_MIN` in any release; a client only ever follows what start returned.
  Golden vectors pin the function's output within a release so an
  accidental change is visible in review.
- What v2 derived from `part_size`, v3 reads from the plan: the expected
  size of part n, `sealed_total`, the complete batch bound by summed
  `part_count` (`direct.ex:722`), the `ListParts` page bound (`ceil(P /
  1000)`), and `missing = 1..P` (`direct.ex:761-795`).
- **Parked bytes: exactly 1.0x.** Every URL is signed for its planned length
  and `n <= P`, so open parts hold at most `sealed_size <= size_bytes + count
  * 29` bytes, v2's bound. (Draft 1 said 1.63x; the true greedy worst case
  was about 2.4x.)

### Idempotency and resume

- A start retry with the same `client_upload_id` returns the stored plan
  only if path, size, key (constant-time, after unwrap, as v2), `format` and
  `sealed_lens` all match; any difference is `409 upload_id_conflict`.
  Retries are never charged again against the budget and never refused by
  it (section 6).
- Resume: the retry returns the plan; the client re-seals only the parts it
  still needs. If a re-sealed length differs from the plan, it aborts (v2
  "abort before fallback") and restarts the file as a new session. S3's
  signed length would refuse the PUT anyway.
- Complete: `{upload_id, plaintext_digest}`. `ListParts` (pages bounded by
  P); any part of `1..P` missing is the **retryable** `{missing_parts:
  [..]}`, session kept; then every part's size must equal its planned length
  and no part above P may exist, else terminal (unreachable for an honest
  client: S3 enforced the signed length). The rest of v2 section 5 step 3 is
  unchanged, including the identical check.

### The segment index

- Plaintext `count:u32 || sealed_len_0:u32 || ...`, at most 40 KB; offsets
  are prefix sums (`Index::range(i)` in `engram_core`).
- Sealed by the server at start, right after wrapping the client's file key
  (it holds the plaintext key then, and drops it after), with
  `envelope::seal(.., Mode::None, ..)` (format 0, no new sealer), AAD
  `"attachments\0segment-index\0v3\0" || upload_id(16) || count:u32`, stored
  as `nonce || ct || tag` (exactly `4 + 4 * count + 28` bytes) on the session
  and then the attachment row (`segment_index bytea`). Every opener checks
  that length before decrypting.
- Sealed because per-segment compressed sizes fingerprint content more
  finely than the total size; under the file key so a DEK rotation needs no
  step for it and the client opens it with the key it already gets.
- Trusted no further: verify opens every segment at the index's offsets and
  a wrong one fails GCM.

### Download

- `download-targets` takes `formats: [2, 3]`; a v3 item adds `{format: 3,
  segment_index}`. `sealed_size` is not served.
- At most 1 MiB of `segment_index` per response; items past it answer
  `{retry: true}` for the next call.
- The client maps a plaintext range to whole segments and issues one ranged
  GET per run of adjacent segments; a run grows while it stays under 8 MiB,
  and a single segment is always one GET.
- Resume and expiry rules are v2's.

## 6. Bombs, server cost, memory and quota (D3)

### Per-decode bounds

- Every reader decodes one segment at a time into at most `plain_len(i) <=
  8 MiB` from its own layout (`inflate_exact`: declared and decoded size
  equal to it, window at most 2^23, nothing trailing). A segment under its
  floor is refused before decrypt. The AAD binds each `plain_len`, and their
  sum is `size_bytes`, accepted at start against plan and quota.
- The v3 open NIF picks its scheduler by plaintext: dirty when
  `plain_len(i) > 16,384` (decided in Elixir from the layout), inline below.
  An inline-sized sealed segment with an 8 MiB `plain_len` runs dirty.

### Verify: streamed digest, its own queue

- **Streaming.** v2 and v3 verify share one `read_back_digest` that
  dispatches on the row's format (section 8). Fetch tasks only fetch
  sealed bytes, bounded by **sealed bytes in flight (at most 32 MiB)**, not
  by window count. One ordered consumer decrypts, inflates and feeds the
  incremental `Digest` one segment at a time and drops each plaintext before
  the next. Per-job peak: 32 MiB sealed + one 8 MiB plaintext + the zstd
  window (at most 8 MiB) = **about 48 MiB**, whatever the ratio. Draft 2's
  "4 windows, about 64 MiB" was false for v3 (an 8 MiB window of 32x
  segments decodes to 256 MiB). v2 jobs get the same shape, so their peak
  drops to about 40 MiB.
- **Own queue: `attachment_verify_v3`, limit a runtime setting** (env
  `ATTACHMENT_VERIFY_V3_LIMIT`, read in `config/runtime.exs`, default 1 per
  node; changing it is a task-definition change, no release). Verify jobs
  for v3 rows go there; v2 rows stay on `attachment_verify: 4`. One
  function, `Verify.queue_for/1`, picks the queue from the row's format for
  complete, the re-enqueue cron and `reverify`. The `VerifyAttachment`
  unique policy sets `fields: [:worker, :args]` with the existing `keys`,
  so it dedupes across both queues (G16): a v3 job wrongly inserted on the
  v2 queue still conflicts with its v3 copy, and the sweep never counts
  both. Why a queue rather than draft 2's per-user lease: no new lock, no
  new snooze counter, and v3 load never delays a v2 verify (the heal path
  and the bulk of rows). Verify takes no read-gate slot (below): its
  concurrency is the queue's.
- **Backpressure at start.** The per-user budget alone does not bound the
  lane's aggregate: about 18 accounts at full budget fill one slot per
  node, and a free account can reach its budget by re-uploading changed
  files (quota nets an overwrite). So start also asks whether the v3 lane
  is behind, **measured on the lane itself, not on row age**: the oldest
  `scheduled_at` among `available` jobs in queue `attachment_verify_v3`
  older than `v3_backpressure_age` (default 10 minutes), or the sum of
  those jobs' `size_bytes` (already a job arg, used by `timeout/1`) above
  `v3_backpressure_bytes` (default 200 GiB), both `ServiceConfig` runtime
  values. Either way, start answers the file `format_unsupported` and the
  client seals it v2 (4-slot lane, verify cost equal to upload cost). Why
  not row age: a verify a deploy cut stays `executing` until Lifeline
  rescues it at 60 minutes and the sweep re-enqueues at 75 (`verify.ex:44-46`),
  and a job in retry backoff is `retryable`; such a row ages without being
  in the lane's wait, so row age would turn v3 off cluster-wide after
  routine deploys, and backpressure could not drain it. `oban_jobs` has no
  RLS, so each node reads it on the app pool every 30 s (one query on
  Oban's `(state, queue, priority, scheduled_at, id)` index) and caches the
  result in its `Engram.Cache`. Waiting jobs still drain; only new v3
  inflow stops.
- **v3 lane alert.** A gauge of the same lane wait (oldest `available` job
  in `attachment_verify_v3`) alerts at 20 minutes: it pages only if
  backpressure fails to drain the lane, never for an orphaned or backing-off
  job. Row age stays only in the existing format-blind 75-minute stuck
  alert, which already allows for the Lifeline window.
- **Budget: `V3_HOURLY_PLAINTEXT_BYTES = 20 GiB` per user per rolling hour**
  (one constant in `Engram.Attachments.Direct`). Stored in Postgres, so it
  is cluster-wide: it is a term in the start batch's existing capacity
  query, under the advisory lock start already takes, `sum(size_bytes) FROM
  attachment_uploads WHERE user_id = $1 AND format = 3 AND inserted_at >
  now() - interval '1 hour'`, with a partial index on `(user_id,
  inserted_at) WHERE format = 3`. No new table: a session row lives at
  least 24 h after it completes, and the only deletions inside an hour are
  abort and terminal drop, which correctly refund (nothing of theirs is
  verified). A test pins that completed sessions are never deleted within an
  hour, so the sum cannot be emptied by the sweep. Over budget, start
  answers that file `format_unsupported` and the client seals it v2. A
  start retry of an existing session matches the session first and is never
  charged or refused. Retries of a verify are not charged: they come from
  S3 errors or slowness. Other users can slow a verify only through the
  shared dirty scheduler (G10), by tens of milliseconds per segment, far
  inside the timeout's margin (2 min + 15 s per GB against about 10 s per
  GB), so they cannot realistically force timeouts.
- Throughput (estimate, not measured): about 10 s of verify per GB of
  plaintext, so one v3 slot per node handles about 360 GB an hour, about 18
  full budgets; backpressure covers anything beyond that.
- A decode failure is `verified = false`, `verify_failure = open_failed`.
  Timeout stays 2 min + 15 s per GB of `size_bytes`.

### Server reads of v3 rows: a per-segment inflate gate

Server reads inflate on request, in any number, and shipped plugins drop
any 503 except `verify_pending` (G14). So the gate limits inflate work, not
connections, and it waits rather than refuses:

- **One place.** The v3 branch of the shared stream constructor
  (`Format.reader/2`, behind `get_attachment` and `segment_stream`) is the
  only server code that opens a v3 segment, and it always goes through
  `Engram.Attachments.InflateGate`. So every caller in G15 is gated with no
  per-caller code: `?raw=1` with and without Range, and the base64 JSON
  route. Verify is the one other caller of the v3 opener and
  is bounded by its own queue instead. A unit test pins that
  `segment_open_v3` and `ReaderV3` are called only from `Format` and
  `Verify`.
- **Per segment.** A slot covers one segment's S3 fetch, decrypt and
  inflate (about 50 to 150 ms, estimate) and is released **before** that
  segment's plaintext is written to the socket. A slow client therefore
  never holds a slot; it holds only the plaintext it is being sent, one
  segment, exactly as a v2 `?raw=1` stream does today.
- **Size and fairness.** 4 slots per node (one constant). Waiters queue per
  user and slots are handed out round robin across users, so a user with
  many streams waits behind their own streams, never in front of others'.
  A waiter holds no bytes (the fetch is inside the slot).
- **Committed streams first.** Among waiters, the next segment of a stream
  that has already sent headers is served before any stream's first
  segment (round robin across users within each class). A committed
  stream's per-segment wait is then bounded by the committed streams alone,
  about (committed streams on the node / 4) x one slot time, and new
  demand cannot lengthen it; overload shows up as first-segment waits and
  refusals before headers instead.
- **Bounded wait, no refusal after headers.** The first segment is opened
  (slot taken, fetched, decrypted, inflated) before any header is sent, on
  every path. That includes Range and HEAD: today `segment_stream` returns
  an unopened stream and the controller sends 206 headers first
  (`attachments_controller.ex:748, 764-767, 874-884`); the v3 branch opens
  its first segment eagerly, as `opened_stream` already does for full reads
  (`attachments.ex:1153-1160`), so a Range read refuses only before
  headers, never mid-body. A later segment waits without a cap (the stream
  is committed).
- **The one refusal.** A user may have at most 8 concurrent v3 server reads
  per node. A ninth, or a first-segment wait past 30 s, answers **`503
  {code: "verify_pending"}` with `Retry-After: 5`** before any header. That
  is the only 503 shipped plugins retry. The code's name is imprecise for
  this case; the `reason: "read_busy"` field says why, for logs only, and
  clients keep branching on `code`. The plugin PR (PR 2) and the web reader
  treat it the same way, so no new client behaviour is needed.
- **What shipped plugins do with it, honestly.** No file is lost, but not
  every path retries promptly:
  - Seq replay rewinds the cursor on `verify_pending` and fetches the file
    on the next replay (G14); replay skips files that already match, so the
    rewind costs no re-downloads.
  - A live socket upsert carries no seq (`sync.ts:12710`), so a refusal
    there is not rewound: the file lands at the next `pushAll` reconcile
    (`sync.ts:16792`), the same as a genuine `verify_pending` today.
  - Shipped plugins give a whole `GET /attachments/...` download 120 s
    (`api.ts:133-134, 565-578`). A large v3 file (hundreds of MB) read
    through `?raw=1` on a slow link, or under heavy gate contention, can
    exceed it, be counted failed, and land only at reconcile. The
    committed-streams-first rule above is the cheap server-side fix: it
    keeps contention out of committed streams, so the deadline is then
    set by the link, as it is for a v2 file of the same size today. A slow
    link alone is not new with v3.
- **Web with the read flag off.** Web retries `verify_pending` up to 7
  times within a 30 s sleep budget (`attachment-transfer.ts:452-456`), each
  attempt possibly waiting up to 30 s at the gate first, then shows
  "Couldn't load". Transient, no loss; it matters only when the runbook's
  step 1 sends every web v3 read through the gate (section 13).
- No MCP tool or export path reads attachment bytes today (only the
  controller's two read paths do); any future one goes through `Format` and
  the gate, which the lint enforces.

### Per-node memory ceiling (against the 2 GiB prod task)

Measured as binaries (segment payloads are refc binaries off the process
heap): the tests use `:erlang.memory(:binary)` deltas, not heap size.

| Consumer | Bound |
|---|---|
| v2 verify, 4 jobs x about 40 MiB | about 160 MiB (was about 256 MiB) |
| v3 verify, `ATTACHMENT_VERIFY_V3_LIMIT` jobs x about 48 MiB | about 48 MiB at the default 1 |
| v3 inflate gate, 4 slots x (8 MiB sealed + 8 MiB plaintext + 8 MiB window) | about 96 MiB |
| v3 added in total | about 144 MiB at the defaults |

Plus one plaintext segment per open server read stream while it is being
sent, the same per-stream figure as v2 `?raw=1` today, bounded by the same
connection limits as today (v3 does not change it). The app baseline is
not measured.

### Dirty scheduler, honestly

v3 adds at most 5 concurrent inflates per node to the dirty CPU scheduler
at the defaults (1 verify, 4 gate slots), each about 10 ms per 8 MiB segment
(estimate).
The scheduler is also used, ungated, by v2 segment opens, server-route
seals and keyword encodes (G10). So v3 adds at most about 50 ms to a
keyword encode's wait in the worst case, on top of whatever v2 work is
already queued; it does not bound that v2 work. A dirty scheduler count
above one is an infra question outside this spec.

### Quota

On plaintext `size_bytes`, unchanged: users and plan limits think in file
sizes, a stored-bytes quota would vary by content and would make the stored
size user-visible (section 7). `sealed_size bigint` on the row is for cost
metrics only and is never served.

## 7. Length side channel (D4)

Plainly: with v2, anyone who sees an object's or a transfer's size learns
the file's exact plaintext size. With v3 they learn its compressed size,
which also depends on content. Who can see it: any on-path network observer
of the user's uploads and downloads (TLS hides bytes, not sizes), and
AWS-side observers of the bucket. For notes the compressed size sits only
in Postgres (clients send notes uncompressed over TLS), so this exposure is
**wider than notes'**.

What it enables: stronger "is this the known file X?" confirmation, and in
principle a CRIME/BREACH-style attack: chosen bytes in the same 8 MiB
segment as a secret, observed across many re-uploads, reveal the secret
byte by byte. Outside-controlled bytes do reach attachment files:
third-party Obsidian plugins (web clippers, RSS and Readwise importers,
Excalidraw or canvas embeds) write them, and Engram re-uploads each change.
The attack needs all of: attacker bytes and a secret in one segment of one
file, adaptive control of those bytes, and repeated observation of that
user's traffic or bucket.

Decision: accept, no padding, no opt-out by default (Todd question 2, section 14):

- MCP agents write only through the server route (v2) and cannot call
  `download-targets`; an agent that reads the vault needs no oracle.
- Sealed sizes are never in API responses (the owner's index aside), never
  in logs with an identifier; metrics aggregate by mime class only.
- Padding only raises the observations needed and costs part of the saving.
  The escape hatch, if a concrete path appears, is to raw-seal the affected
  types (one rule in `seal_v3`'s caller), which every reader accepts.

## 8. Versioning and every format branch (D5)

### One format module, failing closed

`Engram.Attachments.Format` owns every format decision: `segmented?/1`
(2 or 3), `layout/1` (a v2 stride layout or a v3 index layout, the only
source of byte ranges), `reader/2`, `queue_for/1`. An `encryption_version`
above the highest this release knows **raises** in `Format`: a read fails
instead of mis-decoding, a tombstone copy or rotation transaction rolls back
instead of writing v1 state, and a verify job errors (and retries) instead
of writing a verdict. That is the guard a future format 4 needs against an
older image.

| Site | v3 behaviour |
|---|---|
| `attachments.ex:1083` whole-file read (`?raw=1`, base64 JSON route) | `Format.reader`: unwrap, stream through `ReaderV3` with the index; every v3 segment open passes the inflate gate inside `Format.reader`. |
| `attachments.ex:1177` `segment_stream` (Range and HEAD reads) | ranges from `Format.layout`, opened through the same `Format.reader` path, so gated the same way; the v3 branch opens its first segment before returning, so headers follow a successful first open. |
| `attachments.ex:1745` `content_format/1` (tombstones) | copies the key columns, `upload_id`, `segment_size`, `segment_count`, `segment_index`, `sealed_size`. |
| `attachments.ex:3555` `v2_row_attrs/3` | server route stays v2 and clears `segment_index` and `sealed_size`; the direct v3 commit builds attrs through the same function with a format argument. |
| `attachment.ex:179`, `:196` changeset | inclusion `[1, 2, 3]`; 3 requires `segment_index` and `sealed_size`, 1 and 2 require them null. |
| `direct.ex:1011` download target | v3 target if the client listed 3 and `attachments_v3_direct_read` is on, else `:via_server`. |
| `user_dek_rotation.ex:744` | `segmented?` rewraps the file key; the index is untouched. |
| `Verify.check` (`verify.ex:137`) | reads through `Format.layout` and the shared `read_back_digest`; queue from `queue_for/1`. |
| `stored_object/1` | carries the format and, for 3, the index; it is the only constructor of the object description. |
| `read_back_digest/3`, `open_stored_segment/3`, `nothing_trailing/1` | dispatch once on the object's format; `nothing_trailing` checks the index total for 3; a v3 description without an index is refused. |
| `attachment_direct_controller.ex:221-222` target fields | built by `Format` (v3 adds `segment_index`, never `sealed_size`). |

Lint (`test/lint/`): fails when any module other than `Format` and
`Attachment` compares or matches `encryption_version` against a literal,
calls the v2 stride helpers (`SegmentedCipher.segment_range`, `slices`,
`Layout` stride math) directly, or calls `segment_open_v3` or `ReaderV3`
outside `Format` and `Verify`. So an implicit v2 assumption like G7, or an
ungated v3 inflate, cannot be added again without going through `Format`.

### Negotiation

- **Readers are forever**; server reading of v3 is never flag-gated.
- **Write.** The socket advertises `attachment_formats: [2]` or `[2, 3]` (3
  only with `attachments_v3` on and a credential the direct routes accept).
  Start may still answer a file `{error: "format_unsupported", formats:
  [2]}` (flag off since the advert, or over budget); the client re-seals it
  as v2. Not a server-route fallback; v2's fallback triggers are unchanged.
- **Read.** A client lists the formats it opens in `download-targets`; a v3
  row for a client without 3 (every shipped build) answers `{via:
  "server"}` and is read through `?raw=1`.
- A server-route overwrite turns a v3 row into v2 (same hash).

## 9. Rollout, flags, kill switches, rollback (D6)

- **`attachments_v3`** (write): `ServiceConfig` boolean, `:db_fallback`, in
  `FlagKeysTest`. Off: no advert of 3, start answers `format_unsupported`,
  open v3 sessions finish, v3 rows keep being served and verified.
- **`attachments_v3_direct_read`** (read kill switch, default on): off makes
  every v3 target `{via: "server"}`, routing around a bad client reader
  without a client release.
- **Scope: direct uploads only.** Server-route writes (single-request,
  chunked, MCP, heal pushes) stay v2, so the heal path's born-verified rows
  never depend on the new sealer. The verify failure counter tagged by
  format and client version is the canary.
- **Rollback floor.** PR 1 (readers, `Format`, the verify changes, the
  guard) ships to prod **at least one release before** the write flag goes
  on there, so a one-step image rollback (including the ECS circuit
  breaker's automatic one, which returns to the last steady task
  definition) still lands on a release that reads v3. Once the write flag
  has been on in prod, prod never runs a release older than PR 1's.
  Releases before PR 1 have no `Format` guard and would write wrong
  verdicts and v1 tombstones on v3 rows. **Enforced, not remembered:** PR 4
  adds `main/envs/prod/release_floor` to engram-infra holding PR 1's full
  40-character engram commit SHA, and a job in infra `ci.yml` fails any PR
  whose release commit is not at or after it. It compares full SHAs, never
  the 7-character image tag: the release commit is the 40-character
  `engram_release_sha` that `bin/extract-release-sha.sh` already resolves
  there (G17), and since infra CI has no engram clone it asks GitHub,
  `gh api repos/engram-app/engram/compare/<floor>...<release_sha>`, and
  passes only on status `ahead` or `identical`. A revert PR to an older
  image goes red. A console or out-of-PR apply bypasses it (accepted: those
  already need a human). The floor is
  also stated in workspace `docs/deployment.md`. A code revert of PR 1 is
  forbidden once any v3 row exists; the prod revert is always a flags PR
  (write off, and read off if a client reader is at fault), each shipped
  with its pre-built green revert PR. The procedure is section 13 (rollback runbook).
- **Order:** PR 1 merged, both flags at defaults (write off) -> staging write
  on and the matrix -> PR 1 released to prod (flag still off) -> PR 2
  (plugin) released -> prod write on once at least 80% of active plugin
  installs list format 3 (client-version telemetry) and the floor is
  recorded (Todd's yes).

### Staging matrix (per runtime: web, desktop Obsidian, mobile Obsidian iOS and Android)

| Case | Expected |
|---|---|
| Part PUT longer or shorter than its planned length | 403 from S3 |
| Part PUT with a wrong `x-amz-checksum-sha256` | 400 from S3 |
| `sealed_lens` with a wrong count, an entry under its floor or over `plain_len + 29` | start `400 bad_segment_plan`, no S3 call |
| Start retry with other `sealed_lens` or format | `409 upload_id_conflict` |
| One part never PUT, then PUT | retryable `missing_parts: [n]`; the retry completes without re-uploading others |
| App restart with sealed bytes lost | start retry returns the plan; only missing parts re-sealed and PUT |
| App update or web reload between passes or before resume | length mismatch, abort, restart the file; nothing stuck |
| File changed mid-upload, same length | verify F `hash_mismatch` |
| Zero-filled file | raw-sealed past 32x; a hand-built segment under its floor refused at start and by the reader |
| Zstd bomb segment (declares `plain_len + 1`, or window 2^24) | verify F `open_failed` |
| Verify of a 32x file of 64 segments | binary memory delta under 64 MiB |
| Account A uploads 20 GiB of 32x v3 files while B uploads small v2 and v3 files | B's v2 verifies unaffected; A's next v3 start past 20 GiB in the hour is `format_unsupported` and goes v2 |
| 20 accounts each at budget, then a 21st account's small file | the 21st is either sealed v2 by backpressure or its v3 verify finishes within 10 minutes; the lane alert does not fire |
| Kill the task running a v3 verify (deploy), then a new start within 15 minutes | still offered v3; no v3 lane alert; the orphaned row is rescued by Lifeline and the sweep as in v2 |
| `v3_backpressure_age` lowered at runtime | the next start answers `format_unsupported` within 30 s (cache refresh), no deploy |
| 4 clients reading large v3 files at 10 KB/s through `?raw=1` on one node, plus a fifth user's `?raw=1`, Range read and base64 JSON read of v3 files | the fifth user's reads complete without any 503; gate slots never held during a send |
| Range read of a v3 file with the gate saturated | either a 206 whose body completes, or `503 verify_pending` before any header; never a truncated 206 |
| A shipped plugin build reads a 300 MB v3 file through `?raw=1` while the gate is saturated by new streams | the download finishes within the plugin's 120 s deadline on a link fast enough for a v2 file of that size (committed streams first) |
| 50 concurrent `?raw=1` of one 32x file from one account | 8 stream; the rest get `503 verify_pending` (`reason: read_busy`) before headers; another account's reads are unaffected |
| Shipped plugin build gets that 503 on a pull | rewinds and lands the file on the next replay |
| Inline-sized sealed segment with an 8 MiB `plain_len` | dirty variant (telemetry `dirty: true`) |
| Ranged GET of a middle segment, and a run of tiny segments | correct plaintext; one GET per run under 8 MiB |
| Overwrite during a download | pinned version finishes, then the new one |
| Rename and delete a v3 file, then restore | tombstone keeps format 3 and the index; restore opens |
| DEK rotation with v3 rows | keys rewrapped, no recrypt, every v3 row opens |
| Server-route write over a v3 row | v2 row, index and `sealed_size` null; opens |
| Image rolled back one release after PR 1, with v3 rows present | v3 rows still read and verify (the release before the flag reads v3) |
| Infra PR setting the prod image below `release_floor` | infra CI red |
| A row with `encryption_version = 4` (test fixture) | reads fail, tombstone and verify write nothing |
| Tenant isolation: foreign path, upload id or index | 404 with no URL, key or index; 409 on start |
| v2 and v3 of the same file | same `content_hash`; the second adopts |
| Shipped plugin meets a v3 row | `via: server`, `?raw=1` serves plaintext |
| `attachments_v3_direct_read` off | every v3 target `via: server` |
| `attachments_v3` off mid-upload | open v3 session completes; next start goes v2 |
| 0 B, exactly 8 MiB, 8 MiB + 1 | one 29-byte segment; one segment; two segments |
| Mixed-codec file (PDF, image-heavy PPTX, 30 MB CSV) | opens byte-identical |
| Phone timing for a 64 MB compressible file, both passes | recorded per runtime |

## 10. Re-pack of existing v2 blobs (D7)

Out of scope. The bucket keeps noncurrent versions for 90 days (v2 spec
F6), so a re-pack **raises** storage for 90 days before it saves anything;
the saving sits in text-like types, likely a small share of bytes
(unmeasured); and it would rewrite customer data in bulk. Decide after the
section 11 metric shows the text-like share.

## 11. Expected savings and how to measure them

Unmeasured. Typical zstd behaviour by type:

| Type | Expected ratio | Why |
|---|---|---|
| JPEG, PNG, WebP, HEIC, GIF | about 1x (raw-sealed by the sample rule) | already compressed |
| MP4, MOV, MP3, M4A, Opus | about 1x | already compressed |
| ZIP, DOCX, XLSX, PPTX, EPUB | about 1x | ZIP containers |
| PDF | 1x to 1.2x, more for text-only PDFs | streams usually Flate-compressed |
| Markdown, TXT, CSV, JSON, Excalidraw, `.canvas`, SVG, HTML, logs | 3x to 10x (capped at 32x) | plain text |
| BMP, TIFF, WAV, uncompressed raw | 1.5x to 3x | uncompressed |

Total saving depends on the byte mix: likely single-digit percent for
media-heavy vaults, large for text-heavy ones.

Measuring without reading content or decrypting paths:

1. **Before build (proposed, read-only, needs a yes as a prod read):** one
   maintenance-pool aggregate, `sum(size_bytes)` and row count by
   `mime_type` over live rows (plaintext columns, G9), then the table above.
2. **After launch:** counters tagged only by format and mime class (image,
   video, audio, pdf, office, text, other), no user, no path: plaintext and
   sealed bytes at each v3 complete; plaintext bytes served through
   `?raw=1` by row format; busy refusals (`reason: read_busy`); start
   answers sent `format_unsupported` by budget and by backpressure.

Cost notes: storage and egress fall by the saving; S3 requests fall for
compressible files; old clients reading v3 through `?raw=1` add server
inflate CPU and Phoenix egress until they update (hence the adoption gate);
clients compress compressible data twice; one extra request per v3 start
batch; one maintenance query per node every 30 s for backpressure; the
wasm module grows by the zstd code (budget asserted in PR 1).

## 12. Work breakdown (one initiative, one PR per repo)

Rules for every PR: TDD (failing test first, named in the PR), no test
modified to pass, Rust for all pure logic, no em dashes, signed commits,
targeted tests only on shared boxes, CI is the proof.

### PR 1: backend repo (`engram-app/Engram`): engram_core + server + web, write flag off

Core (`native/engram_core`, `native/engram_wasm`):
- Envelope golden vectors first; then extract `pick_codec`, `inflate_exact`.
- `segment.rs`: `AAD_V3`, `OVERHEAD_V3`, `R_MAX`, `floor`, `sealed_len_v3`,
  `seal_v3`, `open_body_v3`, `ReaderV3`, `Packer::plan`, `PART_MIN`,
  `Index` (encode, `range`, exact-length precheck; sealing is
  `envelope::seal` format 0). One source of truth per constant.
- wasm exports per section 4 (no packer); `wasm_guard` proves zero imports
  with zstd linked in (G3, first test written); wasm size budget test.
- Tests first: NIF/wasm cross golden vectors for raw and zstd segments; v2
  and v3 never open as each other; wrong `plain_len`, swapped codec byte,
  truncated frame, trailing bytes, frame declaring `plain_len + 1`, window
  2^24, unknown codec, under-floor segment, wrong-length index all fail;
  ratio cap raw-seals a zero segment; `Packer::plan` golden vectors, every
  non-last part in `[PART_MIN, PART_MAX]`, no split segment; 0 B, 8 MiB,
  8 MiB + 1; native and wasm bench per 8 MiB for text and JPEG.

Server (`lib/engram/...`):
- Migration (additive): on the session table `format`, per-part plan,
  `sealed_size`, `segment_index`, partial index `(user_id, inserted_at)
  WHERE format = 3`; on `attachments` `segment_index`, `sealed_size`.
- `Engram.Attachments.Format` and every site in section 8 moved onto it;
  the lint test (literal version matches, stride helpers, v3 opener
  callers).
- `Native.segment_open_v3` dirty by `plain_len`; `InflateGate` inside
  `Format.reader/2`.
- `Direct`: start with `sealed_lens`, budget and backpressure terms, plan,
  index sealing; `part-urls` from the plan; complete with P and
  `missing_parts`; `download-targets` with `formats`, the read flag and the
  1 MiB cap.
- `Verify`: shared streaming `read_back_digest`; `attachment_verify_v3`
  queue with its limit from `ATTACHMENT_VERIFY_V3_LIMIT` (and an
  `ObanQueueConfigTest` tripwire on the default); `queue_for/1`; unique
  policy with `fields: [:worker, :args]`; the lane-wait gauge (from
  `oban_jobs`) and its 20-minute alert.
- Flags, `v3_backpressure_age` and `v3_backpressure_bytes` overrides,
  socket `attachment_formats`, section 11 counters.
- Tests first: rename then restore a v3 file; rotate with a v3 row;
  server-route write over v3 clears the index; changeset rules; a format 4
  fixture fails closed in read, tombstone copy, rotation and verify; plan
  refusals and `409` on mismatched retry; `missing_parts` retry; exact
  signed lengths; budget sum across two nodes' starts (it is SQL) and
  `format_unsupported` past it; a start retry is not charged; completed
  sessions are not deleted within an hour; backpressure from `available`
  v3 jobs (age and bytes) answers `format_unsupported`, an `executing` or
  `retryable` job does not trigger it, and a runtime change takes effect
  without restart; v3 jobs land on the v3 queue from complete, cron and
  `reverify`; a v3 job inserted on the v2 queue conflicts with its v3 copy
  (unique across queues); verify of a 32x file stays under 64 MiB of
  `:erlang.memory(:binary)` delta; inflate gate: never more than 4 slots,
  round robin across users, slot released before the socket write (a
  stalled reader holds no slot), 8 concurrent reads per user, the ninth
  and a first-segment wait past 30 s answer `503 verify_pending` with
  `reason: read_busy` before any header; committed streams are served
  before first segments; the base64 JSON route and Range reads go through
  the gate, and a v3 Range read opens its first segment before headers;
  dirty variant for an
  inline-sized input with 8 MiB `plain_len`; `via: server` without 3 and
  with the read flag off; `?raw=1` (full and Range) and the JSON route open v3; verify of
  a bomb and of a shifted index is F `open_failed`, a good v3 row V; v2/v3
  same hash adopts; log and Sentry capture tests cover `sealed_lens` and
  `segment_index`; `download-targets` query budget and response cap.

Web (`frontend/`):
- `direct-transfer-core/segments.ts` (moved from
  `frontend/src/lib/attachment-segments.ts`, header-hashed) with v2 and v3
  through wasm; two passes; plan-driven parts and resume; ranged reads by
  index; `formats`; `format_unsupported` re-seal. The plugin drift job goes
  red until PR 2, called out in the PR.
- Tests first: core verdicts for `format_unsupported`, `missing_parts` and
  v3 targets; seal-then-open through the real wasm for a mixed-codec file;
  resume re-PUTs only missing parts; a pass-2 length mismatch restarts; UI
  thread not blocked longer than one segment.

### PR 2: plugin repo (`engram-app/Engram-obsidian`)

- Bump the pinned `engram_core` dep to PR 1's merge commit; vendor
  `core.ts` and `segments.ts`; delete `plugin/src/attachment-segments.ts`;
  `Sealer.seal(n)` through the plan; advertise `formats: [2, 3]`.
- No new retry code is needed for server reads: the busy refusal reuses
  `verify_pending`, which every shipped build already rewinds on (G14).
- Tests first: vendored-hash check; round trip with the real wasm on
  desktop and mobile builds; resume after a lost part re-PUTs only it; a
  length mismatch after a plugin update restarts the file; temp-file rule
  (v2 spec section 6) on a failed inflate; a `503 verify_pending` with
  `reason: read_busy` rewinds and lands the file on the next replay.

### PR 3 and 4: infra (`engram-infra`)

- PR 3: `attachments_v3 = true` on staging, then the matrix.
- PR 4: `main/envs/prod/release_floor` (PR 1's full engram commit SHA),
  the CI job that refuses a release commit before it (GitHub compare API), and the prod write flag on, after
  PR 1's release and the adoption gate; with its pre-built green revert PR
  (flag off only; the floor stays). Needs Todd's yes.

## 13. Rollback runbook (v3)

Written here because engram-infra has no rollback runbook file (G17); PR 4
links this section from workspace `docs/deployment.md`.

1. **A client v3 reader is wrong** (download failures or wrong bytes from
   web or plugin builds on v3 rows): merge the flags PR turning
   `attachments_v3_direct_read` off. Every v3 target becomes `via: server`;
   clients read through `?raw=1`. No deploy. Expect more gate load: web
   image and PDF views may show "Couldn't load" under contention (web
   spends at most 30 s retrying a busy answer); no data is lost.
2. **The v3 writer is wrong** (v3 verify failures by client version, or
   `open_failed` spikes on format 3): merge the pre-built revert PR turning
   `attachments_v3` off. New uploads seal v2; open v3 sessions finish;
   rows already F heal through the server route (v2 spec). Then run
   `reverify` per the v2 spec only for give-up reasons.
3. **The v3 verify lane is behind** (lane alert): lower `v3_backpressure_age` (runtime)
   so new uploads go v2, or raise `ATTACHMENT_VERIFY_V3_LIMIT` (task
   definition) if memory allows (section 6 table). Pending rows drain.
4. **The server release itself is bad**: roll back the image only to a
   release at or above `release_floor`; infra CI refuses anything older.
   Below the floor, v3 rows would get wrong verdicts and v1 tombstones.
   If the bad code is PR 1's own, fix forward; turning both flags off
   first limits new exposure to the server reader.
5. Never revert PR 1's code, and never lower `release_floor`, while any v3
   row exists in that environment.

## 14. Open questions for Todd

1. Quota stays on the file's real size, so users get no extra space from
   compression; the saving is ours. Default: yes.
2. No privacy opt-out for compression, knowing compressed sizes are visible
   to network and AWS-side observers and that clipped or imported content
   can share a file with private text (section 7). Default: none.
3. Run the one read-only, content-free prod aggregate (bytes by file type)
   before PR 1 lands, to size the saving. Default: yes.

## 15. Review responses

Review 1 (7c7c6ad24, 3 blocker, 6 major, 6 minor):

- B1 accepted: `content_format/1` copies the index; `Format` module, lint, rename-restore test.
- B2 accepted: rotation on `segmented?`, rotation test.
- B3 accepted, mechanism revised in later rounds: ratio cap, Postgres budget, separate v3 verify queue with backpressure, per-segment inflate gate.
- M1 accepted: server-owned plan from start; the client follows it.
- M2 accepted: P from the plan, retryable `missing_parts` over `1..P`.
- M3 accepted: exact signed lengths, parked bytes 1.0x.
- M4 accepted: dirty by `plain_len`; latency claim restated in round 2.
- M5 accepted: one vendored `segments.ts`, wasm reader, no TS codec logic.
- M6 accepted: `attachments_v3_direct_read`; flags-only prod revert.
- m1 to m6 and the `pick_codec` note accepted (sections 4, 5, 7, 9, 11).

Delta check (955ea3c67, 1 blocker, 6 major, 5 minor):

- N1 accepted: one streaming `read_back_digest` for v2 and v3, sealed bytes in flight capped at 32 MiB, one plaintext at a time; memory table and test.
- N2 accepted, gate redesigned in round 3 (D1 below); verify needs no gate (own queue); latency claim restated (N2c).
- N3 accepted by removal: the per-user lease is replaced by the separate v3 verify queue, so no lease scope, crash expiry or snooze accounting exists, and v2 rows are never serialized.
- N4 accepted with a simpler store: a term in start's existing capacity query over session rows (Postgres, cluster-wide), not a new ledger; retries never re-charged.
- N5 accepted by removal: the client no longer runs a packer; the plan is server-only and returned at start.
- N6 accepted: PR 1 ships one prod release before the write flag; rollback floor enforced by infra CI (round 3); `Format` fails closed on unknown versions.
- N7 accepted: implicit sites in the section 8 table, `stored_object/1` carries the format, `read_back_digest` dispatches once, lint covers stride helpers.
- n1 accepted: retries compare `format` and `sealed_lens`.
- n2 accepted by removal: `core_build` dropped; resume rests on length equality, and a build change that alters lengths restarts the file.
- n3 accepted: v3 start calls carry at most 256 MiB of plaintext; pass 1 not persisted.
- n4 accepted: the digest is over the bytes sealed in pass 2; same-length changes end `hash_mismatch`.
- n5 accepted: "at complete" dropped from the ratio-cap enforcement points.

Delta check 2 (4aafc51dc, 1 blocker, 2 major, 4 minor):

- D1 accepted: the gate covers one segment's fetch, decrypt and inflate and is released before the socket write; round robin across users; the only refusal is `503 verify_pending` (`reason: read_busy`), the one 503 shipped plugins rewind on (checked in code, G14), sent only before headers.
- D2 accepted: start-time backpressure (lane age or pending bytes, runtime `ServiceConfig` values, node-cached maintenance query) sends new files to v2; queue limit from env; format-tagged gauge with a 20-minute v3 alert.
- D3 accepted: the gate lives in `Format.reader/2`, the only v3 opener besides verify, so `?raw=1`, Range reads and the base64 JSON route are all gated (MCP and export read no bytes, round 4); lint and matrix rows added.
- m1 accepted: unique policy `fields: [:worker, :args]`, cross-queue test.
- m2 accepted: memory measured as `:erlang.memory(:binary)` deltas.
- m3 accepted: `release_floor` file plus an infra CI ancestry check; the runbook is section 13 instead of a cited file that does not exist.
- m4 accepted: wording corrected (other users can slow verify via the shared dirty scheduler, within the timeout margin).

Delta check 3 (43f935d57, APPROVE with 1 major, 5 minor):

- A1 accepted: backpressure and the v3 alert measure the lane (oldest `available` job and summed `size_bytes` in `attachment_verify_v3`, from `oban_jobs`), not row age; matrix row for a deploy-cut verify.
- A2 accepted, eager: the v3 branch of `segment_stream` opens its first segment before headers, so Range and HEAD refuse only before headers; matrix row.
- A3 accepted: live upserts land at reconcile, and the 120 s plugin deadline is stated; cheapest fix adopted (committed streams served before first segments); matrix row.
- A4 accepted: web's 30 s retry budget noted in section 6 and runbook step 1.
- A5 accepted: MCP and export dropped as byte readers (none exist); the lint covers any future one.
- A6 accepted: the floor is a full 40-character SHA, checked against `engram_release_sha` through the GitHub compare API (`ahead` or `identical`).

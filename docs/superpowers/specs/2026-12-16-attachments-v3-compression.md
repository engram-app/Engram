# Attachment format v3: compress, then encrypt (design spec)

_2026-12-16. Spec only, no production code. Builds on format v2 and the
direct-to-S3 protocol (`docs/superpowers/specs/2026-12-09-direct-s3-attachments.md`,
"the v2 spec" below); everything not restated here is unchanged from it.
Revised the same day after adversarial review (responses in section 14)._

## 1. Goal and decision record

Goal (Todd, 2026-12-16, "spec and build v3"): attachments that compress
(text, JSON, canvas, SVG, CSV, logs) are stored and transferred compressed.
Encryption, privacy and security stay hard requirements: S3 still only ever
holds our ciphertext, every byte still opens only under the per-file key,
no reader may be made to allocate or decode without a bound, and no account
may buy more server CPU per uploaded byte than a stated ratio.

| # | Decision | Section |
|---|---|---|
| D1 | Per-segment zstd inside GCM: one independent zstd frame per 8 MiB plaintext segment, codec byte per segment inside the ciphertext, choice made by the envelope's existing `:auto` rule, level 3, plus a **ratio cap `R_MAX = 32`**: a segment that would compress past 32x is raw-sealed. No dictionaries. | 4 |
| D2 | **The client plans before it uploads.** A first pass learns every segment's sealed length; start sends that list; the server packs it into parts with one `engram_core` function, signs exact part lengths, and seals the list (the segment index) under the file key. Offsets come from that index on the row. No S3 header object, no padding. | 5 |
| D3 | Every reader decodes into exactly the layout's plaintext length (at most 8 MiB) with the envelope's window cap. Verify decompresses every segment. Server inflate is bounded by the ratio cap, a per-user hourly v3 byte budget, one verify per user per node, and a per-node gate on dirty-scheduler inflates; the NIF goes dirty by plaintext size. Quota stays on plaintext `size_bytes`. | 6 |
| D4 | The length side channel is stated with its real exposure and accepted; no padding, no opt-out by default (Todd question 2); sealed sizes are never served. | 7 |
| D5 | Format 3 has its own AAD domain and binds the plaintext length; every `encryption_version` branch in the server is enumerated and moved onto one predicate; clients negotiate formats; v1, v2 and v3 are read forever. | 8 |
| D6 | Two flags: `attachments_v3` (write) and `attachments_v3_direct_read` (read-side kill switch). Direct uploads only; server-route writes stay v2. PR 1 is forward-fix only once any v3 row exists. | 9 |
| D7 | No re-pack of existing v2 blobs in this initiative. | 10 |

What this is not: end-to-end encryption (unchanged from the v2 spec), and
not a quota change for users (section 6).

## 2. Facts this rests on

| # | Fact | Source |
|---|---|---|
| G1 | The envelope engine already does optional zstd then AES-256-GCM for notes: codec byte inside the ciphertext (0 raw, 1 one zstd frame with content size and checksum), `Mode::Auto` compresses a 64 KiB sample first and keeps zstd only if it saves 10%, inputs under 64 bytes skip zstd, level 3, decode refuses a frame needing a window past `WINDOW_LOG_MAX = 23` (8 MiB), a frame that decodes past its declared size, trailing bytes, or a declared size over the caller's `inflate_max`. Its empty-input and `Mode::None` branch is a *format* choice (format 0), not a codec choice. | `native/engram_core/src/envelope.rs` (`seal` ~:180-220, `decompress` ~:88-128, `open`) |
| G2 | v2 sealed segment = `nonce(12) \|\| ct \|\| tag(16)`, `OVERHEAD = 28`, AAD = `"attachments\0segment\0" \|\| upload_id(16) \|\| index:u32 \|\| count:u32 \|\| final:u8`; segment `i` at `i * (PART_SIZE + 28)`; `PART_SIZE = 8 MiB`, `MAX_PARTS = 10,000`; `HASH_CHUNK = 8 MiB` is independent of the part size. | `native/engram_core/src/segment.rs` |
| G3 | The wasm build of `engram_core` already compiles zstd's C sources with the pinned wasi-sdk clang, but no wasm export calls zstd today, so the linker may strip it and `wasm_guard`'s no-imports check has never seen zstd code linked in. | `native/engram_wasm/build.sh`, `native/engram_wasm/src/lib.rs`, `engram_core/Cargo.toml` |
| G4 | S3 multipart: every part but the last is 5 MiB to 5 GiB; parts need not be equal; at most 10,000 parts; `CompleteMultipartUpload` fails `EntityTooSmall` otherwise. | AWS S3 multipart limits (F5 in the v2 spec) |
| G5 | Quota is `sum(size_bytes)` over live rows, plaintext size. | `Engram.Attachments.storage_usage` (`attachments.ex` ~:3354) |
| G6 | `encryption_version` is branched on at exactly these places in `lib/` today: `attachments.ex:1083` (whole-file read), `:1177` (`segment_stream`), `:1745-1757` (`content_format/1`, copied into tombstones; anything not 2 becomes v1), `:3555` (`v2_row_attrs/3`, the server-route row builder), `attachment.ex:179` and `:196` (inclusion and `validate_content_format`), `direct.ex:1011` (download target: not 2 is `:via_server`), `crypto/user_dek_rotation.ex:744` (2 rewraps the file key, anything else re-encrypts the blob as v1). | `grep -rn encryption_version lib/` |
| G7 | Flags are `ServiceConfig` overrides (`direct_attachments: :boolean`, `:db_fallback`), flipped by a reviewed flags PR; the socket advertises features per credential. | `service_config/overrides.ex:130,217`, `user_channel.ex:66,83` |
| G8 | Attachment `mime_type` and `size_bytes` are plaintext columns; paths are encrypted. | `attachment.ex:46-47` |
| G9 | `segment_open` and `segment_seal` are `sized` NIFs: inline up to `@inline_max = 16_384` **input** bytes, dirty above. Prod has one dirty CPU scheduler, shared with keyword encodes on writes. | `lib/engram/native.ex:71-73,103-104`, `native/engram_native/src/lib.rs:1494` |
| G10 | The verify queue is `attachment_verify: 4` per node with no per-user partition; Oban OSS has no partitioned queues (that is Oban Pro). | `config/config.exs:251`, `workers/verify_attachment.ex:24-26` |
| G11 | Client sealing and opening live in two diverged copies, `frontend/src/lib/attachment-segments.ts` and `plugin/src/attachment-segments.ts`; the v2 reader rules are partly re-implemented in TS (`openEachSegment`). `direct-transfer-core/core.ts` (vendored, header-hashed) holds only decision rules. The plugin's `Sealer.seal(n)` is random access by part number. | those files, `plugin/src/attachment-transfer.ts:139-151` |

## 3. Design overview

```
Client                                         Phoenix                       S3
 | pass 1: per 8 MiB segment, codec + sealed length (media: 64 KiB sample only)
 | start(format 3, sealed_lens[], first parts' sha256) -> checks, budget, plan
 |                                     (Packer::plan), wrap key, seal index,
 |                                     CreateMPU, persist plan on the session
 | <- part plan, part URLs (signed sha256 + exact length)
 | pass 2: seal segments, assemble each planned part, PUT ------------> checksum
 | complete(digest) ---------------------------> ListParts vs plan, CompleteMPU,
 |                                               commit row P (index copied), verify job
 | download-targets(formats [2,3]) ------------> v3 row: url, file_key, sealed index
 | ranged GET by index offsets ---------------------------------------> bytes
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
  segment holds exactly 8 MiB of plaintext except the last; a 0-byte file is
  one empty final segment. `plain_len(i)` is a pure function of `size_bytes`
  and `i`.
- Sealed segment v3: `nonce(12) || GCM(codec(1) || payload) || tag(16)`,
  `OVERHEAD_V3 = 29`. Codec 0 = raw (payload is exactly `plain_len(i)`
  bytes); codec 1 = one zstd frame with content size and checksum (the
  envelope's frame settings). Any other codec byte fails.
- **Codec per segment, not per file.** A PDF or a PPTX mixes compressible
  and incompressible regions; one byte per 8 MiB is free. The codec byte is
  inside the ciphertext: authenticated by GCM, hidden until the tag checks.
- **The codec choice is the envelope's, not a copy.** `envelope::seal`'s
  codec choice (under `MIN_ZSTD` raw; `Auto` samples 64 KiB and keeps zstd
  only if it saves 10%; zstd kept only if strictly smaller) is extracted
  into one `pub(crate) fn pick_codec(plain, mode) -> (u8, Cow<[u8]>)` used by
  `envelope::seal` and `segment::seal_v3`. The empty-input and `Mode::None`
  branch stays in `envelope::seal`: it picks format 0, which is not a codec.
  `decompress` gets a sibling `pub(crate) fn inflate_exact(frame, len)` that
  also requires the frame's declared content size to equal `len`. Golden
  vectors of today's envelope output (format 0 empty, format 1 raw, format 1
  zstd) are added before the refactor and must pass before and after it.
- **Ratio cap `R_MAX = 32`** (one constant in `engram_core`). `seal_v3`
  keeps zstd only if `payload_len * R_MAX >= plain_len(i)`; otherwise it
  raw-seals. So every v3 segment satisfies `sealed_len(i) >= floor(i) =
  OVERHEAD_V3 + ceil(plain_len(i) / R_MAX)`. Why: it caps how much server
  inflate one uploaded byte can buy (section 6). Why 32: text, CSV, JSON and
  canvas typically compress 3x to 10x and stay well under it; what exceeds
  it is zero-filled or degenerate data (disk images, padded exports), which
  then costs us storage instead of CPU. The cap is enforced at three places:
  the sealer, the server's plan check at start, and every reader (a segment
  shorter than its floor is refused before any decrypt or inflate).
- **Level 3** (`envelope::LEVEL`, one constant): the envelope already proved
  its window stays under 2^23 at level 3; higher levels cost several times
  the CPU on phones for a few percent; media never reaches the full pass.
- **No dictionaries, no cross-segment context.** Each frame is independent:
  ranged reads stay possible, and no compression state spans two segments,
  two files or two users.
- **Two passes on the client (D2), and their cost.** Pass 1 computes each
  segment's codec and sealed length without keeping the bytes: for a
  segment the sample rejects (all media), that is a 64 KiB read and a 64 KiB
  compress, and the length is `plain_len + 29` with no further read. For a
  compressible segment it is a full read and compress. Pass 2 compresses
  again and seals. zstd output is deterministic for the same input, level
  and library build, so pass 2 reproduces pass 1's lengths; a mismatch
  (the file changed on disk between passes) aborts the session and restarts
  the file. So compressible data is compressed twice; media is read about
  1% extra.
- **Client CPU (estimate, not measured).** Media: about a millisecond per
  8 MiB segment. Compressible data: native zstd level 3 is commonly a few
  hundred MB/s per core on desktop; wasm on a mid-range phone could be 3 to
  5 times slower, so 100 to 200 ms per compressible 8 MiB segment per pass.
  Decompression is several times faster. PR 1 measures native and wasm
  (node) and records the numbers; if a phone exceeds 300 ms per segment the
  client yields between segments, and the web app keeps the loop off the UI
  thread.

### AAD v3 (D5)

`"attachments\0segment\0v3\0" || upload_id(16) || index:u32 || count:u32 ||
final:u8 || plain_len:u32`, fixed width, big-endian.

- The new prefix is a domain separator: a v2 segment never opens as v3 or
  the reverse, even under the same key and upload id.
- `plain_len` is bound because the sealed length no longer implies it. The
  reader takes `plain_len` from its own layout (the row's `size_bytes`),
  never from the segment; the final segment's `plain_len` pins the total.
- The codec is bound by being inside the GCM plaintext; it is not repeated
  in the AAD, because the reader cannot know it before decrypting.
- No version byte inside the segment: the format lives on the row
  (`encryption_version = 3`) and in the AAD prefix.

### Reader rules v3 (`engram_core::segment::ReaderV3`, used by the NIF and wasm)

v2's rules (index in range, each once, exactly one final segment and it
comes last, nothing trailing), plus: the sealed index opens and is exactly
`4 + 4 * count + 28` bytes with `count` from the layout (checked before any
decrypt); each segment's sealed length equals its index entry and is at
least `floor(i)`; the decrypted body is non-empty; codec 0 body length
equals `plain_len(i)`; codec 1 body goes through `inflate_exact(body,
plain_len(i))`; the index total equals the object size read.

### One client implementation (Rust plus one vendored TS module)

AES-GCM stays in WebCrypto on clients (hardware AES, v2 spec section 4).
Everything else is in wasm, and TS never reads a codec byte or checks a
length:

- wasm exports: `plan_lengths(segment plaintext) -> sealed_len` (pass 1),
  `frame_v3(plain, index) -> body` (codec choice, ratio cap, `codec ||
  payload`), the v3 AAD, `Packer::plan(lengths)`, `Index::open`, and a
  `ReaderV3` that TS feeds each WebCrypto-decrypted body to and that returns
  the plaintext or a sticky error (`open_body_v3(body, index, count,
  plain_len)` inside).
- The TS glue (WebCrypto calls, the pass 1 and pass 2 loops, ranged reads by
  index) moves out of the two diverged `attachment-segments.ts` copies into
  `direct-transfer-core/segments.ts`, a sibling of `core.ts` under the same
  header hash and drift workflow. The v2 path moves there too and switches
  from the TS `openEachSegment` rules to the wasm `Reader`, so v2 and v3
  share one reader. The plugin deletes its copy and vendors the module byte
  for byte (PR 2).

## 5. Where the bytes are: plan at start (D2)

A compressed segment can be a few hundred bytes (or, with the ratio cap, as
little as 1/32 of its plaintext), so v3 has no fixed strides, and a segment
can no longer be an S3 part (G4).

| Option | Verdict |
|---|---|
| Fixed-size padded parts | Rejected: removes the saving. |
| Fixed 8 MiB windows of the sealed stream, segments straddling parts | Rejected: re-sealing a lost part's straddling segment draws a new nonce, so the previous part must be rebuilt too, back to part 1. |
| Header or footer object in S3 | Rejected: one more GET per download and resume, one more object to version, delete and verify. |
| Greedy packing decided while uploading (first draft) | Rejected in review: which segments form part k depends on every earlier sealed length, so a client that restarted (or updated its core) cannot rebuild part k or send a matching index; `part_count` and `missing_parts` were undefined; per-part lengths could only be bounded loosely (up to 2.4x of the declared size parked). |
| **Plan at start: lengths first, server-computed part plan, exact signed lengths** | **Chosen.** |

### The plan

- Start (per file): `{..., format: 3, size_bytes, core_build, sealed_lens:
  [u32; count], parts: [{n, sha256}]}` for the first batch. `count` must
  equal the layout's count; each entry must be in `[floor(i), plain_len(i) +
  29]`. Refusals here are per file, before any S3 call, as `400
  bad_segment_plan` (a client bug).
- `Packer::plan(sealed_lens)` (`engram_core`, the one packing function, run
  by the client and by the server; the server never takes a part plan from
  the client): walk segments in order, close a part once it holds at least
  `PART_MIN = 5 MiB`; the last part takes the rest. Every non-last part is
  5 MiB to `PART_MAX = PART_MIN - 1 + 8 MiB + 29` (about 13 MiB); parts
  never split a segment; parts <= segments <= 10,000. An 80 GB file of zeros
  is no longer a few MB (ratio cap): it is at least 2.5 GB sealed.
- The server stores on the session row: `part_count = P`, the per-part
  exact sealed lengths (from the plan), `sealed_size = sum`, `core_build`,
  and the **segment index** sealed under the file key (below). `part_size`
  is null for format 3. It signs every part URL with that part's exact
  length and the client's SHA-256, as v2 signs `part_bytes(n) + 28`.
- What v2 derived from `part_size`, v3 reads from the plan: the expected
  size of part n, `sealed_total` (= `sealed_size`), the batch bound by
  summed `part_count` on complete (`direct.ex:722`), the `ListParts` page
  bound (`ceil(P / 1000)`), and `missing = 1..P` for `missing_parts`
  (`direct.ex:761-795`).
- **Parked bytes, exact again.** Because every part URL is signed for its
  planned length and `n <= P`, a client can park at most `sealed_size <=
  size_bytes + count * 29` bytes in open parts: the same 1.0x bound as v2
  (the first draft's 1.63x figure was wrong; the true greedy-signing worst
  case was about 2.4x for 3-segment files). Quota already holds
  `size_bytes` while the session is open.
- Start body bound: at most 10,000 `sealed_lens` entries per start call
  (40 KB), in addition to v2's 50 files and 64 MiB of sealed parts.

### Resume (deterministic)

- The plan is the server's: a start retry with the same `client_upload_id`
  (v2 idempotency) returns the stored plan and fresh URLs. The client
  re-seals only the segments of the parts it still needs (pass 2 restricted
  to those segments), so `Sealer.seal(n)` stays random access by part
  number, through the plan.
- If any re-sealed segment's length differs from the plan (a different
  `core_build`, or the file changed), the client aborts the session (v2
  "abort before fallback") and restarts the file as a new session. It
  checks this before any PUT, and S3's signed length would refuse the PUT
  anyway. A client whose `core_build` differs from the session's skips
  straight to the restart.
- Complete: `{upload_id, plaintext_digest}` (no index: the server already
  has it). In order: `ListParts` (pages bounded by P); any part of `1..P`
  missing is the **retryable** `{missing_parts: [..]}` answer, session kept;
  then every part's size must equal its planned length (unreachable for an
  honest client: S3 enforces the signed length) and parts above P must not
  exist, else terminal. The rest of v2 section 5 step 3 is unchanged,
  including the identical check (hashes are format-independent). At most
  10,000 parts in total per complete call, as v2.

### The segment index

- Plaintext: `count:u32 || sealed_len_0:u32 || ... `, at most 40 KB.
  Offsets are prefix sums (`Index::range(i) -> (offset, len)` in
  `engram_core`).
- Sealed by the **server at start**, right after it wraps the client's file
  key (it holds the plaintext key at that moment and drops it after), with
  `envelope::seal(.., Mode::None, ..)` (format 0, no new sealer) and AAD
  `"attachments\0segment-index\0v3\0" || upload_id(16) || count:u32`.
  Stored as `nonce || ct || tag`, exactly `4 + 4 * count + 28` bytes, on the
  session row and then copied to the attachment row (`segment_index bytea`).
  Every opener checks that exact length before decrypting.
- Why sealed: per-segment compressed sizes are a finer content fingerprint
  than the total size; sealed, a database dump, backup or the maintenance
  role sees only its length (which reveals `count`, already derivable from
  `size_bytes`). Why the file key and not the DEK: a DEK rotation only
  rewraps the file key, so the index needs no rotation step, and a client
  opens it with the key `download-targets` already hands it.
- The index is trusted no further than that: verify opens every segment at
  the index's offsets, and a wrong offset or length fails GCM.

### Download

- `download-targets` request carries `formats: [2, 3]`; a v3 item adds
  `{format: 3, segment_index}` to v2's fields. `sealed_size` is not served
  (the client gets it as the index total).
- Responses cap the total `segment_index` bytes at 1 MiB; items past the cap
  answer `{retry: true}` and the client asks for them in the next call. Most
  rows are one segment (36 bytes).
- The client opens the index, maps a wanted plaintext range to whole
  segments, and issues one ranged GET per run of adjacent segments: a run is
  extended while it stays under 8 MiB of sealed bytes, and a single segment
  is always one GET whatever its size.
- Resume and expiry rules are v2's (same `storage_version_id` and
  `upload_id`, else restart from segment 0).

## 6. Bombs, verify cost and quota (D3)

### Per-decode bounds

- Every reader decodes a segment into at most `plain_len(i) <= 8 MiB` from
  its own layout, through `inflate_exact`: declared size equal to it,
  decoded size equal to it, window at most 2^23, nothing trailing. A
  segment shorter than `floor(i)` is refused before decrypt.
- The sum of `plain_len(i)` is `size_bytes`, accepted at start against plan
  and quota, and the AAD binds each `plain_len`.
- A reader holds one sealed segment (at most 8 MiB + 29) and its plaintext
  (at most 8 MiB) per in-flight segment.

### Scheduler (dirty by plaintext size)

- The v3 open NIF is not a `sized` NIF chosen by input bytes (G9): a
  300-byte sealed segment can inflate to 8 MiB. `Native.segment_open_v3`
  picks the dirty variant when `plain_len(i) > @inline_max`, decided in
  Elixir from the layout and passed in, and inline only below it. Seal goes
  dirty by plaintext size too (it already does, its input is plaintext).
- **Per-node dirty budget.** Every v3 inflate on the server (verify,
  `?raw=1`, MCP reads, export) passes a node-local gate,
  `Engram.Attachments.InflateGate`, at most 2 concurrent v3 segment opens
  per node, FIFO, callers wait (never refused). With one dirty CPU
  scheduler (G9) that is one running and one queued, so a keyword encode on
  a write waits behind at most two segment inflates, about 20 to 30 ms
  (estimate: an 8 MiB inflate is on the order of 10 ms). Raw (codec 0)
  segments only decrypt, as v2 segments do today, and skip the gate.

### Verify: decompresses everything, cost bounded per user

Verify must decompress: `content_hash` is over plaintext, and a frame that
authenticates but does not decode (a client zstd bug) is what verify exists
to catch. A decode failure is `verified = false`, `verify_failure =
open_failed`. Reads go in byte windows of up to 8 MiB covering whole
segments, at most 4 windows in flight per job (about 64 MiB, v2's figure);
GET count per file is at most v2's.

The first draft let a client upload a few MB that verify inflates to
78 GiB, and the global 4-slot queue (G10) let one account hold every slot.
Four bounds close it:

1. **Ratio cap** (section 4): verify inflates at most 32 bytes per stored
   byte, checked at start, at complete and in the reader.
2. **Per-user hourly v3 budget**: a user may start at most
   `V3_HOURLY_PLAINTEXT_BYTES = 20 GiB` of format-3 plaintext per rolling
   hour (one constant, in `Engram.Attachments.Direct`; charged at start
   from `size_bytes`, refunded on abort). Over it, start answers that file
   `format_unsupported` and the client seals it as v2, where verify cost
   equals upload cost. At about 10 s of verify per GB that is at most about
   200 s of verify per user per hour (estimate).
3. **One verify per user per node**: the job takes a node-local lease keyed
   by `user_id` (a `Registry` entry) for its run; if another of that user's
   jobs holds it, it snoozes 30 s. These snoozes are counted in their own
   `meta["user_busy"]`, not against v2's 10-snooze cap, because the holder
   is making progress; the backlog they wait on is bounded by bound 2.
   (Oban OSS has no partitioned queues, G10, so the lease is ours.)
4. **The inflate gate** above bounds node CPU whatever the user mix.

Timeout stays `2 min + 15 s per GB of size_bytes`; inflate adds an estimated
1 to 2 s per GB (not measured).

### `?raw=1` and other server reads

Old clients, MCP reads and export read v3 rows through the server, which
inflates. Bounds: the ratio cap (at most 32x the S3 bytes read), the
inflate gate (node CPU), and the plaintext served is the same as v2's
`?raw=1` serves for a v2 row today, so egress per plaintext byte is
unchanged. No new refusal is added on reads: shipped plugin builds treat a
failed pull as dropped (v2 spec section 4), so throttling there would lose
downloads. The served bytes are counted by format (section 11), and the
prod flag waits on plugin adoption (section 9).

### Quota

On plaintext `size_bytes`, unchanged: users and plan limits think in file
sizes, a stored-bytes quota would make the same file cost different amounts
by format and content, and it would make the stored size user-visible
(section 7). The new nullable `sealed_size bigint` on the row is for cost
metrics only and is never served.

## 7. Length side channel (D4)

Plainly: with v2, anyone who sees an object's or a PUT's size learns the
file's exact plaintext size. With v3 they learn its compressed size, which
also depends on content. Who can see it: any on-path network observer of
the user's uploads and downloads (TLS hides bytes, not sizes), and
AWS-side observers of the bucket. For notes the compressed size sits only
in Postgres (clients send notes uncompressed over TLS), so this exposure is
**wider than notes'**, not the same.

What it enables: stronger "is this the known file X?" confirmation, and in
principle a CRIME/BREACH-style attack: an attacker who gets chosen bytes
into the same 8 MiB segment as a secret, and watches the compressed size
across many re-uploads, can guess the secret byte by byte. Outside-controlled
bytes do reach attachment files: third-party Obsidian plugins (web
clippers, RSS and Readwise importers, Excalidraw or canvas embeds) write
them into vault files, and Engram re-uploads each change. The attack still
needs all of: attacker bytes and a secret in one segment of one file, an
attacker who controls those bytes adaptively, and repeated observation of
that user's traffic or bucket.

Decision: accept, no padding, and no opt-out by default (Todd question 2,
now with this exposure stated). Reasons and limits:

- Third-party MCP agents write only through the server route, which stays
  v2 (section 9), and cannot call `download-targets`; an agent that reads
  the vault reads plaintext and needs no oracle.
- Sealed sizes are never in API responses (the owner's own index aside),
  never in logs with an identifier; the savings metric is aggregated by
  mime class only. The segment index is sealed (section 5).
- Padding to buckets only raises the observations needed and costs part of
  the saving. If a concrete chosen-plaintext path appears, the escape hatch
  is to raw-seal the affected types (one rule in `seal_v3`'s caller), which
  every reader already accepts.

## 8. Versioning and every format branch (D5)

### One predicate, every branch enumerated

`Attachment.segmented?/1` (`encryption_version in [2, 3]`) and
`Attachment.format/1` become the only places that compare
`encryption_version`; every site in G6 is moved onto them in PR 1:

| Site | v3 behaviour |
|---|---|
| `attachments.ex:1083` whole-file read | `segmented?`: unwrap the file key, stream segments through the format's reader (v2 `Reader`, v3 `ReaderV3` with the index). |
| `attachments.ex:1177` `segment_stream` | v3: ranges from `Index::range`, windows as in section 6, opens through the inflate gate. |
| `attachments.ex:1745` `content_format/1` (tombstones on rename, move, delete) | `segmented?` copies the key columns and `upload_id`, `segment_size`, `segment_count`, plus `segment_index` and `sealed_size` for 3. Without this a v3 tombstone is stamped v1 with a nil nonce and restore breaks (review B1). |
| `attachments.ex:3555` `v2_row_attrs/3` (server-route writes) | stays v2, and also clears `segment_index` and `sealed_size` (as it clears `content_nonce` today), so a server-route write over a v3 row leaves no stale index. The direct v3 commit builds its attrs through the same function with a format argument, so a row is still built in one place. |
| `attachment.ex:179`, `:196` changeset | inclusion `[1, 2, 3]`; `validate_content_format` requires `segment_index` and `sealed_size` (and v2's columns) for 3, and requires them null for 1 and 2. |
| `direct.ex:1011` download target | v3 target when the client listed 3 **and** `attachments_v3_direct_read` is on; otherwise `:via_server`. |
| `user_dek_rotation.ex:744` | `segmented?` rewraps the file key; the index is under the file key and untouched. Without this a v3 row would go to `recrypt_v1_blob` (review B2). |

A lint test in `test/lint/` fails when any file in `lib/` other than
`attachment.ex` compares or pattern-matches `encryption_version` against a
literal, so a future site cannot silently treat 3 as 1.

### Negotiation

- **Readers are forever** and reading v3 on the server is never
  flag-gated, so no flag flip strands a row.
- **Write.** The socket advertises `attachment_formats: [2]` or `[2, 3]` (3
  only with `attachments_v3` on and a credential the direct routes accept).
  A client plans v3 only if 3 is advertised. Start may still answer a file
  `{error: "format_unsupported", formats: [2]}` (flag turned off since the
  advert, or the hourly budget); the client re-seals that file as v2 and
  starts again. This is not a server-route fallback; v2's fallback triggers
  are unchanged.
- **Read.** A client lists the formats it opens in `download-targets`; a v3
  row for a client that did not list 3 (every shipped build) answers `{via:
  "server"}` and is read through `?raw=1`. No client release is required
  before the flag goes on.
- An overwrite through the server route turns a v3 row into v2 (same hash,
  no event beyond the write's own).

## 9. Rollout, flags and kill switches (D6)

- **`attachments_v3`** (write): `ServiceConfig` boolean, `:db_fallback`,
  in the `FlagKeysTest` list. Off: the socket stops advertising 3; start
  answers `format_unsupported` for 3; open v3 sessions keep `part-urls` and
  complete; existing v3 rows keep being served and verified.
- **`attachments_v3_direct_read`** (read-side kill switch, default on):
  off makes `download-targets` answer `{via: "server"}` for every v3 row, so
  a bad v3 reader in a shipped web or plugin build is routed around through
  `?raw=1` without a client release. Same registration as above.
- **Scope: direct uploads only.** The server route (single-request,
  chunked, MCP, heal pushes) keeps writing v2: the heal path exists to
  escape client sealing bugs with server-sealed, born-verified rows, and
  those must not depend on the new sealer while it is new. Direct v3 writes
  are read back by verify; the verify failure counter (tagged by format and
  client version) is the canary.
- **Revertibility.** Once `attachments_v3` has been on in an environment and
  a v3 row exists there, PR 1 (the server reader and the dispatch fixes) is
  forward-fix only: reverting it would leave v3 rows to v1/v2 code. The
  revert for prod is always a flags PR (write off, and read off if a client
  reader is at fault), never a code revert. Each flag-on PR ships with its
  pre-built, green revert PR.
- **Order:** PR 1 merged with both flags at their defaults (write off) ->
  staging write on and the matrix below -> PR 2 (plugin) released -> prod
  write on only once at least 80% of active plugin installs run a build that
  lists format 3 (existing client-version telemetry), so most v3 reads go
  direct rather than through Phoenix (Todd's yes for prod).

### Staging matrix (each run per runtime: web, desktop Obsidian, mobile Obsidian iOS and Android)

| Case | Expected |
|---|---|
| Part PUT longer or shorter than its planned length | 403 from S3 |
| Part PUT with a wrong `x-amz-checksum-sha256` | 400 from S3 |
| `sealed_lens` with a wrong count, an entry below its floor or above `plain_len + 29` | start `400 bad_segment_plan`, no S3 call |
| One part never PUT, then PUT | complete answers retryable `missing_parts: [n]`; the retry completes without re-uploading other parts |
| Resume after an app restart with sealed bytes lost | the start retry returns the plan; only the missing parts are re-sealed and PUT |
| Resume across an app update that changes `core_build` | the client aborts and restarts the file; no terminal refusal, no stuck session |
| File changed on disk between pass 1 and pass 2 | length mismatch detected before the PUT; session aborted, file restarted |
| Segment inflating past `R_MAX` (zero-filled file) | sealer raw-seals it; a hand-built segment under its floor is refused at start and by the reader |
| Zstd bomb segment (declares `plain_len + 1`, or window 2^24) | verify F `open_failed`; worker memory flat |
| 20 GiB zero-ish v3 file from account A while account B uploads small files | B's verifies finish on time; A's second concurrent job snoozes `user_busy`; A's next v3 start past 20 GiB in the hour gets `format_unsupported` and goes v2 |
| `?raw=1` of a large v3 file by a shipped plugin | served; node inflate gate never exceeds 2; write latency of a note save during it recorded |
| Inline-sized sealed segment with an 8 MiB `plain_len` | runs on the dirty variant (telemetry `dirty: true`) |
| Ranged GET of a middle segment of a 100 MB text file, and a run of tiny segments | correct plaintext; one GET per run under 8 MiB |
| Overwrite during a download | pinned version finishes, then the new one downloads |
| Rename and delete a v3 file, then restore | the tombstone keeps format 3 and its index; the restored file opens |
| DEK rotation for a user with v3 rows | file keys rewrapped, no blob recrypt, every v3 row opens after |
| Server-route write over a v3 row | row is v2 with `segment_index` and `sealed_size` null; opens |
| Tenant isolation: foreign path, upload id or index | 404 with no URL, key or index; 409 on start |
| v2 and v3 of the same file | same `content_hash`; the second adopts, no new version |
| Shipped plugin meets a v3 row | `via: server`, `?raw=1` serves plaintext |
| `attachments_v3_direct_read` off | every v3 target is `via: server`; clients read through `?raw=1` |
| `attachments_v3` off mid-upload | the open v3 session completes; the next start re-seals as v2 |
| 0-byte file, exactly 8 MiB, 8 MiB + 1 | one 29-byte segment; one segment; two segments |
| Mixed-codec file (PDF, image-heavy PPTX, 30 MB CSV) | opens byte-identical |
| Phone timing for a 64 MB compressible file, both passes | recorded per runtime in the PR |

## 10. Re-pack of existing v2 blobs (D7)

Out of scope. A later job could re-seal v2 rows as v3 (hash unchanged, no
broadcast), but the bucket keeps noncurrent versions for 90 days (v2 spec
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

So the total saving depends on the byte mix: likely single-digit percent
for media-heavy vaults, large for text-heavy ones.

Measuring without reading content or decrypting paths:

1. **Before build (proposed, read-only, needs a yes as a prod read):** one
   aggregate on the maintenance pool, `sum(size_bytes)` and row count by
   `mime_type` over live rows (plaintext columns, G8), then apply the table.
2. **After launch:** counters tagged only by format and mime class (image,
   video, audio, pdf, office, text, other), no user, no path, no per-file
   log line: plaintext and sealed bytes at each v3 complete, and plaintext
   bytes served through `?raw=1` by row format (the old-client proxy cost).

Cost notes: storage and egress fall by the saving; S3 requests fall for
compressible files; old clients reading v3 through `?raw=1` add server
inflate CPU and Phoenix egress until they update (hence the adoption gate);
clients compress compressible data twice; the wasm module grows by the zstd
code (budget asserted in PR 1).

## 12. Work breakdown (one initiative, one PR per repo)

Rules for every PR: TDD (failing test first, named in the PR), no test
modified to pass, Rust for all pure logic, no em dashes, signed commits,
targeted tests only on shared boxes, CI is the proof.

### PR 1: backend repo (`engram-app/Engram`): engram_core + server + web, write flag off

Core (`native/engram_core`, `native/engram_wasm`):
- Golden vectors of today's envelope output first; then extract
  `pick_codec` and `inflate_exact`.
- `segment.rs`: `AAD_V3`, `OVERHEAD_V3`, `R_MAX`, `floor`, `seal_v3`,
  `open_body_v3`, `ReaderV3`, `Packer::plan`, `PART_MIN`, `PART_MAX`,
  `Index` (encode, `range`, open with the exact-length precheck; sealing is
  `envelope::seal` format 0). One source of truth for each constant; the
  NIF and wasm re-export them.
- wasm exports as in section 4; `wasm_guard` proves zero imports with zstd
  linked in (G3, first test written); a wasm size budget test.
- Tests first: NIF/wasm cross golden vectors for raw and zstd segments; v2
  segment does not open as v3 and the reverse; wrong `plain_len`, swapped
  codec byte, truncated frame, trailing bytes, frame declaring `plain_len +
  1`, window 2^24, unknown codec, segment under its floor, index of the
  wrong length: all fail before or at decode; ratio cap raw-seals a zero
  segment; `Packer::plan` gives every non-last part in `[PART_MIN,
  PART_MAX]` with no split segment; 0 B, 8 MiB, 8 MiB + 1; bench of native
  and wasm compress and inflate per 8 MiB for text and JPEG.

Server (`lib/engram/...`):
- Migration (additive): nullable `segment_index bytea`, `sealed_size
  bigint`, `core_build text`, per-part planned lengths on the session table;
  `segment_index`, `sealed_size` on `attachments`.
- `Attachment.segmented?/1` and `format/1`, every G6 site moved onto them
  (section 8 table) and the lint test.
- `Native.segment_open_v3` dirty by `plain_len`; `InflateGate`.
- `Direct`: start with plan, budget, index sealing; `part-urls` from the
  plan; complete with P, `missing_parts`, exact lengths; `download-targets`
  with `formats`, the read flag and the 1 MiB index cap.
- `Verify`: v3 windows, the per-user lease and `user_busy` snoozes.
- Flags `attachments_v3`, `attachments_v3_direct_read`; socket
  `attachment_formats`; the section 11 counters.
- Tests first: rename then restore a v3 file and read it; rotate a user
  with a v3 row and read it; server-route write over a v3 row clears the
  index; changeset refuses 3 without an index and 2 with one; bad plan
  refusals at start; `missing_parts` retry; exact signed lengths; the
  budget falls back to `format_unsupported`; one verify per user per node;
  inflate gate concurrency never above 2; dirty variant chosen for an
  inline-sized input with 8 MiB `plain_len`; `via: server` for a client
  without 3 and with the read flag off; `?raw=1`, MCP read and export open
  v3; verify marks a bomb and a shifted index F `open_failed` and a good v3
  row V; v2/v3 same hash adopts; log and Sentry capture tests cover
  `sealed_lens` and `segment_index`; query budget for `download-targets`
  and its response-size cap.

Web (`frontend/`):
- `direct-transfer-core/segments.ts` (moved out of
  `frontend/src/lib/attachment-segments.ts`, under the header hash) with v2
  and v3 sealing and opening through wasm; two-pass upload, plan-driven
  resume, ranged reads by index; `formats` in download-targets; the
  `format_unsupported` re-seal path. The plugin drift job goes red until
  PR 2, which is expected and called out in the PR.
- Tests first: core verdict tests for `format_unsupported`, `missing_parts`
  and v3 targets; seal-then-open round trip through the real wasm for a
  mixed-codec file; resume re-PUTs only missing parts; length mismatch on
  pass 2 restarts; UI thread not blocked longer than one segment.

### PR 2: plugin repo (`engram-app/Engram-obsidian`)

- Bump the pinned `engram_core` git dep to PR 1's merge commit; vendor
  `core.ts` and `segments.ts` (header hash matches, drift workflow green);
  delete `plugin/src/attachment-segments.ts`; route `Sealer.seal(n)` through
  the plan; advertise `formats: [2, 3]`.
- Tests first: vendored-hash check; round trip with the real wasm on
  desktop and the mobile build; resume after a lost part re-PUTs only that
  part; resume across a `core_build` change restarts; temp-file rule (v2
  spec section 6) on a failed inflate.

### PR 3 and 4: infra (`engram-infra`)

- PR 3: `attachments_v3 = true` on staging, then the staging matrix.
- PR 4: prod write flag on once the adoption gate holds, with its pre-built
  green revert PR. Needs Todd's yes.

## 13. Open questions for Todd

1. Quota stays on the file's real size, so users get no extra space from
   compression; the saving is ours. Default: yes.
2. No privacy opt-out for compression, knowing that compressed sizes are
   visible to network and AWS-side observers and that clipped or imported
   content can share a file with private text (section 7). Default: none.
3. Run the one read-only, content-free prod aggregate (bytes by file type)
   before PR 1 lands, to size the saving. Default: yes.

## 14. Review responses

Review of 7c7c6ad24 (REQUEST_CHANGES, 3 blocker, 6 major, 6 minor). One line
per finding:

- B1 accepted: section 8 table (`content_format/1` copies the index), one predicate, lint test, rename-restore test.
- B2 accepted: rotation dispatch on `segmented?`, rotation test.
- B3 accepted with a different (a): Oban OSS has no partitions, so a node-local per-user lease; plus (b) the hourly budget and (c) `R_MAX = 32` at seal, start and read, plus the inflate gate; `?raw=1` bounded by ratio and gate, not refused (shipped plugins drop failed pulls).
- M1 accepted with a different mechanism: the server-computed plan from start (lengths first) replaces client-persisted mapping; `core_build` on the session; the "honest client cannot reach it" claim is now true because lengths are server-signed.
- M2 accepted: P from the plan, `missing_parts` over `1..P` before length checks, `sealed_total` and page bounds from the plan.
- M3 accepted: the plan restores exact signed lengths, so parked bytes are 1.0x; the old figure is corrected in section 5.
- M4 accepted: dirty by `plain_len`, per-node dirty budget via the inflate gate.
- M5 accepted: one vendored `segments.ts` plus wasm `ReaderV3`; TS never reads a codec byte.
- M6 accepted: `attachments_v3_direct_read`; PR 1 forward-fix only, prod revert is a flags PR.
- m1 accepted: section 7 restated (network and AWS observers, third-party plugin content); Todd question 2 reworded.
- m2 accepted: `sealed_size` not served.
- m3 accepted: index sealed by `envelope::seal` format 0, exact-length precheck everywhere, test.
- m4 accepted: run rule restated, one segment is always one GET.
- m5 accepted: 80% plugin adoption gate before prod write on, `?raw=1` bytes by format counted.
- m6 accepted: 1 MiB index cap per response with `retry`, response-size test.
- Note on `pick_codec` accepted: the format 0 branch stays outside it; golden vectors cover format 0 empty, format 1 raw and zstd.

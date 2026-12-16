# Attachment format v3: compress, then encrypt (design spec)

_2026-12-16. Spec only, no production code. Builds on format v2 and the
direct-to-S3 protocol (`docs/superpowers/specs/2026-12-09-direct-s3-attachments.md`,
"the v2 spec" below); everything not restated here is unchanged from it._

## 1. Goal and decision record

Goal (Todd, 2026-12-16, "spec and build v3"): attachments that compress
(text, JSON, canvas, SVG, CSV, logs) are stored and transferred compressed.
Encryption, privacy and security stay hard requirements: S3 still only ever
holds our ciphertext, every byte still opens only under the per-file key,
and no reader may be made to allocate or decode without a bound.

Decisions in this spec, each with its reason in the section named:

| # | Decision | Section |
|---|---|---|
| D1 | Per-segment zstd inside GCM: one independent zstd frame per 8 MiB plaintext segment, codec byte per segment inside the ciphertext, choice made by the envelope's existing `:auto` rule (64 KiB sample, keep only if it saves 10%), level 3 (the envelope's `LEVEL`). No dictionaries. | 4 |
| D2 | Segments are packed whole into S3 parts (each part at least 5 MiB except the last), and byte offsets come from a **segment index** sealed under the file key and stored on the attachment row. No S3 header object, no padding. | 5 |
| D3 | Every reader decodes into exactly the plaintext length the layout gives for that segment (at most 8 MiB), with the envelope's window cap (2^23). Verify decompresses every segment. Quota stays on plaintext `size_bytes`; stored bytes are recorded only for cost metrics. | 6 |
| D4 | The length side channel is stated, accepted, and not mitigated by padding or an opt-out; sealed sizes are never exposed outside the owner's own download targets. | 7 |
| D5 | Format 3 gets its own AAD domain and binds the plaintext length; the server advertises formats, clients fall back to v2; v1, v2 and v3 are read forever. | 8 |
| D6 | New flag `attachments_v3` (independent of `direct_attachments`), direct uploads only; server-route writes stay v2 in this initiative. | 9 |
| D7 | No re-pack of existing v2 blobs in this initiative. | 10 |

What this is not: end-to-end encryption (unchanged from the v2 spec), and
not a quota change for users (section 6).

## 2. Facts this rests on

| # | Fact | Source |
|---|---|---|
| G1 | The envelope engine already does optional zstd then AES-256-GCM for notes: codec byte inside the ciphertext (0 raw, 1 one zstd frame with content size and checksum), `Mode::Auto` compresses a 64 KiB sample first and keeps zstd only if it saves 10%, inputs under 64 bytes skip zstd, level 3, decode refuses a frame needing a window past `WINDOW_LOG_MAX = 23` (8 MiB), a frame that decodes past its declared size, trailing bytes, or a declared size over the caller's `inflate_max`. | `native/engram_core/src/envelope.rs` (`seal`, `decompress`, `open`) |
| G2 | v2 sealed segment = `nonce(12) \|\| ct \|\| tag(16)`, `OVERHEAD = 28`, AAD = `"attachments\0segment\0" \|\| upload_id(16) \|\| index:u32 \|\| count:u32 \|\| final:u8`; segment `i` at `i * (PART_SIZE + 28)`; `PART_SIZE = 8 MiB`, `MAX_PARTS = 10,000`; `HASH_CHUNK = 8 MiB` is independent of the part size. | `native/engram_core/src/segment.rs` |
| G3 | The wasm build of `engram_core` already compiles zstd's C sources with the pinned wasi-sdk clang, but no wasm export calls zstd today, so the linker may strip it and `wasm_guard`'s no-imports check has never seen zstd code linked in. | `native/engram_wasm/build.sh`, `native/engram_wasm/src/lib.rs`, `engram_core/Cargo.toml` |
| G4 | S3 multipart: every part but the last is 5 MiB to 5 GiB; parts need not be equal; at most 10,000 parts; `CompleteMultipartUpload` fails `EntityTooSmall` otherwise. | AWS S3 multipart limits (also F5 in the v2 spec) |
| G5 | Quota is `sum(size_bytes)` over live rows, plaintext size. | `Engram.Attachments.storage_usage` (`attachments.ex` ~:3354) |
| G6 | The row's format is `encryption_version` (1 or 2, `validate_inclusion` in `Attachment.changeset`); `download-targets` answers `:via_server` for anything but 2. | `attachment.ex:179`, `direct.ex:1011` |
| G7 | Flags are `ServiceConfig` overrides (`direct_attachments: :boolean`, `:db_fallback`), flipped by a reviewed flags PR; the socket advertises features per credential. | `service_config/overrides.ex:130,217`, `user_channel.ex:66,83` |
| G8 | Attachment `mime_type` and `size_bytes` are plaintext columns; paths are encrypted. | `attachment.ex:46-47` |

## 3. Design overview

```
Client                                     Phoenix                         S3
 | split plaintext into 8 MiB segments (as v2)
 | per segment: codec = auto(zstd) ; GCM(codec || payload), AAD v3
 | pack whole sealed segments into parts (>= 5 MiB except last)
 | seal the segment index (sealed lengths) under the file key
 | start(format 3, parts[{n, sha256, len}]) ->  checks, wrap key, CreateMPU
 | <- part URLs (signed SHA-256 + length)
 | PUT parts ----------------------------------------------------------> checksum
 | complete(digest, sealed index) --------->  open index, ListParts vs index,
 |                                            CompleteMPU, commit row P, verify job
 | download-targets(formats [2,3]) -------->  v3 row: url, file_key, sealed index
 | ranged GET by index offsets ----------------------------------------> bytes
 | open: GCM, then inflate to exactly the layout's plaintext length
```

Unchanged from v2: the per-file key, its wrap, `content_hash` v2 (over
plaintext, so a v2 and a v3 upload of the same file have the same hash and
adopt each other), multipart-only uploads, the verify job and its state
machine (v2 spec section 12), presigned URL rules, boundary hardening, the
rotation gates, the heal path.

## 4. Crypto and compression (D1)

### Segment format v3

- Plaintext segmentation is v2's: `Layout::for_size(size_bytes)`, every
  segment holds exactly 8 MiB of plaintext except the last; a 0-byte file is
  one empty final segment. The plaintext length of segment `i`,
  `plain_len(i)`, is therefore a pure function of `size_bytes` and `i`.
- Sealed segment v3: `nonce(12) || GCM(codec(1) || payload) || tag(16)`.
  `OVERHEAD_V3 = 29`. `codec` 0 = raw (payload is the plaintext, exactly
  `plain_len(i)` bytes), 1 = one zstd frame with content size and checksum
  (the envelope's frame settings). Any other codec byte fails.
- **Codec per segment, not per file.** A PDF or an archive mixes
  compressible and incompressible regions, and a per-file choice would need
  a first pass over the whole file before sealing segment 0 (a second full
  read on mobile). One byte per 8 MiB is free. The codec byte is inside the
  ciphertext, so it is authenticated by GCM and hidden; the reader learns it
  only after the tag checks.
- **The codec choice is the envelope's, not a copy.** `envelope::seal`'s
  inline choice (empty or under `MIN_ZSTD` raw; `Auto` samples 64 KiB and
  keeps zstd only if it saves 10%; zstd kept only if strictly smaller) is
  extracted into one `pub(crate) fn pick_codec(plain, mode) -> (u8, Cow<[u8]>)`
  that `envelope::seal` and `segment::seal_v3` both call. `decompress` gets a
  sibling `pub(crate) fn inflate_exact(frame, len) -> Option<Vec<u8>>` that
  also requires the frame's declared content size to equal `len`. The
  envelope's byte output must not change: its existing round-trip and
  format tests stay green unmodified, and a golden vector of today's
  envelope output is added before the refactor (section 12, PR 1).
- **Level 3** (`envelope::LEVEL`, one constant). Reasons: the envelope
  already proved its window stays under the 2^23 cap at level 3 (test
  "what seal writes at level 3 stays under the cap"); higher levels cost
  several times the CPU on phones for a few percent; level 1 is not
  materially cheaper for the media that dominates bytes, because media
  never reaches the full pass (the sample rejects it).
- **No dictionaries, no cross-segment context.** Each frame is independent:
  ranged reads stay possible, and no compression state spans two segments,
  two files or two users (a shared dictionary would be a cross-file length
  oracle and a key-management problem).
- **Client CPU (estimate, not measured).** Media (JPEG, PNG, HEIC, MP4,
  ZIP-based Office files) costs one 64 KiB sample compress per 8 MiB
  segment, about a millisecond. Text-like data pays the full level-3 pass;
  native zstd level 3 is commonly a few hundred MB/s per core on desktop
  x86, and wasm on a mid-range phone could be 3 to 5 times slower, so on the
  order of 100 to 200 ms per compressible 8 MiB segment. Decompression is
  several times faster than compression. PR 1 measures native and wasm
  (node) and records the numbers in the PR, per the Rust-first rule; if a
  phone is above 300 ms per segment, the client yields between segments and
  the web app keeps the seal loop off the UI thread. Compressible
  attachments over a few MB are rare in vaults, so total client CPU is
  dominated by the AES and SHA-256 work v2 already does.
- **AES-GCM stays in WebCrypto** on clients (v2 spec section 4). The wasm
  module does everything else: `pick_codec`, building `codec || payload`,
  the v3 AAD, and after WebCrypto decrypts, `inflate_exact`. The NIF uses
  the same functions with ring for AES.

### AAD v3 (D5)

`"attachments\0segment\0v3\0" || upload_id(16) || index:u32 || count:u32 ||
final:u8 || plain_len:u32`, fixed width, big-endian.

- The new prefix is a domain separator: a v2 segment can never open as v3
  or the reverse, even under the same key and upload id.
- `plain_len` is bound because, unlike v2, the sealed length no longer
  implies the plaintext length. With it in the AAD, a segment authenticates
  only if the sealer meant exactly the plaintext length the reader's layout
  expects, and the final segment's `plain_len` pins the file's total size.
  The reader takes `plain_len` from its own layout (from the row's
  `size_bytes`), never from the segment.
- The codec is bound by being inside the GCM plaintext (above); it is not
  repeated in the AAD, because the reader cannot know it before decrypting.
- No version byte inside the segment: the format lives on the row
  (`encryption_version = 3`) and in the AAD prefix.

### Reader rules v3 (in `engram_core`, used by the NIF and wasm)

v2's rules (index in range, each once, exactly one final segment and it
comes last, nothing trailing), plus: each segment's sealed length equals the
segment index entry (section 5); the decrypted body is non-empty; codec 0
body length equals `plain_len(i)`; codec 1 body inflates through
`inflate_exact(body, plain_len(i))`. A whole-file reader also checks the
index's total equals the object size it read.

## 5. Variable sealed sizes: where the bytes are (D2)

A compressed segment can be a few hundred bytes, so a v3 file no longer has
fixed strides, and a segment can no longer be an S3 part (G4: 5 MiB
minimum).

Options considered:

| Option | Verdict |
|---|---|
| Fixed-size padded parts (pad every segment back to 8 MiB) | Rejected: removes the storage and transfer saving, the whole point. |
| Fixed 8 MiB windows of the sealed stream, segments straddling parts | Rejected: keeps v2's exact per-part signed length, but a client that lost its sealed bytes (app restart mid-upload, a case v2 supports by re-sealing) cannot rebuild one part: the straddling segment's head is in the previous part, re-sealing it draws a new nonce, and the cascade runs back to part 1. Every resume becomes a restart. |
| Header or footer object in S3 (index read before ranged GETs) | Rejected: one more GET and round trip per download and per resume, one more object to version, delete and verify, and a second thing that can be missing. |
| **Whole segments packed into parts, offsets from a sealed segment index on the row** | **Chosen.** |

### Packing rule (one function, `engram_core::segment::Packer`)

Append sealed segments in index order to the current part; close the part
as soon as it holds at least `PART_MIN = 5 MiB`. The last part holds what
remains. So:

- every non-last part is 5 MiB to `PART_MAX = PART_MIN - 1 + 8 MiB + 29`
  (about 13 MiB), and parts never split a segment;
- parts <= segments <= 10,000, so S3's part ceiling holds for every v3 file
  v2 could store;
- a lost part is rebuilt by re-sealing only its own segments. Re-sealed
  lengths are normally identical (zstd output is deterministic for the same
  input, level and library version); if they differ (the file changed on
  disk), the part simply has a new length and the index sent at complete
  reflects what was actually uploaded. Part boundaries never feed the
  reader, so this is safe; a mixed-version file is caught by the digest
  and verify exactly as in v2.
- Highly compressible large files collapse: an 80 GB file of zeros is
  10,000 segments of a few hundred bytes each, one part.

### The segment index

- Plaintext: `count:u32 || sealed_len_0:u32 || ... || sealed_len_{count-1}:u32`.
  At most 10,000 entries, 40 KB. Offsets are prefix sums, computed by the
  reader in `engram_core` (`Index::range(i) -> (offset, len)`).
- Sealed by the client under the **file key**, envelope-style
  `nonce(12) || ct || tag(16)`, AAD `"attachments\0segment-index\0v3\0" ||
  upload_id(16) || count:u32`, through one `engram_core` function (seal and
  open). Sent at complete, stored as-is in a new nullable `bytea` column
  `segment_index` on `attachments` (and on the session row until commit).
- **Why sealed, and why under the file key.** The per-segment compressed
  sizes are a finer fingerprint of the content than the total size the row
  already reveals; sealed, a database dump, a backup or the maintenance role
  sees only its length (which reveals `count`, already derivable from
  `size_bytes`). Under the file key rather than the DEK, a DEK rotation
  needs no new step (rotation rewraps the file key only), and a client can
  open it with the key `download-targets` already hands it.
- **Server checks at complete** (before `CompleteMultipartUpload`, terminal
  refusal `{code: "bad_segment_index"}` on any failure; an honest client
  cannot reach it): unwrap the file key (one AES op), open the index; `count`
  equals the layout count; every entry is in `[OVERHEAD_V3, plain_len(i) +
  OVERHEAD_V3]` (a raw segment is the largest a sealer emits, because zstd
  is kept only when smaller); the sum equals the `ListParts` total; every
  part but the last is in `[PART_MIN, PART_MAX]`, the last in `[1,
  PART_MAX]`, part numbers are `1..P` with no gap. The server does not check
  that part boundaries fall on segment boundaries (the reader never uses
  them).
- The index is not trusted further than that: the verify job opens every
  segment at the index's offsets, and a wrong offset or length fails GCM, so
  a lying index ends the row F `open_failed` like any bad seal.

### Upload protocol deltas

- Start: `{..., format: 3, size_bytes, parts: [{n, sha256, len}]}`. `len`
  replaces v2's implied `part_bytes(n) + 28`. The server signs `len` and the
  SHA-256 into each URL as v2 does, accepting `1 <= len <= min(PART_MAX,
  max_sealed(size_bytes))` and `n <= segment_count(size_bytes)`.
  `max_sealed(size) = size + count * OVERHEAD_V3`. `part-urls` takes the same
  shape. The 64 MiB-per-call sealed-bytes bound is unchanged.
- **Abuse bound, stated:** v2 bounds what a client can park in parts before
  complete to exactly the declared sealed size. v3 bounds it to `count *
  PART_MAX`, about 1.63 times the declared size, because the server signs
  lengths without per-part state; single-part files (the large majority) stay
  exactly bounded by `max_sealed`. The excess is reachable only by a modified
  client, holds the account's own bytes, never becomes an object version
  (complete refuses), and is aborted by the 24 h sweep or the 7-day rule.
  Accepted; tightening it needs per-part state on the session row, which is
  not worth it for this bound.
- Complete: `{upload_id, plaintext_digest, segment_index}` per upload; at
  most 10,000 parts and 10,000 index entries in total per call (413 before
  any S3 call). Everything else in v2 section 5 step 3 is unchanged,
  including the identical check (hashes are format-independent).
- Client sealing order: segments are sealed in order (a part needs whole
  segments), may be sealed in parallel within a part, and a client holds at
  most one open part plus one segment in progress (about 13 MiB + 16 MiB);
  v2's 64 MiB batch bound still caps it.

### Download deltas

- `download-targets` request carries `formats: [2, 3]`; a v3 item adds
  `{format: 3, segment_index, sealed_size}` to v2's fields.
- The client opens the index, maps a wanted plaintext range to whole
  segments, and issues one ranged GET per run of adjacent segments (capped
  at 8 MiB of sealed bytes per GET so a run of tiny segments is one request).
- Resume and expiry rules are v2's (same `storage_version_id` and
  `upload_id`, else restart from segment 0).

## 6. Bombs, verify and quota (D3)

- **Per-segment output bound.** Every reader (NIF, wasm) decodes a segment
  into at most `plain_len(i) <= 8 MiB`, taken from its own layout, through
  `inflate_exact`: the frame must declare exactly that size, decode to
  exactly it, use a window of at most 2^23, and have nothing trailing. A
  frame claiming more is refused before any allocation past the envelope's
  start buffer (G1). The decode never allocates from a size the frame
  claims beyond `plain_len(i)`.
- **Whole-file bound.** The sum of `plain_len(i)` is `size_bytes`, which the
  server accepted at start against plan and quota, and the AAD binds each
  `plain_len`, so no segment can expand past the declared file.
- **Memory.** A reader holds one sealed segment (at most 8 MiB + 29) and its
  plaintext (at most 8 MiB) per in-flight segment. `?raw=1` streams segment
  by segment, as v2 does. The NIF opens v3 segments on a dirty CPU scheduler
  (the envelope's `OverBudget` reschedule path), since an 8 MiB inflate is
  milliseconds.
- **Verify decompresses every segment.** It must: `content_hash` is over
  plaintext, and a frame that authenticates but does not decode (a client
  zstd bug) is exactly what verify exists to catch before any device can
  download it. A decode failure is `verified = false`, `verify_failure =
  open_failed`, the same verdict path as a bad tag. Verify reads in byte
  windows of up to 8 MiB covering whole segments (one GET may hold many
  small segments), at most 4 windows in flight per job, so a job holds at
  most about 4 x (8 + 8) MiB = 64 MiB, v2's figure, and 4 jobs per node stay
  inside the 2 GiB worker task. GET count per file is at most v2's.
  Timeout stays `2 min + 15 s per GB of size_bytes`; inflate adds an
  estimated 1 to 2 s per GB of compressible data (not measured).
- **Quota on plaintext `size_bytes`, unchanged.** Reasons: users and plan
  limits think in file sizes; a quota on stored bytes would make the same
  file cost different amounts depending on format and content, would be
  unknowable at start (compression happens before complete, but quota is
  checked at start), and would turn the stored size into a user-visible
  number (section 7). The saving is ours. The new nullable column
  `sealed_size bigint` (object size, from `ListParts` at complete) is
  stored for cost metrics only and never served to any client except as
  part of the owner's own v3 download target.

## 7. Length side channel (D4)

Plainly: with v2, anyone who sees an object's size (an AWS-side observer, a
leaked bucket listing, a network observer timing the user's uploads) learns
the file's exact plaintext size. With v3 they learn its compressed size per
part, which also depends on the content: two files of equal size but
different text compress differently. That makes "is this the known file X?"
confirmation a little stronger, and in principle enables a CRIME/BREACH-style
attack: an attacker who can put chosen bytes into the same 8 MiB segment as
a secret, and watch the compressed size across many re-uploads, can guess
the secret byte by byte.

Decision: accept, no padding, no per-vault or per-type opt-out. Reasons:

- The attack needs both halves at once: attacker-chosen bytes compressed
  together with a secret in one segment of one user's file, and repeated
  observation of that file's sealed size. Vaults are single-user; no Engram
  feature merges third-party bytes into a user's attachment and re-uploads
  it on a loop.
- Third-party agents (MCP OAuth) can write attachments only through the
  server route, which stays v2 (section 9), and they cannot call
  `download-targets` (v2 spec section 6), so they never see a sealed size.
  An agent that can read the vault reads plaintext directly and has no use
  for an oracle.
- Sealed sizes are never in API responses other than the owner's own v3
  download target, never in logs with an identifier, and the savings metric
  is aggregated by mime class only (section 11). The segment index is
  sealed (section 5).
- Notes already compress-then-encrypt with the same envelope (`:auto`), so
  this is the risk class the product already carries for its most sensitive
  content, not a new one.
- Padding to buckets only raises the number of observations an attacker
  needs, costs part of the saving on small files, and adds format surface.
  If a real chosen-plaintext path appears later, the fix is to raw-seal the
  affected type (one codec rule in `pick_codec`'s caller), which readers
  already accept.

## 8. Versioning and negotiation (D5)

- Rows: `encryption_version` accepts 3 (`validate_inclusion` widened);
  `segment_index` and `sealed_size` are required for 3 and null otherwise
  (changeset check, as today's v2-only fields).
- **Readers are forever.** Every server reader dispatches on
  `encryption_version`: `?raw=1`, MCP reads, export, the verify job and every
  other caller of `Attachments.segment_stream` read v1, v2 and v3. Reading v3
  is never flag-gated, so a flag flip can never strand a row.
- **Write negotiation.** The socket advertises `attachment_formats: [2]` or
  `[2, 3]` (3 only with `attachments_v3` on and a credential the direct
  routes accept). A client seals v3 only if 3 is advertised; it seals before
  start, so it must know first. If start refuses format 3 (flag flipped off
  since the advert), it answers per file `{error: "format_unsupported",
  formats: [2]}`; the client re-seals that file as v2 and starts again. This
  is not a server-route fallback. Every other fallback trigger from v2
  section 8 step 4 is unchanged.
- **Read negotiation.** A client lists the formats it can open in
  `download-targets`; a v3 row for a client that did not list 3 (every
  shipped plugin and web build) answers `{via: "server"}`, and that client
  reads it through `?raw=1`, which the server decompresses (cost: section
  11). So no client release is required before the flag goes on.
- No format downgrade on overwrite: a v3 row overwritten by a server-route
  write becomes v2, which is fine (same hash, no event beyond the write's
  own).

## 9. Rollout, flag and kill switch (D6)

- **New boolean flag `attachments_v3`**, a `ServiceConfig` override with
  `:db_fallback` like `direct_attachments`, added to the flag-key list
  `FlagKeysTest` checks. Separate from `direct_attachments` so v3 can be
  stopped without stopping direct transfer. It gates only new v3 writes.
- **Scope: direct uploads only.** The server route (single-request, chunked,
  MCP, heal pushes) keeps writing v2 in this initiative. Reason: the heal
  path exists to escape client sealing bugs by writing server-sealed,
  born-verified rows; while the v3 sealer is new, born-verified rows must
  not depend on it. Direct v3 writes are read back by verify, so the verify
  failure counter (tagged by format and client version) is the canary. A
  server-route v3 writer is a separate later decision after the soak.
- **Kill switch semantics** (flag off): the socket stops advertising 3; start
  refuses format 3 with `format_unsupported`, clients re-seal as v2; open v3
  sessions keep `part-urls` and complete (as v2's kill switch does);
  existing v3 rows keep being served and verified.
- **Revert PR:** the flag-on PR in engram-infra ships with its pre-built,
  green revert PR (flag off), per the standing rule.
- **Order:** backend PR merged with the flag off (server reads v3, web can
  write v3 when told to) then staging flag on and the matrix below, then
  the plugin PR, then a prod flag PR (needs Todd's yes).

### Staging matrix (each run per runtime: web, desktop Obsidian, mobile Obsidian iOS and Android)

| Case | Expected |
|---|---|
| Part PUT longer or shorter than its signed `len` | 403 from S3 |
| Part PUT with a wrong `x-amz-checksum-sha256` | 400 from S3 |
| Non-last part under 5 MiB, or a gap in part numbers | complete refuses before S3, session dropped, no object version |
| Lying segment index (sum off, entry out of bounds, wrong count, wrong key) | complete `bad_segment_index`, terminal |
| Index sums right but offsets shifted | complete succeeds, verify sets F `open_failed`, no device ever served |
| Zstd bomb segment (frame declares 8 MiB + 1, or needs window 2^24) | verify F `open_failed`; worker memory stays flat |
| Ranged GET of a middle segment of a 100 MB text file, and a run of tiny segments in one GET | correct plaintext; GET count as section 5 |
| Overwrite during a download | pinned version finishes, then the new one downloads |
| Tenant isolation: foreign path, foreign upload id, foreign index | 404 with no URL, key or index; 409 on start |
| v2 and v3 of the same file | same `content_hash`; second upload adopts, no new version |
| Shipped plugin build meets a v3 row | `via: server`, `?raw=1` serves plaintext |
| Mixed-codec file (PDF, a JPEG-heavy PPTX, a 30 MB CSV) | opens byte-identical; codec mix visible only in `sealed_size` |
| Flag off mid-upload | open v3 session completes; next start re-seals as v2 |
| 0-byte file, exactly 8 MiB, 8 MiB + 1 | one 29-byte segment; one segment; two segments |
| Client resume after losing sealed bytes | only the lost part is re-sealed and re-PUT |
| Phone timing for a 64 MB compressible file | recorded per runtime in the PR |

## 10. Re-pack of existing v2 blobs (D7)

Out of scope for this initiative. A later background job could re-seal v2
rows as v3 (server reads and writes once, hash unchanged, no broadcast), but:
the bucket keeps noncurrent versions for 90 days (v2 spec F6), so a re-pack
**raises** storage for 90 days before it saves anything; the saving is
concentrated in text-like types, which are a small share of bytes in most
vaults (unmeasured); and it would read and rewrite customer data in bulk.
Decide after section 11's metric shows how many bytes are text-like.

## 11. Expected savings and how to measure them

Unmeasured. Typical zstd behaviour by type:

| Type | Expected ratio | Why |
|---|---|---|
| JPEG, PNG, WebP, HEIC, GIF | about 1x (raw-sealed by the sample rule) | already compressed |
| MP4, MOV, MP3, M4A, Opus | about 1x | already compressed |
| ZIP, DOCX, XLSX, PPTX, EPUB | about 1x | ZIP containers |
| PDF | 1x to 1.2x, sometimes more for text-only PDFs | streams usually Flate-compressed already |
| Markdown, TXT, CSV, JSON, Excalidraw, `.canvas`, SVG, HTML, logs | 3x to 10x | plain text |
| BMP, TIFF, WAV, uncompressed raw | 1.5x to 3x | uncompressed |

So the total storage saving depends on the byte mix and is likely
single-digit percent for media-heavy vaults, large for text-heavy ones.

How to measure, without reading content or decrypting paths:

1. **Before build (proposed, read-only, needs a yes as a prod read):** one
   aggregate on the maintenance pool: `sum(size_bytes)` and row count by
   `mime_type` over live rows (G8: plaintext columns, no paths, no
   content), then apply the table above for a projected saving.
2. **After launch:** at every v3 complete the server adds `size_bytes` and
   `sealed_size` to a counter tagged only by format and mime class (image,
   video, audio, pdf, office, text, other): no user, no path, no per-file
   log line. Staging first. That gives the real ratio per class, which
   decides section 10.

Cost notes: storage and egress fall by the saving; S3 requests fall for
compressible files (fewer parts); old clients reading v3 rows through
`?raw=1` add server inflate CPU (estimated 1 to 2 s per GB of compressible
data) until they update; client CPU rises as in section 4; the wasm module
grows by the zstd code (budget asserted in PR 1).

## 12. Work breakdown (one initiative, one PR per repo)

Rules for every PR: TDD (failing test first, named in the PR), no test
modified to pass, Rust for all pure logic, no em dashes, signed commits,
targeted tests only on shared boxes, CI is the proof.

### PR 1: backend repo (`engram-app/Engram`): engram_core + server + web, flag off

Core (`native/engram_core`, `native/engram_wasm`):
- Extract `pick_codec` and `inflate_exact` from `envelope.rs`; envelope
  output byte-identical (golden vector of today's output added first, must
  pass before and after).
- `segment.rs`: `AAD_V3`, `seal_v3` / `open_v3`, `OVERHEAD_V3`, `PART_MIN`,
  `PART_MAX`, `Packer`, `Index` (encode, seal, open, `range`), `ReaderV3`.
  One source of truth for every constant; the NIF and wasm re-export them.
- wasm ABI exports for `pick_codec`, `inflate_exact`, the v3 AAD, `Packer`
  and `Index`; `wasm_guard` proves zero imports with zstd linked in (G3,
  the first real risk, so it is the first test); a wasm size budget test.
- Tests first: golden vectors (sealed in wasm opens in the NIF and the
  reverse, for raw and zstd segments); v2 segment does not open as v3 and
  the reverse; wrong `plain_len`, swapped codec byte, truncated frame,
  trailing bytes, frame declaring `plain_len + 1`, window 2^24, unknown
  codec: all fail; 0 B, 8 MiB, 8 MiB + 1; packer: every non-last part in
  `[PART_MIN, PART_MAX]`, no split segments, 10,000-segment zero file is one
  part; index bounds; bench of native and wasm compress and inflate per
  8 MiB for text and JPEG, recorded in the PR.

Server (`lib/engram/attachments/*`):
- Migration: nullable `segment_index bytea`, `sealed_size bigint` on
  `attachments` and the session table; `encryption_version` accepts 3.
- `SegmentedCipher` and `segment_stream` read v3 (NIF); `Direct` start,
  `part-urls`, complete and `download-targets` gain format 3; `Verify`
  decodes v3 in windows; flag `attachments_v3` with `FlagKeysTest`; socket
  `attachment_formats`; savings counter.
- Tests first: complete refuses each bad index and bad part layout
  terminally with no object version; signed `len` bounds; `format_unsupported`
  with the flag off while open sessions complete; download-targets gives
  `via: server` to a client without 3; `?raw=1`, MCP read and export open
  a v3 row; verify marks a bomb and a shifted index F `open_failed` and a
  good v3 row V; v2/v3 same hash adopts; log and Sentry capture tests also
  cover `segment_index`; query budget unchanged for download-targets.

Web (`frontend/`, `direct-transfer-core/core.ts`):
- Seal loop v3 with the packer, index sealing, ranged reads by index;
  `formats` in download-targets; `format_unsupported` re-seal path. The core
  header hash changes, so the plugin vendor drift job goes red until PR 2.
- Tests first: core verdict tests for `format_unsupported` and v3 targets;
  a seal-then-open round trip through the real wasm for a mixed-codec file;
  UI thread not blocked longer than one segment.

### PR 2: plugin repo (`engram-app/Engram-obsidian`)

- Bump the pinned `engram_core` git dep to PR 1's merge commit; vendor the
  new `core.ts` (header hash matches, drift workflow green); v3 seal and
  read paths; advertise `formats: [2, 3]`.
- Tests first: vendored-hash check; round trip with the real wasm on desktop
  and the mobile build; resume after a lost part re-PUTs only that part;
  temp-file rule (v2 spec section 6) on a failed inflate.

### PR 3 and 4: infra (`engram-infra`)

- PR 3: `attachments_v3 = true` on staging, then the staging matrix.
- PR 4: prod flag on, with its pre-built green revert PR. Needs Todd's yes.

## 13. Open questions for Todd

1. Quota stays on the file's real size, so users do not get extra space
   from compression; the saving is ours. Default: yes.
2. No privacy opt-out for compression (section 7). Default: none; ask only
   if you want a "never compress my files" setting for marketing.
3. Run the one read-only, content-free prod aggregate (bytes by file type)
   before PR 1 lands, to size the saving. Default: yes.

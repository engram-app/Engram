# In-house Rust NIFs (`native/`)

The keyword encoder (tokenize + Snowball stem + HMAC + BM25) was the first
port, on 2026-10-04. This doc is the standard every later NIF follows.

## Default to Rust for CPU-bound pure work

**Policy: when code is CPU-bound and pure, write it (or port it) as a function
in `native/engram_native`. Do not reach for it as a last resort.** Elixir does
the orchestration: jobs, I/O, processes, retries, tenancy. Rust does the
loops over bytes. The first port ran 15-43x faster with a native peak in
single-digit MB, where the Elixir version needed tens to hundreds of MB of
heap. That gap is typical for text processing, not a fluke.

Port it when ALL of these hold:

1. **Pure:** binaries/numbers in, binaries/numbers out. No DB, no network,
   no process state, no callbacks into Elixir.
2. **CPU-bound:** it scans or transforms bytes (parse, tokenize, hash, regex,
   normalize, encode, diff). A profile or a timing shows it in milliseconds
   or more per call, or it builds large term structures on the heap.
3. **Testable against the old code:** there is an Elixir version (or a spec)
   to diff against before it is deleted.

Do NOT port: anything that waits on I/O (Voyage, Qdrant, Postgres, S3: Rust
buys nothing there), code under a few microseconds per call (the NIF call
costs about that), or code that needs to call back into the BEAM.

### Next candidates (measured or observed, highest value first)

None open (the last one, the frontmatter emit, shipped in #3036). Add a row
with its measurement when a profile shows one.

Measured on the chunker (`chunk`, `frontmatter_split`, 2026-10-04,
`Markdown.parse/2` end to end, best of 3; "Elixir" is chunker v2 on `main`,
"Rust" is chunker v3):

| Input | Elixir | Rust | Native peak |
|---|---|---|---|
| 243 docs, 3.1 MB | 743 ms | 365 ms | 0.4 MB max |
| 1 MB prose | 273 ms | 63 ms | 1.1 MB |
| 680 KB code-heavy | 3,009 ms, 40,001 chunks | 231 ms, 333 chunks | 1.2 MB |
| 2 MB data-URI image | 66 ms | 127 ms | 2.0 MB |

The v2 port first matched the Elixir chunker byte for byte (2,008-note golden
set), then v3 changed boundaries under one `@chunker_version` bump. v3 cuts an
oversized section after a unit whose hash is the maximum within 1 KB either
side, so a cut depends only on nearby text. On 400-paragraph notes, an edit
re-embeds 1.25-1.8 chunks and a deleted paragraph 1.4-1.9, against 15-40 and
25-86 under greedy packing (whose every later boundary shifts). A first try
with hash anchors plus a minimum chunk size kept edits local but not
deletions: the minimum made each cut depend on where the chunk began.
`chunker_golden.json.gz` pins v3 output; regenerate it only with a version
bump.

### Parse once (`chunk` derives the title, 2026-12-04)

`Markdown.parse/3` used to call `note_title` (pulldown-cmark over the body
for code ranges, up to the first `# ` line outside code: the whole note
when it has none) and then `chunk` (pulldown-cmark over the body again for
headings). Prod worker, 3 days: `note_title` 37.5 s over 26,404 calls next
to `chunk` 400 s, one pair per parse, and ~7.5k of those parses were the
legacy twins of `legacy_reuse`. Now `chunk` takes `{:derive, fallback}` and
its heading pass collects the code ranges too (`segment_headings` reads the
events `links::is_code` names): `links::Segments` cuts a body the same way
for any visit, so the ranges equal `meta::title`'s own, and the title is
read before any chunk is emitted. Rules:

- Up to `TITLE_LOOKAHEAD` (4) segments are read ahead and wait in
  `Pass::ahead` to be chunked; past that, or when the chunker's body is not
  `meta::title`'s (a second BOM, an Excalidraw drawing stripped), the title
  falls back to `meta::title_in`, today's parse. Same title either way.
- A note with aliases still calls `note_title` first: aliases are
  deduplicated against the title in Elixir (`String.downcase/1`, whose
  Unicode tables are not Rust's), before the chunk call.
- `prepare_index/4` hands `FlatFields.frontmatter/1` to `Markdown.parse/3`
  (`frontmatter:`), used only when normalising left the note unchanged.
- Pinned by `assert_derived_title` in the segmented-parse fuzz (each case
  behind one of 0-2 BOMs or an Excalidraw block, at segment 1, 8 or whole,
  every pair across any 12 consecutive cases) and
  `test/engram/parsers/parse_once_test.exs` (the old composition against
  the new over the 809 golden notes and generated ones).
- `parse_once_bench` (CI's Rust step) and `bench/parse_once.exs` (end to
  end) measure it.

### Canonical frontmatter emit (`frontmatter_emit`, 2026-12-17, #3036)

`Frontmatter.emit/3` (every checkpoint and REST write, `CrdtText.derive`)
renders in Rust (`engram_core/src/frontmatter_emit.rs`, so the plugin can
share it as wasm32). It was ported in October (#1877) and not shipped for
a 2-3x win alone; it ships now because it is the one serializer for every
writer (`canonical-frontmatter.md`). Ymlr is test-only, the live oracle:
byte-identical on generated keys and values and on floats across every
magnitude (Erlang's short format, ties to the even digit), except the
three choices the canonical form makes (sorted keys past 32, depth 64,
multi-line keys). `bench/frontmatter_emit.exs` (us per block, min of 5 x
2,000, shared dev box, load about 6):

| Block | Ymlr | Rust |
|---|---|---|
| 3 keys | 12.5 | 9.9 |
| 10 keys | 48.2 | 21.0 |
| 50 keys | 384.4 | 85.1 |

Inline up to 16 KB, dirty above; peak and leak tests in
`frontmatter_canonical_test.exs`.

### Vector cache digests (`cache_digests`, 2026-12-04)

`VectorCache.digest/2` (NFC, `\p{Cf}` stripped, SHA-256 under
`"v1|model|dims|dtype|input_type|"`) ran once per dense text per model:
a Free pass hashes under lite and again under large, so OTP's NFC (it walks
code points and grapheme clusters) ran twice per text. Now
`VectorCache.digests_many/2` makes one batched call per ~1 MB of text,
normalizing each text once for every model (`cache_key.rs`). The digest is
the cache key's input, so it must not drift by a byte (a miss is a paid
re-embed). How it stays exact:

- `\p{Cf}` is OTP's own table, not Rust's: OTP 27's PCRE 8.45 is older
  Unicode (it does not match U+0890, Cf since Unicode 14).
  `otp_unicode.rs` is generated from the running OTP
  (`otp_unicode.gen.exs`) with OTP's assigned code points.
- NFC is never computed in Rust. OTP's NFC composes per grapheme cluster
  and does not follow the standard inside clusters that join marks: the
  golden set found `a` CGJ U+0301, Bengali U+09C7 U+09BE, and even the
  already-NFC U+09CB U+09CB and Telugu U+0C48 U+0C48 coming out differently
  from `unicode-normalization` (which also has newer tables: Unicode 16 vs
  OTP 27's 15.0). Rust answers only for text the quick check calls NFC made
  of inert code points (`cache_key.rs` `inert`: assigned in OTP, ccc 0, not
  a mark, no decomposition or a starter-then-marks one, so `é` and `й`
  qualify), where neither side has anything to change. Anything else (NFD
  text, combining marks, precomposed marks such as Indic vowel signs,
  Hangul syllables, unassigned code points) gets nil and is digested in
  Elixir by the same function as before, once per text for every model.
- Not valid UTF-8 is hashed as given, both sides.
- Pinned by `test/engram/native/cache_digest_test.exs`: the 809 golden notes
  and every chunk text they parse to, every code point (alone and around
  combining marks and format chars), the NFD of every assigned code point,
  every Hangul syllable from its jamo, every OTP Cf code point, emoji ZWJ
  sequences, every precomposed letter next to 64 others, invalid bytes, a
  property over mixed scripts, and the pinned
  tables against the running OTP. An OTP upgrade fails that last test:
  regenerate the tables only together with a decision on the cache keys.

### UTF-8 scrub in Rust (`utf8_scrub`, 2026-12-04)

`Helpers.scrub_utf8/1,2` (one U+FFFD per invalid BYTE, not per maximal
subpart as `String::from_utf8_lossy` does) runs in Rust (`utf8.rs`, shared
with the link extractor's percent-escape scrub). Valid input returns nil
and the caller keeps its own binary: no copy. `note_title` and `note_meta`
take any bytes and scrub inside, so `extract_title*/2` make no pass of their
own; `VectorCache.normalize/1` takes validity from its NFC call. Pinned by
the property test in `test/engram/native/utf8_scrub_test.exs` against the
Elixir scrub it replaced (the output is stored and feeds `content_hash`).
`Markdown.parse/3` still checks at its top: its frontmatter, alias and
canvas steps run in Elixir before the chunk call and need valid text.

### Reply gzip (`gzip`, 2026-12-08)

`EngramWeb.Plugs.GzipLarge` gzips successful MCP and sync-manifest replies
over 4 KiB (its `@min_bytes`, the one threshold) when the request accepts
gzip. SaaS runs Bandit with `compress: false` (#2020: `:zlib.gzip/1` was 9%
of web CPU), and Cloudflare compresses only towards the client, so these left
AWS uncompressed. Cloudflare asks the origin for `br, gzip`. The NIF is
flate2 on zlib-rs, level 4, one call per reply, through `sized`: inline up
to 16 KiB (about 0.2 ms), dirty above, so small replies never queue behind
long work on prod's one dirty CPU scheduler.

`bench/gzip_reply.exs` (MCP-shaped JSON of this repo's docs, shared dev box):

| Reply | `:zlib.gzip/1` | NIF |
|---|---|---|
| 1 KiB | 0.14 ms, 62% saved | 0.10 ms, 62% |
| 4 KiB | 0.24 ms, 71% | 0.08 ms, 71% |
| 8 KiB | 0.26 ms, 74% | 0.16 ms, 74% |
| 16 KiB | 0.53 ms, 75% | 0.20 ms, 75% |
| 32 KiB | 0.82 ms, 77% | 0.39 ms, 77% |
| 172 KiB | 26.2 ms, 59.8% | 4.6 ms, 58.9% |
| 376 KiB | 35.1 ms, 60.1% | 12.1 ms, 59.3% |
| 2 MiB | 192 ms, 60.6% | 46.7 ms, 59.8% |

Cutoff (2026-12-08): prod `mcp_tool_result_bytes`, 7 days, 146,613 replies,
23.2 GB of text. Replies up to 1 KiB 35%, 4 KiB 46%, 16 KiB 60%, 64 KiB 76%,
256 KiB 88%; over 64 KiB are 24% of replies and at least 87% of bytes.
Upper bound on bytes below each size: 4 KiB 0.28 GB, 16 KiB 1.45 GB, 64 KiB
2.9 GB. At Fargate vCPU prices a 4 KiB reply costs about 5e-10 dollars of
CPU and saves 2.8 KB of egress (2.5e-7 dollars). Dropping the cutoff from
32 to 4 KiB adds under 0.8 GB a week saved (about 30 cents a month); the
NIF call rate above 4 KiB is 0.13 a second. The manifest has no size metric.
`gzip_bench` (CI's Rust step) prints levels 1, 4 and 6.

### Envelope engine (`envelope_seal` / `envelope_open`, 2026-10-07, #1872)

`Engram.Crypto.Envelope` runs on `native/engram_core/src/envelope.rs`
(AES-256-GCM via `ring` 0.17, zstd level 3). Format 0 is byte for byte what
`:crypto` wrote (`test/support/crypto_oracle.ex` is the oracle; two KATs in
envelope.rs pin it too); format 1 adds a codec byte and zstd. Formats and
policy: `encryption-operations.md` "Envelope formats". Scheduling: seal and
open run dirty above 16 KB of input. A zstd body's size does not bound its
work (a 1,568 B ciphertext inflated to 50 MB in 182 ms, measured), so an
inline open (up to 16 KB of ciphertext, any format) inflates a zstd body only
if its frame header declares at most 16 KB, and otherwise returns
`:reschedule` without decoding; `Engram.Native.envelope_open/4` then reruns it
dirty (re-decrypting at most 16 KB, cheap). Raw format 1 and format 0 finish
inline. Decode streams (no allocation from the declared size), never outputs
past the declared size (one spare byte, so a frame that decodes further fails
there instead of growing to its real size first), and refuses a frame whose
zstd window buffer would pass 2^23 (zstd's default allows 2^27; level 3
writes at most 2^21). Seal skips zstd below 64 bytes of plaintext and writes
format 1 raw: zstd's ~13 bytes of frame overhead ate any saving there
(0 of 300 doc excerpts at 16-64 bytes came out smaller; at 96 bytes a third
did, by ~4 bytes; from 128 bytes it wins almost always).

Read path under compression (2026-10-08, same Xeon, `notes.content` rows
sealed `:zstd`, `Native.envelope_open/4` with PromEx's real handlers
attached, interleaved with `CryptoOracle.decrypt/4`, best of 7 x N, three
rounds per run, ns per call, ranges over three runs; load 1.2-2.5 before,
1.7-2.6 after):

| Plaintext | Stored | `:crypto` (format 0) | Before (format 1 always dirty) | After (inline when cheap) |
|---|---|---|---|---|
| 40 B (raw) | 57 B | 1,308-1,442 | 14,908-16,988 (dirty) | 1,334-1,513 (inline) |
| 2 KB | 658 B | 3,943-4,336 | 26,965-30,563 (dirty) | 10,977-11,164 (inline) |
| 16 KB | 4,196 B | 19,145-20,027 | 61,100-63,695 (dirty) | 44,001-44,596 (inline) |
| 100 KB | 24,289 B | 108,204-114,679 | 277,809-287,303 (dirty) | 270,378-287,305 (dirty, over 16 KB of ct) |

The before cost was the dirty hop plus the per-call event with PromEx
(~9 us, "Envelope telemetry" below); a 40-byte read is back level with
`:crypto`. What remains at 2-16 KB is zstd decode itself.

Where it lives: `native/engram_core` is a pure-Rust crate (no rustler, no
RNG, `forbid(unsafe_code)` outside its tests) holding the engine, its KATs
and engine tests, and the ignored bench. The plugin and web app will run the
same crate as wasm32. `native/engram_native` depends on it by path and keeps
only the NIF edge: atoms to `Mode`, BEAM binaries as the `alloc` buffers, the
peak, and the nonce. The core's `seal` takes the 12-byte nonce from its
caller; the NIF draws it from the OS with `getrandom` right before the call.
Keep it that way: the core drawing its own randomness would make the wasm
build import an entropy hook from its host. `ring` still links getrandom
0.2, so engram_core enables getrandom's `custom` feature for
wasm32-unknown-unknown only (a host hook nothing in the core calls); native
builds are unaffected. Linked into a cdylib, the seal/open path imports
nothing (measured: 0 imports), because the linker drops ring's unreachable
RNG; CI checks that on every run (below), so a change that makes the hook
reachable fails there instead of in a client.

`native/` is one Cargo workspace (`native/Cargo.toml`): members engram_core,
engram_native and the CI-only wasm_guard, one `Cargo.lock`, one
`rust-toolchain.toml`, the shared release profile (LTO, one codegen unit), output in `native/target`. Rustler
builds the engram_native member as before and gathers it and its path
dependencies into the NIF module's `@external_resource`s, so a content edit
under engram_core rebuilds the NIF on `mix compile` (touching a file without
changing it does not; Mix compares digests). It does not track the workspace
root, so `Engram.Native` adds `native/Cargo.toml`, `Cargo.lock` and
`rust-toolchain.toml` itself; without that a lockfile bump would not rebuild
the NIF locally.

CI: verify.yml `native-tests` and `native-cross`, collected by `native`
(fingerprint group `native`: native/ plus the test/support/fixtures goldens;
GitHub-hosted). `native-tests` runs `cargo fmt --all`, `clippy --workspace
--all-features`, `cargo test --workspace --all-features` and the ignored benches
(the same flags plus a name filter, so nothing rebuilds) in native/;
`native-cross` runs a wasm guard. An rlib has no import section (imports exist only once something
is linked), so the guard links `native/wasm_guard`, a CI-only cdylib that
exports one function running the envelope seal and open, for
wasm32-unknown-unknown, and `wasm_guard/imports.py` (stdlib Python, reads the
module's import and export sections) fails if the module imports anything
(allow-list: empty) or lacks the export (so a module emptied by the linker
cannot pass). Proven both ways: the real module has 0 imports; a guard with an
`extern "C"` host call fails with `[('env', 'host_entropy')]`. ring and zstd
compile C, which for wasm32 needs a clang with the wasm backend. So the
toolchain step installs the wasm32 target with rustup, and the guard unpacks
the pinned wasi-sdk release (sha256-checked, downloaded on every run) and points
`CC_wasm32_unknown_unknown`/`AR_wasm32_unknown_unknown` at its clang and
llvm-ar. The guard also checks the target is installed, so a fresh cargo
fingerprint cannot hide a missing target. No wasm-bindgen yet. cron.yml
`cargo audit` reads the one lockfile. Local repro (no system clang needed):
download and unpack `wasi-sdk-34.0-x86_64-linux.tar.gz`, then in native/:
`CC_wasm32_unknown_unknown=<sdk>/bin/clang
AR_wasm32_unknown_unknown=<sdk>/bin/llvm-ar cargo build --release --locked -p
wasm_guard --target wasm32-unknown-unknown && python3 wasm_guard/imports.py
target/wasm32-unknown-unknown/release/wasm_guard.wasm` (after `rustup target
add wasm32-unknown-unknown`).

zstd contexts are thread-local: once compression is on, each scheduler
thread (normal and dirty) that ever sealed or opened a zstd row keeps one
compression and one decompression context resident for the life of the node.
They are reused, not leaked; `NativeLeak` tolerates that bounded one-time
growth (see **Leak** below).

Copies: seal and open allocate the output as a BEAM binary (`OwnedBinary`),
copy the input into it ONCE and run AES-GCM in place. Raw format 1 returns the
plaintext as a sub-binary past the codec byte. Only the zstd paths add a copy
(the compressed or decoded `Vec`). So the reported peak is Rust scratch only
(about 0 for `:none` and raw); the output binary shows in
`:erlang.memory(:binary)` like every other NIF's output.

Why `ring`, not RustCrypto `aes-gcm` (the first cut): pure-Rust microbench,
`cargo test --release -p engram_core bench_aes_gcm -- --ignored --nocapture`
in native/. It lived in native/engram_native when these numbers were taken.
Setup (2026-10-07, Xeon E5-2650 v2: AES-NI + PCLMUL, AVX, no AVX2/MOVBE; best
of 15 x 50; each call copies the input into the work buffer, as the NIF does;
load 1.1-1.5; microseconds, three runs):

| Size | `aes-gcm` seal / open | `ring` seal / open | open MB/s aes-gcm / ring | ring speedup |
|---|---|---|---|---|
| 2 KB | 3.5-9.9 / 3.5-9.8 | 2.1-5.4 / 2.1-5.4 | 210-580 / 383-961 | 1.7-1.8x |
| 10 KB | 19-50 / 19-49 | 10.5-26.5 / 10.3-26.6 | 208-545 / 385-997 | 1.8x |
| 100 KB | 193-510 / 180-499 | 103-277 / 104-275 | 205-570 / 372-987 | 1.7-2.8x |
| 1 MB | 1,950-2,030 / 1,926-2,122 | 1,082-1,139 / 1,095-1,144 | 494-544 / 917-957 | 1.7-1.9x |

`openssl speed -evp aes-256-gcm` on the same box: 724 MB/s at 1 KB, 924 at
8 KB, 975 at 16 KB, 853 at 1 MB. `ring` (BoringSSL's assembly) reaches
OpenSSL's throughput; `aes-gcm` 0.10 tops out at about 550 MB/s (runtime
AES-NI/PCLMUL detection works, but no stitched AES+GHASH loop). The low
small-size figures in some runs are CPU clock ramp, not the library: the ratio
held at every size. The rule was "switch if ring is >= 1.3x at 100 KB and
1 MB"; it was 1.7-2.8x at 100 KB and 1.7-1.9x at 1 MB. On AVX2/VAES prod CPUs both OpenSSL and ring take
their wider paths; `aes-gcm` 0.10 has none. Costs of the switch: `ring` builds
C and assembly with `cc` (the Dockerfile builder has build-essential; no perl
or nasm on x86-64 Linux), and its key schedule is not zeroized on drop
(`aes-gcm`'s `zeroize` feature did that). The raw key stays in the BEAM
binary either way. `aes-gcm` stays only as a dev-dependency for the bench.

BEAM-level, interleaved (`Native.envelope_open/4` against
`CryptoOracle.decrypt/4` in the same loop, best of 40 x 20, three rounds, random
plaintext, `:none`; load 2.1-2.5; microseconds):

| Size | Oracle enc / dec | Before (aes-gcm, 2 copies) seal / open | After (ring, 1 copy) seal / open |
|---|---|---|---|
| 100 KB | 113-131 / 99-109 | 230 / 202-554 | 118-123 / 113-123 |
| 1 MB | 1,821-2,017 / 1,505-1,557 | 2,683 / 2,428-2,612 | 1,696-1,765 / 1,493-1,569 |

The oracle's seal includes its `ct <> tag` concat, so the engine's seal is
slightly ahead of it; open is level with OpenSSL.

The original bench script (`Native` cells measured after the oracle's, best of
15 x 20, seeded markdown; runs on this box vary up to 1.5x between back-to-back
runs, so read ranges, not cells). After, three runs at load 1.8-2.5:

| Size | Oracle enc / dec | `:none` seal / open | `:zstd` seal / open | zstd ratio |
|---|---|---|---|---|
| 2 KB | 8.7-14.2 / 5.0-8.0 | 6.6-10.4 / 4.8-7.8 | 39-60 / 14-22 | 1.7x |
| 10 KB | 25-39 / 17-28 | 18-32 / 17-28 | 153-245 / 46-68 | 1.95x |
| 100 KB | 230-332 / 119-192 | 128-377 / 137-334 | 1,057-1,426 / 288-324 | 2.8x |
| 1 MB | 2,048-2,203 / 1,271-1,439 | 1,688-1,860 / 1,850-1,897 | 10,462-10,873 / 3,268-3,716 | 3.05x |

Before, same script, load 1.3-1.4: 2 KB 15.6 / 12.3, 10 KB 56 / 52, 100 KB
253 / 229, 1 MB 2,779 / 2,659 (`:none` seal / open).
The 1 MB open gap to the oracle in this script (1,850 vs 1,300) does not
reproduce interleaved or with the `Native` cells measured first (1,664 vs
1,575): it is run order and box noise, not the engine.

Findings:

- With `ring` and one copy, format 0 is level with OpenSSL at every size
  (before: 1.3-2x slower from 10 KB up). The remaining copy (input into the
  output binary) is needed: `ring` only works in place and the input binary is
  immutable. The microbench's `copy only` column times it into a warm
  buffer: 4.0-4.5 us at 100 KB, 74-194 us at 1 MB (three runs, load 1.5-2.4).
  A fresh output binary also pays first-touch page faults, as OpenSSL's
  output does.
- zstd seal costs 4-6x a plain seal (level 3 compresses at about 100 MB/s, 1 MB
  in 10.5 ms) but is the cheaper side of the trade: the write is rare, the read
  is `open` about 2x a plain open at 1 MB (zstd decode, not AES). `:auto` skips
  the full pass for incompressible blobs after a 64 KB sample.
- Ratio is data-dependent: 1.7x at 2 KB (short window) to 3x at 1 MB on word
  salad. Real notes with repeated structure compress better; Markdown with
  base64 payloads or already-compressed attachments will not.
- A 1 MB note seals with zstd in about 10.5 ms on a dirty scheduler. That is a
  write-path cost only; the throughput limit is the compressor, not the
  scheduler or the cipher.

#### Envelope telemetry: small fields are counted in the NIF, not emitted

Listings decrypt titles, paths and tags per row, each tens of bytes, so the
per-call cost of `Envelope.decrypt` on a tiny input matters more than its
throughput. Measured 2026-10-08 (same Xeon E5-2650 v2, load 2.5-3.7, best of
7 x 100k calls, ns per call, AAD `notes:title`, mode `:none`; the
"+ PromEx" rows attach `Engram.PromEx.Native`'s real handlers through
`TelemetryMetricsPrometheus.Core`, as prod runs; `:crypto` is
`test/support/crypto_oracle.ex`; ranges are across runs):

| Size | Path | encrypt | decrypt |
|---|---|---|---|
| 40 B | `:crypto` (old, `CryptoOracle`) | 4,294-4,770 | 1,344-1,446 |
| 40 B | raw inline NIF, no wrapper | 2,583-2,598 | 1,168-1,375 |
| 40 B | Envelope, per-call event, no handlers (before) | 4,284 | 1,946 |
| 40 B | Envelope, per-call event + PromEx (before, as prod ran it) | 14,494 | 10,387 |
| 40 B | Envelope + PromEx, inline counted in the NIF (after) | 3,052 | 1,261 |
| 2 KB | `:crypto` (old) | 7,610-9,441 | 3,995-4,583 |
| 2 KB | raw inline NIF | 4,832-4,879 | 3,364-3,898 |
| 2 KB | Envelope, per-call event + PromEx (before) | 21,394 | 17,179 |
| 2 KB | Envelope + PromEx, inline counted (after) | 5,301 | 3,368 |

Before, the per-call `[:engram, :nif, :call, :stop]` event with PromEx's three
handlers (two distributions, one sum) cost about 9 us, so a 40-byte decrypt
was 7x `:crypto`. An interleaved check (15 alternating rounds of 100k) put
the after path at 1,213 ns min / 1,298 median against `:crypto`'s 1,411 /
1,467. Inline format-0 calls (seal `:none`, open with a 12-byte nonce, up to
16 KB) now call the inline NIF directly and emit no event; format-1 seals and
every dirty call still go through `call/4`. Since #1872 PR 3 every inline open
(format 0 or 1, up to 16 KB of ciphertext) is event-free too; one the inline
NIF answers `:reschedule` is counted once, by its dirty rerun, which emits.
The counts did not go: the NIF counts
EVERY seal and open (calls, input bytes) in relaxed atomics,
`Engram.Native.envelope_counts/0`, which `Engram.PromEx.Native` polls as
`[:engram, :nif, :envelope]` (gauges of cumulative values: read with
`rate()`). Counting in Elixir first was too slow: `:persistent_term.get` plus
two `:counters.add` cost about 300 ns per call, leaving a 40-byte decrypt
26% behind `:crypto`. Nothing observable is lost: an inline envelope call
runs in microseconds (far under the 10 ms first bucket of the one duration
histogram, which covers only `keyword_encode` and `chunk`) and its peak is
bounded by its input, so a per-call histogram would only count it.
`keyword_encode` and `chunk` (only those two, to bound series cost: 10 per
nif/dirty pair) also have a per-call duration histogram,
`engram_prom_ex_nif_call_duration_milliseconds` (10 ms to 60 s, labels `nif`
and `dirty`), the view of the slowest single call that the totals hide. Use it
for the per-call max and the microsecond counter for averages: Peep rounds each
sample to an integer, so the ms `_sum` under-reads. Widen `@histogram_nifs` in
`Engram.PromEx.Native` deliberately. Envelope calls keep the polled
`[:engram, :nif, :envelope]` counts for the event-free inline path.

No batch decrypt: callers decrypt one field per call (`Crypto.decrypt_*`),
and with the wrapper at about 0.1 us over the raw NIF, a batch NIF would save
almost nothing per field. Built and measured anyway (2026-10-09, branch
`perf/mcp-write-query-count`, task 9), then reverted: `envelope_open_many`
opened a list of `{ct, nonce, aad}` under one key in ONE dirty call
(per-item results identical to `decrypt/4`, StreamData-checked over mixed
formats and tampered items). Bar to keep it: 20% faster on 20 notes x
(content `:zstd` + title, path, folder, tags, type `:none`) = 120 opens.
Same Xeon, load 1.3-2.3, `MIX_ENV=test mix run --no-start`, us per 20-note
batch, each sample one batch, the two paths interleaved sample by sample,
min over 5 runs of each run's median (1,000 samples), global min in
parentheses; "+ PromEx" attaches `Engram.PromEx.Native`'s handlers:

| Content (ct) | Per item (`decrypt/4` x 120) | One dirty batch | Change |
|---|---|---|---|
| ~1.9 KB plain (492 B) | 442-962 (280-777) | 621-1,176 (315-505) | 22-40% slower |
| ~1.9 KB, + PromEx | 910-967 (297-755) | 1,217-1,238 (384-905) | 26-36% slower |
| ~9 KB plain (1,843 B) | 1,804-1,887 (574-1,475) | 1,930-2,042 (636-1,745) | 7-12% slower |
| ~9 KB, + PromEx | 1,681-1,733 (1,332-1,451) | 2,066-2,147 (864-1,758) | 19-26% slower |

Ranges are across invocations (four without PromEx, three with). A
throwaway INLINE batch (no dirty hop; never shippable, 120 opens on a
normal scheduler) was 13-17% faster (1.9 KB: 311-316 -> 257-268 us; 9 KB:
630-648 -> 549-559 us), still under the bar. In that run the per-item path
measured 311-316 us, against 442-962 when interleaved with dirty batches:
alternating with dirty calls slowed the normal-scheduler path too. An
earlier non-interleaved run (average of 500 batches per run, min of 5)
read 423-504 us before and 403-433 after, inside this box's run-to-run
noise. So batching saves about 0.4-0.7 us per open (the inline batch's
50-90 us over 120), and the dirty hop plus running the whole list on the
one dirty scheduler gives that back and more. Not worth retrying unless
the per-open fixed cost grows.

Measured on the search and upsert NIFs (2026-10-04, dev box, min of 5-7,
identical output to the Elixir they replaced):

| NIF | Input | Elixir | Rust |
|---|---|---|---|
| `json_decode` (Qdrant query body) | 200 x 1024 vectors, 2.3 MB | 270-290 ms | 59-65 ms |
| `mmr_select` | 200 x 1024 pool, limit 50 | 654 ms | 28.5 ms |
| `dense_json` | 2,000 x 1024-d | 542 ms | 106 ms (text 43% smaller) |
| `sparse_json` | 2,000 x 200 dims | 205 ms | 38 ms |
| `pack_f32` | 2,000 x 1024 floats | 175 ms | 44 ms |
| `hmac_hex_many` | 2,000 x 2 KB / 5 x 1.5 KB | 53.7 ms / 56 us | 28.6 ms / 39 us |

`hmac_hex_many` beats OpenSSL-backed `:crypto.mac` only because it BATCHES:
one call per note, no prefixed copy per chunk, hex in Rust. A per-chunk NIF
would have lost to the NIF call overhead. Batch small pure calls; do not
port them one-for-one.

Measured on the CRDT text diff (`text_diff`, 2026-10-06,
`CrdtBridge.diff_into_text/2` end to end including the Yex edit, min of 5;
#1873). The Elixir version walked codepoint lists; the NIF compares bytes,
backs off to a codepoint boundary, and allocates nothing (peak 0). The
insert comes back as a byte range so Elixir slices it with `binary_part`:

| Input | Elixir | Rust |
|---|---|---|
| 5 KB prose, mid edit | 3.9 ms | 0.05 ms |
| 100 KB prose, mid edit | 60 ms | 0.8 ms |
| 1 MB prose, mid edit | 1,256 ms | 8 ms |
| 1 MB prose, append | 980 ms | 9 ms |
| 1 MB emoji, mid edit | 672 ms | 12 ms |
| 1 MB full replace | 2,044 ms | 13 ms |

Measured on the MCP section outline (`md_outline`, 2026-10-06,
`Sections.find/4` end to end through ParseGate, min of 5-20 interleaved,
loaded box; notes with headings, lists, fences, callouts, `%%` and `$$`, so both
parses run; #1877). Before, `Sections.scan/1` had mdex_native build comrak's
whole AST as BEAM terms and walked it in Elixir. Now Rust parses with the
same comrak (pinned `=0.55.0`, same options) and returns only the headings,
explained lines and safe ranges. "Heap" is the parse task's peak; the old
native peak was there too but invisible (mdex_native allocates with malloc):

| Input | Before: time / heap | After: time / heap / native peak |
|---|---|---|
| 5 KB | 2.6 ms / 301 KB | 2.8 ms / 13 KB / 140 KB |
| 100 KB | 47 ms / 5.7 MB | 19 ms / 257 KB / 4.0 MB |
| 1 MB | 746 ms / 49.8 MB | 264 ms / 2.6 MB / 34 MB |

At 5 KB the gate's task and the dirty hop dominate, so only the heap
shrinks (the inline variant, since dropped, ran it in 1.2 ms).

comrak's arena keeps every node with its raw content, ~100-250x what it
parses (252x on a tight list), so a whole-note parse of a 10 MB note could
reach ~2.5 GB. Since #1885 the outline parses in `links::segmented`'s
~64 KB segments, one tree alive at a time (`outline.rs`,
`outline_segmented`). Two inputs are document-wide and computed first: the
`%%`/`$$` masking (from a segmented code-range pass), and the set of
reference labels the note defines (a `[x]` heading links when `[x]: /u` is
anywhere), fed to comrak's broken-link callback. A fuzz test (20k cases in
CI, 4M run locally) holds segmented == whole. Min of 5, 1 MB, native peak
(2026-10-06; "whole" is the same code with one segment):

| 1 MB of | Whole: time / peak | Segmented: time / peak |
|---|---|---|
| tight list `- a` | 458 ms / 253 MB | 295 ms / 18 MB |
| `# h` lines | 934 ms / 163 MB | 677 ms / 37 MB |
| dense inline | 427 ms / 249 MB | 175 ms / 15 MB |
| mixed note (both parses) | 356 ms / 128 MB | 238 ms / 13 MB |

What remains grows with the result (250,000 headings is the 37 MB), so the
result is capped: past 100,000 headings + explained lines + safe ranges
(`outline.rs` `MAX_ITEMS`), or 1M code spans in the `%%`/`$$` pass, the NIF
stops parsing and returns nil; Sections answers `{:error, :too_complex}`
(counted as `section_parse_total{outcome="too_complex"}`) and the MCP tool
says to use replace_text. Nothing else about the note is affected. At the
cap the result is ~10 MB in Rust and ~8 MB as BEAM terms. Line offsets are
a pre-sized `u32` table (a doubling `Vec<usize>` hit 201 MB on 10 MB of
blank lines), and `next_cut` stops at the segment's reach (without it, a
note with no safe cut rescanned the rest per segment: 10.8 s -> 2.2 s).
Worst native peaks at the 10 MB note cap, after all of it:

| 10 MB of | Time | Native peak |
|---|---|---|
| `%% \`a\`` lines (refused) | 1.8 s | 49 MB |
| blank lines | 2.2 s | 40 MB |
| `#` lines (refused) | 0.7 s | 33 MB |
| tight list | 5.8 s | 25 MB |
| dense inline | 6.3 s | 16 MB |

Prod runs one ParseGate slot, so one of these at a time per node.
The BOM, frontmatter blanking and heading trims moved into the same call
(one NIF per outline): Elixir's share on 250,000 headings went from ~3.4 s
of trims to ~0.5 s of map building. Rust's `str::trim` and `String.trim/1`
are both Unicode White_Space (tested per code point).
Parity: a 103,000-note live differential against the
old scan, then `md_outline_golden.json.gz` (2,508 notes). The only
divergence was an old bug: two `$$` pairs sharing a CRLF line shifted every
later line number by one.

`utf16_offsets` (2026-10-06, #1877) batches the link rewriter's CRDT
offsets: every edit's start and end in UTF-16 units from one pass over the
body, reusing `text_diff`'s unit count. Before, each edit converted the
whole prefix with `:unicode` (~44 ms per MB). `Rewriter.apply_edits!/3` on
a ~1 MB emoji-heavy note, Yex edits included, min of 3-5, loaded box:

| Edits | Before | After |
|---|---|---|
| 10 | 856 ms | 67 ms |
| 100 | 7,799 ms | 239 ms |
| 1,000 | 82,783 ms | 2,861 ms |

What remains is Yex itself (each utf16-offset edit walks the text). Heap
peaks were already small (0.9-1.6 MB before, 8-416 KB after); the NIF's
native peak is its output list. The legacy `splice/2` copied the whole
note per edit (12-127 ms, ~23 MB of sampled binary garbage at 100+ edits);
it is one iodata pass now (0.5-2.4 ms). No NIF there: stdlib was enough.

`utf8_offsets` (2026-12-29, #3478) is its inverse: Yjs delta offsets to byte
offsets, so `Notes.SeenEdits` slices the UTF-8 body and never converts it
(603 + 515 ms per 4 MB with `:unicode`; about 3 ms here). It answers nil, not a
raise, on an offset the text does not have: the offsets come from a client's
update. Both count units in 4 KB blocks summed in u16, which vectorises.

Measured on the keyword encoder (dev box, minimum of 5 interleaved runs):

| Input | Elixir | Rust | Native peak |
|---|---|---|---|
| 1.1 MB prose, 1,693 chunks | 3,994 ms | 263 ms | 1.4 MB |
| 4.8 MB unique words, 4,000 chunks | 98,575 ms | 2,292 ms | 2.1 MB |

The Elixir encoder needed a 20-160 MB heap for the second input.

Measured on the link parser (`link_extract`, 2026-10-04, `Links.Parser.extract/1`
end to end, minimum of 5, loaded dev box):

| Input | Elixir regex parser | Rust | Peak: Elixir heap / native |
|---|---|---|---|
| 1 MB code-heavy | 14,293 ms | 75 ms | 93 MB / 7 MB |
| 1 MB tight list | 20,107 ms | 115 ms | 12 MB / 3 MB |
| 1 MB prose, 50k links | 1,064 ms | 121 ms | 26 MB / 18 MB |
| 2.7 MB data-URI image | 387 ms | 49 ms | n/a / 4 MB |

Frontmatter parse (`frontmatter_parse`, 2026-10-06, `Frontmatter.parse/1`
end to end, min of 5, loaded dev box; "YamlElixir" is the old path, kept as
the fallback):

| Block | YamlElixir | Rust |
|---|---|---|
| 3 keys, 96 B | 885 us | 8 us |
| 10 keys, 262 B | 1,133 us | 25 us |
| 50 keys, 1.4 KB | 2,660 us | 126 us |

Rules, not a YAML parser (`yaml.rs`): it answers only for the common shape
(column-0 keys; one-line plain or quoted scalars, flow lists of them, block
lists of them; comments) and returns nil for anything else, which then goes
to YamlElixir. Floats decline too (Erlang's float printing is not
reproduced), as do hex/octal ints and a bare `+`/`-` (yamerl reads those as
0). yamerl (`parse_yaml/1`) stays the definition, and the test diffs both live instead of
pinning a golden file: `ENGRAM_FM_CASES=100000 mix test
test/engram/native/frontmatter_parse_test.exs` after touching the rules. A
REST write also parsed the merged block twice (OKF fields, parse_status);
it is parsed once now.

Title and tags (`note_title` and a since-deleted `note_tags`, same day): a typical 5 KB note
with frontmatter, 230 inline tags and code spans went from 3.55 ms to
0.34 ms per write (tags 3.5 ms to 0.3 ms; title alone ~10 us to ~47 us, the
fixed cost of a NIF call plus telemetry). 1 MB notes: 0.6-1 s down to
60-230 ms, native peak 2-5 MB. Rules ported as rules, not a YAML crate
(see `meta.rs` for why), pinned by an 8,012-case golden set.

`note_meta` (2026-10-06) returns both from one call, sharing the frontmatter
match and the CommonMark code ranges. Use it (`Helpers.extract_title_and_tags/2`)
wherever both are needed for the same text (REST upsert, CRDT merge,
checkpoint). Two calls -> one, min of 5 on a loaded box: 52 B 14 -> 10 us,
5 KB with an H1 title 152 -> 108 us, 5 KB with a frontmatter title
125 -> 99 us, 105 KB 3.6 -> 2.1-2.5 ms.

Telemetry consequence: write paths now emit `nif="note_meta"`, so the
`note_title` series only carries the remaining single-purpose callers
(rename re-title, markdown parser), and `note_tags` is gone (its only
caller, the test-only `Helpers.extract_tags/1`, is deleted; tests read
`extract_title_and_tags/2`).
A panel or alert filtered on those names undercounts writes; filter on
`note_meta`. None existed
in this repo or engram-infra when it changed (grepped 2026-10-06).

Language ID is NOT a candidate (measured 2026-10-06, #1877). The `lingua` hex
package already wraps lingua-rs; the ~6.5 ms per call is trigram scoring, and
building the detector costs ~0.1 ms. A port to `engram_native` (lingua-rs
1.7.2, one detector per node) ran 5.0-5.3 ms per 2K-char sample both before
and after, grew `engram_native.so` from 3.9 MB to 66 MB and the clean
release build from 41 s to 114 s. Dropped; the commit is on branch
`perf/sync-audit-lingua` if the memory-accounting win ever matters.

Each link is encoded as a BEAM term as soon as it is built, borrowing from
the note where it can, so the output never exists as a Rust copy. Only the
scrub REPORT stays in Elixir (`Helpers.report_scrub/1`): Rust counts the
percent escapes that decoded to invalid UTF-8, and Elixir emits the
telemetry and log for each.

### Batch open and the vault name index (2026-10-09, #1924)

`envelope_open_many` (`Engram.Crypto.Envelope.decrypt_many/3`) opens one
column across many rows under ONE key schedule (`engram_core`'s `OpenKey`)
and builds each AAD (`prefix <> raw id`, or empty for legacy rows) in Rust.
Per-row `envelope_open` rebuilt the AES key schedule every call (~45% of a
16-byte open) and the Elixir side spent a third of a 50k-row pass in
`Ecto.UUID.dump` for the AAD; listings now select `uuid_send(id)` and pass raw
ids. Use it, via `PathCrypto.decrypt_many!/3`, for any vault-wide column
decrypt (the vault tree does). Do not add a second decrypt path.

The name index (`names.rs`, `Engram.Notes.NameIndex`) holds a vault's
decrypted paths and titles in a `ResourceArc`, so partial search never turns
plaintext names into Elixir terms (no heap copies per keystroke, nothing in
ETS or crash dumps). Fuzzy matching is `nucleo-matcher` (helix's). Built once
per vault on a dirty scheduler, patched from the `sync:<user>:<vault>`
broadcasts, dropped after 10 min idle, LRU-capped at 128 MB per node. Measured
in `cargo test --release` on the loaded dev box: 50k names, 64 ms per search.
Why not a prefix blind index: see #1925 (leaks prefix structure, no fuzzy,
truncation guidance makes it decrypt most of the vault anyway).

`tree_rows` (`Engram.VaultTree`, 2026-12-24) is the third user of `open_name`:
one page of file-tree rows, sealed names in and the reply's JSON out, so no
decrypted name becomes an Elixir term. The caller bounds the rows.

### Base64 (`b64_decode` / `b64_encode`, 2026-10-16)

`Engram.Native.decode64/1` and `encode64/1` replace `Base.decode64/1` and
`Base.encode64/1` on the CRDT hot path: `CrdtChannel` frame decode, its
`crdt_msg`/`crdt_index_msg` pushes and handshake reply, and the
`note_yjs_update` fanout in `CrdtPersistence` and `CrdtDeliver`. Pyroscope
had `Base.decode64base!/1` at 72 s flat / 88 s cum per 24h. Crate `base64`
0.22 with Elixir's exact contract: standard alphabet, padding required, no
whitespace, unused trailing bits ignored (`"QR=="` is `"A"`; the crate
rejects that by default), `:error` on bad input. StreamData diffs both on
random binaries and 20k near-valid strings (`test/engram/native/b64_test.exs`).
The output is written straight into the BEAM binary, so the peak is 0.
Inline calls (up to `@inline_max`) skip the per-call event, as the envelope
does: with PromEx attached it costs more than a 1 KB decode. Not counted in
the NIF either; add counters if the call volume ever needs a panel.

Same Xeon at load 52 (other agents), `mix run`, us per call, best of 7:

| Bytes | `Base` dec | NIF dec | NIF dirty dec | `Base` enc | NIF enc | NIF dirty enc |
|---|---|---|---|---|---|---|
| 3 | 1.6 | 1.9 | 16.7 | 1.5 | 0.5 | 19.7 |
| 64 | 4.3 | 2.9 | 17.0 | 2.6 | 1.7 | 12.3 |
| 1 KB | 27.5 | 3.7 | 14.2 | 15.7 | 2.6 | 13.9 |
| 16 KB | 390 | 61 | 49 | 188 | 26 | 69 |
| 256 KB | 6,339 | 676 | 528 | 3,210 | 607 | 561 |
| 4 MB | 95,040 | 6,305 | 5,469 | 49,020 | 5,356 | 5,927 |

`:base64` (OTP 27) was no faster than `Base`. Prod sizes (24h,
`websocket_frame_bytes_total / frames_total`): inbound `crdt` pushes average
2.8 KB on the wire, outbound `crdt` pushes 660 B, `sync` broadcasts 9.2 KB.
`frame_class_b64/1`'s 4-character prefix decode stays on `Base`: at 3 bytes
the NIF does not win.

### S3 listing pages (`xml_records/5`, 2026-12-28)

`S3.list_versions/2` and `list_parts/3` read their replies in Rust. The daily
`ReconcileAttachmentBlobs` run (10:45 UTC) parsed them with SweetXml (xmerl):
about 88 s of the worker's 113 s of CPU in its 14 minutes on 2026-12-28.
`bench/s3_xml.exs`, dev box, best of 7:

| Reply | SweetXml | Rust |
|---|---|---|
| 1 entry | 0.37 ms | 0.013 ms |
| 20 entries, 7 KB | 2.0 ms | 0.09 ms |
| 1,000 entries, 390 KB | 591 ms | 11 ms |

`roxmltree` refuses a DTD, so no entity is ever expanded or fetched. ExAws
still parses its own replies (`list_objects`, multipart start) with SweetXml,
so the dependency stays.

### All JSON (`Engram.Json`, 2026-12-28)

`Engram.Json` is the one JSON module: `json/2` replies, socket messages,
request bodies, `jsonb` columns, Req and ExAws all end there, and
`test/engram/json_library_guard_test.exs` refuses Jason or a JSON NIF called
from anywhere else in `lib/`. Results are Jason's. What Rust cannot name (a
`Decimal`, a fragment, a derived struct, a bignum) comes back as a hole that
Jason fills, and text Rust cannot decode to exactly Jason's term goes to
Jason whole. `bench/json_encode.exs`, best of 25 on a busy dev box, so read the ratios:

| Payload | Encode: Jason | Rust | Decode: Jason | Rust |
|---|---|---|---|---|
| socket push, 71 B | 1.3 us | 4.0 us | 1.6 us | (Jason) |
| one note row, 277 B | 5.0 us | 16.5 us | 11.2 us | (Jason) |
| 20 rows, 5.6 KB | 89 us | 90 us | 134 us | 126 us |
| 200 rows, 57 KB | 1.6 ms | 1.0 ms | 1.7 ms | 1.8 ms |
| 5,000 rows, 1.5 MB | 86 ms | 24 ms | 49 ms | 47 ms |
| 200 KB note | 4.2 ms | 1.1 ms | 4.0 ms | 0.9 ms |

Encoding a small message costs a few us more than Jason did: its size is not
known before it is walked. Decoding wins on long strings, not on rows.

Text of more than 20,000 values and object keys is decoded by Jason, whatever
its size: a NIF cannot be stopped, and no heap cap sees native memory. Only a
reply of our own service (Qdrant search) passes `max_values: :infinity`, as
the 5,000-row decode above does.

Frames of the signed-in socket get one value per 10 bytes, 600,000 at most
(`EngramWeb.MeteredSerializer`): an 8 MB batch of note-sized maps holds about
592,000, Rust decodes it under 7M words of heap cap, and Jason needs about
10M, which is the socket's whole cap. Worst text found at 600,000: 307 to
536 ms on the dirty scheduler, up to 46 MB native (dev box). Sockets that need
no token refuse a message over 64 KB undecoded (`SmallMessageSerializer`).

About 15 small `Req` request bodies (Paddle,
the heartbeat, some Qdrant and Tantivy calls) are still encoded by Jason: Req
calls it on whatever `json:` holds.

Two traps, both measured here. Copy nothing per row: reading a field name out
of the VM for every row made the first encoder slower than Jason, and a new
key term per object took an 8 MB socket frame to 50 MB of heap
(`parse_heap_limit_test.exs`), so both directions keep one copy per distinct
name. And a NIF call costs more than Jason on a small message, so short text
is decoded by Jason.

### Request bodies (`json_decode/2`, 2026-12-28)

`Engram.Json.decode_body!/2` is the `Plug.Parsers` decoder. Plug decodes a body over
250 KB in a process capped at 32 MB of heap and answers 413 past it; Jason's
escape lists crossed that at a few MB, so prod refused a 5.8 MB note sync and
1.7 MB MCP appends. Through `Plug.Parsers`, dev box, best of 5-15:

| Body | Jason | OTP `:json` | Rust |
|---|---|---|---|
| note, 5 KB | 0.09 ms | 0.08 ms | 0.04 ms |
| note, 200 KB | 3.7 ms | 1.6 ms | 0.62 ms |
| note, 1.7 MB | 25 ms | 15 ms | 4.5 ms |
| note, 5.8 MB | refused | 51 ms | 17 ms |
| `\uXXXX` text, 11 MB | refused | 363 ms | 101 ms |

Plug's cap cannot see native memory, and decode cost follows the number of
values, not the bytes. Client text therefore passes `max_values`, set per
parser in `EngramWeb.BodyLimits` (20,000 before auth, 100,000 after). Worst
measured at 100,000 on an 11 MB body: 17 MB native, plus 15 MB of decoded
terms and their strings. Do not raise a limit without timing the dirty call
it allows: nothing can stop one. Object keys are compared by hash, and only
when the VM reports a repeat (the old scan per key was quadratic). Strings
are built with `NewBinary` (on the heap up to 64 bytes), about twice as fast
on bodies of many short strings as `str::encode`.

### JSON string escape (`json_string`, 2026-12-04)

`Engram.JsonStrings.prepare/1` swaps every string of 1 KB or more in an
MCP tool result or a REST note reply for a `Jason.Fragment` holding
`Engram.Json.fragment/1` (`Native.json_string/1`): Jason's default escape, quotes included, byte for
byte, written straight into one binary. Jason's own escape builds a slice
and two list cells per escaped byte on the request process's heap, and a
note body has a `\n` every ~60 bytes: a 4 MB get_notes reply (its content
twice, text block and structuredContent) built ~67 MB of iolist there.
Pyroscope (prod, 24 h, 2026-12-04) had `Jason.Encode.escape_json*` at
9.6% of samples. Encode only (`bench/get_notes_encode.exs`, debug NIF):
20 x 200 KB 683 -> 50 ms, peak heap 67 -> 0.14 MB. Parity: the property
tests in `test/engram/native/json_string_test.exs` (Jason is the oracle)
and the get_notes golden bytes
(`test/support/fixtures/mcp_get_notes_golden.json`). Invalid UTF-8
raises `Jason.EncodeError` as before. Release throughput:
`json_string_bench` in CI's Rust step.

### Rival-lineage audit (`yjs_root_inserts`, 2026-10-20)

`Engram.Notes.LineageAudit` (read-only, run via `bin/engram rpc`) lists every
ROOT insert (no origin, no right origin) in a note's body as `{client, live,
total}` UTF-16 lengths, wholly deleted roots included. Two or more live roots
is a RIVAL: a doubled body (the fresh-device seed, plugin #619). One live root
beside a dead one is a SUSPECT: either a duplicate the user deleted, or a
fresh seed over a cleared-and-retyped note ("new textnew text"). Counting live
roots alone missed that second case, so the NIF returns the dead ones too;
triage reads the text to tell them apart, and the audit never outputs it. y_ex
and yrs keep `Item.origin` private, so `yjs_lineage.rs` walks the stored v1
update with yrs's public `DecoderV1` + `ItemContent::decode`, the same steps
as `Update::decode`. `yrs` is pinned to y_ex's minor (0.25). Always dirty: an
ops audit, never on a request path.

The input must only ever be yrs's own fresh re-encode of stored state
(`Yex.encode_state_as_update/1`), never client bytes:

- yrs's `IdRange` and `Any` decoders allocate from varint lengths read off
  the wire (`Vec::with_capacity(len)`). A crafted length is an allocation
  failure, and that aborts the whole BEAM (rule 5 below).
- A raise would carry the input, a plaintext note body, into error reports.

### Client Yjs bytes (`yjs_frame_ok` / `yjs_sv_ok`, 2026-12-10)

Every Yjs frame a client sends passes `CrdtTransport.safe_wire_frame?/1`
(`Engram.Native.yjs_frame_ok?/1`) before y_ex sees it; client state vectors
pass `plausible_state_vector?/1` (`yjs_sv_ok?/1`). `yjs_bounds.rs` walks the
v1 grammar yrs 0.28 decodes, without allocating, and refuses a count the
remaining bytes cannot back, `Any` nesting past 64 arrays or maps, and
varints past 10 bytes or their field width. yrs 0.28 reserves fallibly, but
it still sizes from wire counts and recurses per `Any` level with no limit;
an allocation failure or a stack overflow ends the BEAM, and `catch_unwind`
stops neither. A new entry point that takes client Yjs bytes calls the guard
first. The walk must match yrs: after a yrs bump, check `Update::decode`,
`ItemContent::decode`, `Any::decode` and `TypeRef::decode` against it. Tests:
golden JS-written updates (`testdata/yjs_updates_golden.txt`, regenerate with
the `.cjs` beside it), and a differential check that every truncation or
single-byte mutation the walk accepts, yrs decodes. Sized (inline up to 16
KB, dirty above).

### Note text from the CRDT state (`crdt_text`, 2026-12-16, SQL phase 2 B0)

`Engram.Notes.CrdtText.derive/3` reads a note's text off its stored state
plus its update-log tail in one call (`crdt_text.rs`), the decode half of
storing each body once (spec `2026-12-12-sql-phase2-db-cleanup-perf-design.md`
section 3). Every input passes `yjs_bounds::update_ok` first, so tail rows
(client bytes) are safe. Rust returns the whole text for a doc with no
frontmatter order, else the body plus order/values/raws for
`Frontmatter.project/4` (the YAML emit stays in Elixir, see the Ymlr row
above), else `:fallback` (a non-string frontmatter value: Yex projects it).
Canvas still projects through Yex (`CanvasCodec.project/1`, Jason number
formatting). B2 (#3037): `Engram.Notes.BodyRead.put_content/2`, called by
both decrypt points (`Crypto.maybe_decrypt_note_fields/2`,
`maybe_decrypt_note_body/2`), serves every text read from it behind the
`body_from_state` flag (default off; state only, no tail: `content_ct` and
`crdt_ct` are written together). Rows with no state, non-projectable notes
and failed derives read `content_ct` and count
`engram_prom_ex_notes_body_read_total{source="stored"}`. Reads that hand
the body on select the state through `NoteBody.read_fields/0`. The drift
compares read `content_ct` through `Crypto.decrypt_note_fields_stored/2`. Pinned by `test/engram/notes/crdt_text_golden_test.exs`
(the 809 golden notes seeded and edited, plus unicode, frontmatter, large,
tombstone-heavy, tail and canvas cases: derive == stored text == Yex
projection). `crdt_text_bench` (CI's Rust step) prints p50/p99 per size
bucket against today's `content_ct` open, and the native peak.
`Engram.Notes.BodyDriftAudit` is the staging/prod drift audit (counts only,
HMAC'd ids; prod runs it by the `body_drift_audit` flag, see
`service-flags.md`). Sized (inline up to 16 KB of state plus tail, dirty above).

### Attachment segments (`segment_*`, 2026-12-09, #2896)

Format v2 (framing `nonce || ct || tag`, the 45-byte fixed-width segment AAD,
layout and offset math, the part-size rule, reader rules, and the v2
plaintext digest over fixed 8 MiB chunks) lives in
`native/engram_core/src/segment.rs`, shared with the wasm clients that seal
parts for direct-to-S3 uploads. `SegmentedCipher` and the upload/read paths
call it through the NIF; nothing in Elixir rebuilds the AAD or offsets.
Golden vectors (`native/engram_core/fixtures/segment_v2.json`) were sealed by
the old Elixir `SegmentedCipher` and checked with Python `cryptography`; the
Rust tests and `test/engram/attachments/segment_golden_test.exs` both assert
them.

`bench/segment_cipher.exs` (shared dev box, three runs, noisy; old = Elixir AAD
and `nonce <> ct` framing around `Envelope`):

| Segment | Seal old | Seal new | Open old | Open new |
|---|---|---|---|---|
| 1 KiB | 11-14 us | 8-13 us | 7-11 us | 8-14 us |
| 64 KiB | 142-294 us | 84-103 us | 84-107 us | 85-92 us |
| 8 MiB | 16.5-28.4 ms | 13.3-24.7 ms | 12.8-14.6 ms | 12.6-14.5 ms |

Seal saves the Elixir-side copy of the whole segment; open is the same AES
work either way. Small opens pay `sized/3`'s telemetry event (the envelope
pair skips it inline); a segment is at most one per 8 MiB of file, so that
stays.

### Staged seal helpers (`segment_digest_of_chunk_hashes`, `segment_part_closes_v3`, 2026-12-18)

The staged (MCP) upload seal (spec `docs/superpowers/specs/2026-12-18-mcp-direct-uploads.md`)
needs two rules that already live in engram_core, so it calls them instead
of restating them in Elixir: the v2 plaintext digest from per-part SHA-256
values (`segment::of_chunk_hashes`, the golden-tested digest the clients
use) at complete, and the v3 part-close rule (`Packer::closes`, the same
function `Packer::plan` uses, pinned by `packer_closes_streamed_equals_plan`)
once per segment while the job streams. Single source of truth is the
reason; neither is a speed port.

`bench/staged_seal_nifs.exs` (shared dev box, one run; "elixir" is the same
math written inline, which the code never had):

| Call | Elixir | NIF |
|---|---|---|
| digest, 3 parts | 1.35 us | 1.37 us |
| digest, 128 parts (1 GiB) | 18 us | 24 us |
| digest, 2560 parts (20 GiB) | 418 us | 797 us |
| part close | 0.07 us | 0.35 us |

The NIF loses on marshaling the hash list; it runs once per file (under
1 ms at the 20 GiB cap) and the close check once per 8 MiB segment, both
noise next to the segment's zstd and AES work. Kept for the one-rule
guarantee.

## The memory standard

BEAM tooling (`:erlang.memory/0`, `max_heap_size`, recon_alloc) cannot see a
NIF's own `malloc`; it is how y_ex's memory went unseen. Each of the
following closes part of it:

1. **Allocate through the BEAM.** `native/engram_native/src/memory.rs` is the
   `#[global_allocator]`: rustler's `EnifAllocator` (so the bytes land in
   `:erlang.memory(:system)`) wrapped in a counter. Not active under
   `cargo test`, where no BEAM exists.
2. **Report every call's peak.** A dirty-scheduler NIF runs start to finish
   on one OS thread, so a thread-local live/peak pair, reset on entry, is
   that call's native high-water mark. The one exception is the keyword
   encoder's worker pool (below, "Worker threads"): each worker run is
   measured on its own thread and the runs' peaks are added to the caller's.
   Any other NIF that hands work to a thread must do the same.
3. **One telemetry shape for every NIF.** `Engram.Native.call/4` emits
   `[:engram, :nif, :call, :stop]` with `duration`, `native_peak_bytes`,
   `input_bytes`, metadata `%{nif: atom}`. `Engram.PromEx.Native` exports a
   call count and summed duration (integer microseconds); the peak and input
   bytes stay in the event for tests and ad hoc handlers, not `/metrics`.
   One exception: inline format-0 envelope calls emit nothing and are counted
   in the NIF instead (above, "Envelope telemetry"); the event cost 7x the
   crypto on a 40-byte field.
4. **Watch what nobody attributes.** `[:engram, :vm, :native_memory]` (polled
   every 15 s) reports `charged - :erlang.memory(:total)` as `unaccounted`, where `charged` is `anon + shmem` from the cgroup v2 `memory.stat`, read only when `/proc/self/cgroup` is `0::/` (a container with its own namespace, as on Fargate; anywhere else that file is the whole host), falling back to RSS. Not `memory.current`: it adds page cache and kernel memory (socket buffers), which grow with files read and connections held and would read as a leak (tag `source` says which). Before 2026-12 it was RSS minus total, which overstated by ~55 MB because the JIT double-maps code pages and RSS counts both; expect a one-time drop. `allocated` (sum of ERTS allocator carrier sizes, pooled carriers included) minus `erlang_total` is allocator slack. A
   third-party NIF on its own allocator only shows up there. It is tens of
   MB at boot (code, shared libraries) and can go negative (the BEAM counts
   allocated memory the OS has not made resident), so alert on growth, not
   level.
5. **Never a hard allocation limit.** A null from the allocator aborts the
   whole node and `catch_unwind` cannot stop it. Bound memory by design and
   prove it with the peak instead (below).

## Tests every NIF ships with

- **Peak bound** (the `max_heap_size` analogue): pathological inputs (one
  huge token, many chunks) and `assert peak <= k * input_bytes + slack`.
  Peak per input byte depends on the input's shape (one huge CJK word
  measured ~30x), so the real bound is on the INPUT: bound what each call
  receives (below).
- **Bound every input at the Elixir wrapper.** The keyword encoder takes at
  most 256 chunks (each at most 2 KB) per call and reads at most 4,096
  characters of a query, and does not stem tokens over 64 bytes (some
  generated Snowball stemmers are quadratic in word length: a 200 KB "word"
  took 4 s). Guards that the Elixir code had (key length, `avgdl > 0`) stay
  in the wrapper: a NIF returns garbage where Elixir raised.
- **Leak:** `Engram.NativeLeak.assert_no_leak(fun)`. The regex crate keeps a
  match cache per pool stack (8, picked by thread id), and the envelope keeps
  thread-local zstd contexts: both are allocated the first time a call lands
  on a thread, and kept. No warm-up can reach every thread: a dirty NIF runs
  on whichever dirty CPU thread is free, and `spawn_opt {:scheduler, id}`
  pins only the normal scheduler. A pinned per-scheduler warm-up still
  flaked in the full suite (+74,508 bytes, one regex cache, when a call first
  reached an unwarmed dirty thread mid-measurement). So the helper runs
  windows of 300 calls until one leaves `live_bytes()` unchanged (up to 10):
  that cache growth is bounded and stops, a leak grows in every window. A
  deliberate 16-byte leak fails all 10 (`[4800, ...]`). It cannot see a leak
  rarer than once per 300 calls.
- **Behaviour parity:** when porting, capture golden output from the Elixir
  code BEFORE deleting it, and keep its behaviour tests running against the
  NIF. The keyword port kept `tokenizer_test.exs` and `qdrant_sparse_test.exs`
  unchanged and added a 490-case golden set
  (`test/support/fixtures/keyword_tokens_golden.json`).
- **Rust-only tests** live in the crate (`cargo test`): the segmented-parse
  fuzz, panic guards, linear-time bounds. Time limits must only catch a
  complexity blowup (size the input so quadratic is >10x the limit and
  linear is <1/10 of it), never a slow runner. The counting allocator wraps
  the system allocator under `cargo test`, so memory tracking is tested too.

### Where each check runs

| Check | When | Blocks |
|---|---|---|
| `cargo fmt --check`, `cargo clippy -D warnings`, `cargo test` (fuzz at 20k), wasm32 guard | `native` jobs, every PR touching `native/`, `test/support/fixtures` or CI config | merge (gated by the required `ci` check) |
| Elixir NIF tests: golden sets, peak, leak, telemetry | `unit-tests`, same | merge |
| Fuzz at 1M cases on a new seed per run (the run id), `cargo audit` (RustSec) | nightly `native-deep` in `cron.yml`, or dispatch `task=native-deep` | nothing; alerts Discord on failure |
| Dependabot cargo updates | Wednesdays; patch+minor grouped and auto-merged once green | via the above |

`cargo audit` is nightly, not per-PR, so a newly published advisory does not
red unrelated PRs. Run the deep fuzz locally after touching the cut rules or
bumping pulldown-cmark: `ENGRAM_FUZZ_CASES=1000000 ENGRAM_FUZZ_SEED=7 cargo test --release segmented`.

How the segmented-parse fuzz finds bugs (`src/fuzz.rs`, redesigned in
#2925): the checks cut at every safe line (segment = 1), so a cut lands next
to every construct in the document without volume. Bugs come from which
pieces meet across a cut, so every one- and two-piece document is checked
exhaustively, then random 3-40 piece ones. A failure is shrunk to the fewest
pieces that still fail and printed with its seed and case. Mutation check
(#2925): each cut rule, the open-block retry, the lone-CR and label rules,
and off-by-one cuts, removed one at a time, all fail within PR CI's run.
Gap (same before the redesign): forced cuts (no safe cut for 64 KB,
`FORCE`) need 64 KB+ documents, so the fuzz never makes one; unit tests
cover them (`a_forced_cut_never_splits_an_open_fence`,
`one_huge_line_segments_in_linear_time`).

## Scheduling

`schedule = "DirtyCpu"` on everything whose input size the caller controls,
EXCEPT small inputs on a hot path. Nineteen NIFs export a normal and a
`_dirty_nif` variant: `link_extract`, `note_title`, `note_meta`, `utf8_scrub`,
`cache_digests`, `chunk`,
`frontmatter_split`, `frontmatter_parse`, `text_diff`, `utf16_offsets`, `utf8_offsets`,
`hmac_hex_many`, `json_decode`, `json_string`, `xml_records`, `envelope_seal`, `envelope_open`, `envelope_open_many`, `tree_rows`,
`b64_decode`, `b64_encode`, `yjs_inserts_cr`. `tokens_with_len` is always
dirty (through `call/4`): it allocates and stems per token, and
`keyword_encode_bench` found no size small enough to be safely inline.
`frontmatter_split` calls its inline
variant at any size, which reads at most 16 KB (`INLINE_FENCE_SCAN`; the
scan is line by line to the closing fence, so an unclosed fence over many
short lines is its worst case) and answers `:reschedule` past that, like
`envelope_open`; both go through `rescheduled/4` in `Engram.Native`. `envelope_open`'s
inline variant also refuses to inflate a zstd body declaring over 16 KB
(decompression work is not bounded by input size): it returns `:reschedule`
and the wrapper reruns the dirty variant (`sized/4`'s `dirty: true`). That
budget is in the NIF, so the pair is written out in `lib.rs` rather than with
`sized_nif!`. `md_outline` does not: comrak takes ~10 ms on 16 KB of
dense markup (tight list, `# h` lines; 0.1 ms on prose), so it is always
dirty. Up to 16 KB of input (`@inline_max`, well under 1 ms) runs
on the calling scheduler. A note write must not queue behind a long
keyword encode on the one dirty scheduler, and the hop alone cost ~20 us.

`chunk` over 256 KB (`@slice_from`) is not one dirty call: `chunk_job_nif`
makes a resumable `chunker::Job` (a resource) and `chunk_step_nif` reads one
64 KB heading segment per dirty call, so the scheduler is free between
steps. A 10 MB heading tree took one 8-20 s call; its steps take at most
~120 ms each (debug-profile NIF, #2151). The steps' chunks equal the one
call's (`chunk_dirty_nif` stays for tests). Text with no heading is one
section and one step, at ~10 MB/s.

One rule, one place each side. Rust: declare the pair with
`sized_nif!(f, f_nif, f_dirty_nif, ...)` in `lib.rs`, never by hand (except
`envelope_open`; see above). Elixir:
add `{name, inline_nif, dirty_nif, arity}` to `@sized` in `Engram.Native`
(it generates the stubs) and call `sized(name, input, args)`; `input` is
what `call/4` measures (a binary, iolist or byte count). Never write the
`> @inline_max` check yourself; the exceptions are the envelope pair's and
base64's event-free inline paths inside `Engram.Native` ("Envelope
telemetry", "Base64").
Telemetry metadata carries `dirty: true | false`.
Dirty CPU schedulers cannot be preempted and default to one per normal
scheduler. **Prod tasks run ONE** (`task_cpu_units = 512` → `BEAM_SCHEDULERS=1`,
`+SDcpu 1:1`, engram-infra `main/envs/prod/ecs.tf`, `rel/env.sh.eex`), shared
with lingua. Calls queue behind each other there, which is
fine while each is short (the keyword encode is ~0.25 s per MB). If a NIF ever
runs for seconds per call in prod, chunk the input or raise `+SDcpu` before
adding callers.

### Worker threads (keyword encode)

`encode_documents_nif` may split a batch into contiguous runs on a rayon
pool owned by the NIF (`lib.rs` `pool()`), sized from the worker count the
wrapper passes: `:erlang.system_info(:dirty_cpu_schedulers_online)`, which
`rel/env.sh.eex` sizes from the real CPU quota (`BEAM_SCHEDULERS` on
Fargate). NOT `std::thread::available_parallelism()`: on Fargate the quota is
on the task's microVM, the container cgroup reads `max`, and std sees 2 CPUs
on the 0.5 vCPU task. Prod passes 1, so it keeps the sequential path (each
vector becomes a BEAM binary as it is built) and never builds the pool; a
bigger task spreads the batch with no code change. Batches under 64 KiB stay sequential too. Output
is identical for any worker count (results merge in input order; dims are a
pure function of the token), pinned by `parallel_runs_equal_the_sequential_run`.
The pool is kept while the passed count holds (so each worker's `re!`
regexes are made once) and rebuilt at the new size when it changes. Peaks: each run is measured on its worker and the sum is added to the
caller's (an upper bound); worker threads' live counters drift because
output is freed on the caller (memory.rs).

### Keyword encode cost (2026-11)

Per call the encoder keys HMAC once (`keyed()`), interns each distinct
word once (stem and HMAC on first sight only), and lowercases ASCII text in
place without NFKC or the Latin-mark regex (`is_nfkc_quick` skips NFKC for
other already-normalized text). The packed output is pinned byte for byte
by `encode_documents_output_matches_the_golden_bytes`
(`src/testdata/keyword_encode_golden.json`); regenerate it only for a
deliberate output change, which is a keyword index version bump. Throughput
and peak: `keyword_encode_bench` (ignored; CI's Rust step prints it).
`QdrantSparse` sends at most 256 KiB of text per call (a bigger text goes
alone).

## Build

- Toolchain pinned in `native/rust-toolchain.toml` (the workspace) and installed
  by rustup in the Dockerfile builder stage and CI's mix-builder image (keep
  the three versions in sync). Runner-host jobs install rustup into the
  runner user's home once per VM. The runtime image has no Rust.
- Compiled from source by `mix compile` (rustler), not rustler_precompiled:
  that pipeline is for Hex packages.
- Build for baseline x86-64. Never `-C target-cpu=native`: CI runners and
  Fargate are different CPUs.
- CI change detection (`ci/fingerprint/groups.sh`) hashes `native/` with the
  Elixir source, and the `_build` caches carry `priv/native` (the built
  `.so`). Without the latter a host job restores a manifest that says the
  crate is compiled and loads a missing or stale library.
- Adding a NIF function: add it to the Rust `#[rustler::nif]` list AND the
  stub in `Engram.Native`, route it through `call/4` so it emits telemetry,
  and give it a peak-bound and a leak test.
- Test-only NIFs (the fixed-nonce `envelope_seal_with_nonce_nif`) sit behind
  the `engram_native` cargo feature `test-hooks`, which `config/dev.exs` and
  `config/test.exs` pass through Rustler (`config :engram, Engram.Native,
  features: [...]`); `Engram.Native` defines their stubs only under the same
  config. `prod.exs` does not set it, so the release `.so` does not export
  them. Dev and test must agree: Rustler writes one `priv/native/*.so` that
  every `MIX_ENV` shares through the `_build/<env>/lib/engram/priv` symlink,
  and a module whose NIF library exports a function it lacks fails to load.
  `Engram.Native` lists that `.so` as an `@external_resource`, so after a
  local `MIX_ENV=prod mix compile` the next dev/test compile sees its digest
  change, recompiles the module and rebuilds the env's own library. (Touching
  `native.ex` would not: Mix compares digests, not mtimes.)
- **A shared `CARGO_TARGET_DIR` loads another branch's `.so` (2026-11-07).**
  On the dev box every builder sets
  `CARGO_TARGET_DIR=$HOME/.cache/engram-native-target` (with `nice -n 19` and
  `CARGO_BUILD_JOBS=2`) so worktrees do not each rebuild the NIF at full
  speed; a hook enforces the prefix. That dir is shared by every branch. When
  one branch changes the Rust NIF (R3c added `chunk_nif/6`), its build writes
  its `.so` there, and a NON-forced `mix compile` on a different branch then
  picked up that library silently. The BEAM stubs and the loaded NIF
  disagreed, so tests passed or failed for reasons unrelated to the branch.
  A `mix compile --force` rebuilt the right `.so`. Rules:
  - A branch that changes `native/` builds with its own target dir, e.g.
    `CARGO_TARGET_DIR=$HOME/.cache/engram-native-target-<branch>`.
  - Every other branch makes its first compile after ANY NIF change lands
    elsewhere (another worktree, a rebase onto it) a forced one.
  - Trust no test result from a non-forced build when a NIF changed nearby.
- rustler: the crate and the hex package move together (0.38 both). The hex
  dep carries `override: true` because lingua pins an optional
  `rustler ~> 0.37.1` it only uses to force-build; lingua loads its
  precompiled NIF.
- rustfmt/clippy come from the CI rustup install (`--component`), not
  `rust-toolchain.toml`: the release Dockerfile copies the official image's
  minimal toolchain, and listing components there would make the image build
  download them.

## Gotchas found on the way

- **OTP's regex Unicode is from 2021.** OTP 27 bundles PCRE 8.45, whose
  Unicode tables disagree with current Unicode on ~39k codepoints. The Elixir
  tokenizer classified characters with them, and OTP 28 (PCRE2) would have
  changed tokens silently on upgrade. The Rust tokenizer uses current Unicode,
  pinned by `Cargo.lock`. A tokenizer change bumps `Engram.KeywordIndex`
  `@version`; `ReconcileEmbeddings` then rebuilds every note's keyword
  vectors in place, no Voyage spend and no operator step
  (`docs/context/index-version-self-heal.md`). Before bumping, wait until the WORKER tier
  is on the new release (`count by (role) (up{job="prometheus.scrape.engram_app"})`)
  so an older worker does not apply the old encoding.
- **`str::to_lowercase` applies Greek final sigma; `String.downcase` does
  not.** Lowercase per char (`flat_map(char::to_lowercase)`).
- **Stemmers come from a crate, not our repo:** `snowball_stemmers_rs`
  (generated by the official Snowball compiler, all 36 languages we use).
  `rust-stemmers` lacks nine languages LangDetect produces (ca, cs, eo, et,
  id, ga, lt, pl, eu); `waken_snowball` lacks cs and pl. The crate matched the
  old Elixir stemmer on all 490 golden cases. Prefer a maintained crate over
  vendored generated code; a stem change only needs the sparse re-index.
- **Index order is not part of the sparse contract.** Qdrant sorts indices on
  upsert and rejects duplicates, so the NIF emits sorted, merged indices.
- **pulldown-cmark keeps a node per inline item for its whole input.** That
  is 36x the input on a tight list and 73x on code-heavy markdown, worse than
  the regexes it replaced. `links.rs` parses in ~64 KB segments, cutting
  before a column-0 line that closes every open paragraph and container
  (after a blank line, or a list item, fence or ATX heading). pulldown-cmark
  then rejects a cut if a fenced or raw-HTML block runs to the segment's end,
  since a hand-written tracker for those cannot match it (it ends lines at a
  lone `\r` in one scanner and not in another). A rejected segment is re-cut
  just before that block when a cut may go there, else retried at double
  length: doubling alone grew to the whole note when candidate cuts kept
  landing inside fences (`# x` lines in code), and the heading pass peaked at
  7x a code-heavy note. The chunker reuses this pass (`links::segmented`).
  Text with no safe cut at all (a million `-` lines, setext runs, one long
  paragraph of `#tags`) is cut at a line anyway once 128 KB have no safe cut:
  pulldown-cmark's tree reached 72x such a note when parsed whole. A fuzz test asserts
  segmented == whole-document on generated markdown; run it deep (1M cases)
  after touching the cut rules.
- **Dense vector JSON prints the shortest f32, not the widened f64.** Qdrant
  stores f32, so `0.1` lands on the same f32 as `0.10000000149011612` did;
  a cargo test sweeps 2M bit patterns through f64 -> f32 to prove it. A test
  that reads the upserted JSON back must compare as f32.
- **`Jason.decode/1` keeps the FIRST of a repeated object key** (not the last,
  which is what `serde_json::Value` does). `json_decode` builds terms with a
  `DeserializeSeed` and de-duplicates first-wins. serde_json refuses nesting
  past 128 levels; Jason has no limit (Qdrant never nests that deep).
- **Run cargo tests with `--release`** (as CI does): the linearity tests in
  `links.rs`/`meta.rs` time themselves and fail in a debug build.
- **YamlElixir renames every `<<` key to a fresh `"<<N"`** (its merge-key
  handling), so it disagrees with itself run to run on such a block. A
  differential test must keep `<<` out of its generator.
- **A sensitive process cannot be call-counted.** `Crypto` sets
  `Process.flag(:sensitive, true)`, and from then on `:erlang.trace_pattern`
  `call_count` silently reads 0 for that process. A "this write parses N
  times" test does not work through a write path; count by reading the code.
- **This dev box cannot run Qdrant.** Its Xeon E5-2650 v2 lacks AVX2, and
  Qdrant 1.17 dies with SIGILL (exit 132) on collection create. Qdrant
  integration tests run in CI only.

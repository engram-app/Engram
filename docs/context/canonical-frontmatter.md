# The canonical frontmatter block: one Rust serializer

_Last verified: 2026-12-17 (#3036)_

## Where it lives
- `native/engram_core/src/frontmatter_emit.rs`: `emit(order, value, raw)`, `emit_key`, `unique_keys`, `erlang_float`. Pure, no deps, so the plugin can run it as wasm32.
- Backend: `Engram.Notes.Frontmatter.emit/3` (NIF `frontmatter_emit`), so `project/4`, `CrdtBridge.project` and `CrdtText.derive` all render through it. Ymlr is a test-only dependency, kept as the oracle.
- The contract: `native/engram_core/fixtures/frontmatter_canonical.json`, GENERATED from the Rust module (`ENGRAM_REGEN_FIXTURES=1 cargo test -p engram_core frontmatter_emit`, then review the diff). The Rust test fails when the file is stale; `test/engram/native/frontmatter_canonical_test.exs` asserts the backend against it; the web app runs the same Rust as wasm (`fm_emit` in `native/engram_wasm`, `frontmatterEmitter()` in `frontend/src/lib/engram-core.ts`) and asserts the file in `frontmatter-canonical.test.ts`; the plugin (WASM) must assert the same file.
- After changing the emitter, rebuild the committed web module (`native/engram_wasm/build.sh`, or take the `engram-core-wasm` artifact from the failed CI `native` job).

## The form
- Each key once, at its FIRST position in the order (the CRDT order array can hold a key twice after concurrent lifts).
- A degraded key's raw span is copied verbatim and wins over a value.
- Everything else is Ymlr 5.1's render: dash lists indented two spaces (what Obsidian's Properties editor writes), quoting only where YAML needs it, Erlang float format, LF between lines, one trailing newline. A CR inside a multi-line value stays in its literal block, as Ymlr wrote it (a YAML reader folds it to LF), so the block is not always CR-free.
- Where Ymlr followed the BEAM rather than a rule, the canonical form chooses: object keys always in bytewise order (Ymlr used hash order past 32 keys), JSON deeper than 64 levels is written as a plain string, and a map key with a line break is double-quoted YAML (Ymlr wrote `inspect/1` of it).

## Why byte-identical to Ymlr
`content_hash` is taken over the projected text. Any byte the new emit changes moves the hash of every note it touches and gives each one an indexing pass, and the clients (plugin `yaml`, web `yaml`) disagree with the server until they switch. The oracle test diffs generated keys and values (floats over every magnitude included) against Ymlr; anything outside the three choices above is a bug.

## Repeated keys in a block
Repeated top-level keys keep the FIRST value and position: YamlElixir (yamerl) does this, and the Rust fast-path parser (`engram_native/src/yaml.rs`) now does too. Before #3036 the fast path returned None for them, so `chunker.rs` `props()` read no values and a properties-only note with duplicated keys was embedded on its head alone.

## Cost of a format-only change
A pass over a note whose text changed only in frontmatter format sends nothing to Voyage: body chunk fingerprints exclude byte offsets, and the raw frontmatter chunk is keyword-only (BM25, computed locally). The properties-only dense chunk reads parsed values, so it is unchanged too. Pinned by "a frontmatter format-only change" in `test/engram/indexing_chunk_reuse_test.exs`.

## Reading the block back in the web app
The raw editor parses the text it was shown, and a YAML reader does not always get the stored value back: the text `.5` is written plain and reads as a number, and a plain JS number would lose the digits of a long integer or turn `1.0` into `1` (hence `intAsBigInt`). So `applyParsedFrontmatter` compares against the text the edit started from and writes only the keys that differ. Key order comes from the YAML document, never from a `^key:` line regex, which skips the quoted keys this serializer writes.

## Not yet
- The plugin still renders with the `yaml` npm package until it switches to the WASM build (#3036 PR B).
- Stored `content_ct` written under older rules (keys written twice in August 2026, verbatim flow lists) is rewritten by the off-peak normalization pass, #3065, gated on the plugin release.

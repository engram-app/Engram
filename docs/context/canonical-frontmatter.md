# The canonical frontmatter block: one Rust serializer

_Last verified: 2026-12-17 (#3036)_

## Where it lives
- `native/engram_core/src/frontmatter_emit.rs`: `emit(order, value, raw)`, `emit_key`, `unique_keys`, `erlang_float`. Pure, no deps, so the plugin can run it as wasm32.
- Backend: `Engram.Notes.Frontmatter.emit/3` (NIF `frontmatter_emit`), so `project/4`, `CrdtBridge.project` and `CrdtText.derive` all render through it. Ymlr is a test-only dependency, kept as the oracle.
- The contract: `native/engram_core/fixtures/frontmatter_canonical.json`, GENERATED from the Rust module (`ENGRAM_REGEN_FIXTURES=1 cargo test -p engram_core frontmatter_emit`, then review the diff). The Rust test fails when the file is stale; `test/engram/native/frontmatter_canonical_test.exs` asserts the backend against it; the plugin (WASM) and the web app (a thin TS copy, no WASM because of CSP, see `frontmatter-fence-rule.md`) must assert the same file.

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

## Not yet
- Plugin and web still render with the `yaml` npm package until they switch (#3036 PR B and C).
- Stored `content_ct` written under older rules (keys written twice in August 2026, verbatim flow lists) is rewritten by the off-peak normalization pass, #3065, gated on the plugin release.

## The normalization pass (#3065)
- `Engram.Workers.NormalizeFrontmatter`, a cursor chain (100 notes a page, next page 30 s later) that runs only inside the 10:00-11:15 UTC window. Flag `frontmatter_normalize` (flags-only, default OFF). Start it with `NormalizeFrontmatter.start(user_id: ...)` over rpc. Keep it off until the plugin renders with this serializer (Trap 0b).
- It writes only notes classified `:frontmatter_format_only` (`BodyDrift.derive_classify/4`), through `CrdtCheckpoint.checkpoint_pruning/5` with `format_only: {stored_hash, canonical_hash}`. That is a normal content write (version, seq, fanout, announce) with no history copy and no NoteCommitted job, and it moves `embed_hash`/`dense_indexed_hash` forward where they were current. So the cost is 0 embeds.
- It skips notes being edited: a tail, a live room, `updated_at` after `EmbedNoteDense.quiet_before/1`, or `embed_hash != content_hash`. A skipped note gets another chance on a later run.

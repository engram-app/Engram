# The canonical frontmatter block: one Rust serializer

_Last verified: 2026-12-21 (#3036, quoted keys)_

## Where it lives
- `native/engram_core/src/frontmatter_emit.rs`: `emit(order, value, raw)`, `emit_key`, `unique_keys`, `erlang_float`. Pure, no deps, so the plugin can run it as wasm32.
- Backend: `Engram.Notes.Frontmatter.emit/3` (NIF `frontmatter_emit`), so `project/4`, `CrdtBridge.project` and `CrdtText.derive` all render through it. Ymlr is a test-only dependency, kept as the oracle.
- The contract: `native/engram_core/fixtures/frontmatter_canonical.json`, GENERATED from the Rust module (`ENGRAM_REGEN_FIXTURES=1 cargo test -p engram_core frontmatter_emit`, then review the diff). The Rust test fails when the file is stale; `test/engram/native/frontmatter_canonical_test.exs` asserts the backend against it; the web app runs the same Rust as wasm (`fm_emit` in `native/engram_wasm`, `frontmatterEmitter()` in `frontend/src/lib/engram-core.ts`) and asserts the file in `frontmatter-canonical.test.ts`; the plugin (WASM) must assert the same file.
- After changing the emitter, rebuild the committed web module (`native/engram_wasm/build.sh`, or take the `engram-core-wasm` artifact from the failed CI `native-cross` job).

## The form
- Each key once, at its FIRST position in the order (the CRDT order array can hold a key twice after concurrent lifts).
- A degraded key's raw span is copied verbatim and wins over a value.
- Everything else is Ymlr 5.1's render: dash lists indented two spaces (what Obsidian's Properties editor writes), quoting only where YAML needs it, Erlang float format, LF between lines, one trailing newline. A CR is always escaped, so the block never holds one.
- Where Ymlr followed the BEAM rather than a rule, the canonical form chooses: object keys always in bytewise order (Ymlr used hash order past 32 keys), JSON deeper than 64 levels is written as a plain string, and a map key with a line break is double-quoted YAML (Ymlr wrote `inspect/1` of it).
- Text Ymlr's rules leave unquoted is quoted when a YAML reader might not give the same text back (#3140, #3165): numbers YAML knows and Elixir does not (`.5`, `5.`, `1e400`), `.NaN`, a tab where a space has meaning (`-<tab>x`, `a:<tab>x`, `a<tab>#x`), a leading `:,` `:[` `:]` `:}`, a leading byte order mark, and a key like `--- x`. The rule is `plain_reads_back` in `frontmatter_emit.rs`.
- Multi-line text is a literal block only when that reads back (`literal_reads_back`); text whose first non-empty line starts with a space, or that holds a CR or another control char, is double-quoted. Not `|2`: the `yaml` npm package misreads it when the last line is only spaces.
- Half an emoji (an unpaired surrogate, which a JS string can hold) becomes U+FFFD in the shared JSON decoder, as when a JS client writes it as UTF-8. Before, the note got the value's raw JSON.
- Notes with Windows line endings do not reach the CR rule: ingest converts the note to LF, and readers fold a CRLF inside a block. Only an escaped `\r` in a quoted value, or a value set by a client, holds one.
- `frontmatter_round_trip_test.exs` writes and reads back every short text over the characters YAML gives a meaning to, plus generated ones. When it fails, fix the rule, not the one text.

## Why byte-identical to Ymlr
`content_hash` is taken over the projected text. Any byte the new emit changes moves the hash of every note it touches and gives each one an indexing pass, and the clients (plugin `yaml`, web `yaml`) disagree with the server until they switch. The oracle test diffs generated keys and values (floats over every magnitude included) against Ymlr; anything outside the choices above is a bug.

## Repeated keys in a block
Repeated top-level keys keep the FIRST value and position: YamlElixir (yamerl) does this, and the Rust fast-path parser (`engram_native/src/yaml.rs`) now does too. Before #3036 the fast path returned None for them, so `chunker.rs` `props()` read no values and a properties-only note with duplicated keys was embedded on its head alone.

## Reading a block: keys, order and values from ONE parse
A key missing from `frontmatter_order` is never written back, so a second reading of the key lines is data loss. Until 2026-12-21 the server, the plugin and the web app each took the order from the regex `^([^\s:][^:]*):`, which skipped `"yes": 1`, `'2024': x`, `a : 1`, indented and flow blocks. Our own emit quotes `yes`, `2024` or `a: b`, so a note lost such a key on its second save, with no quoting by the user.
- Fast path `yaml.rs` returns keys and values together (quoted keys included). Fallback `Frontmatter.parse_yaml/1` reads yamerl's nodes, which keep order and position; YamlElixir's maps do not.
- A number or boolean key is a property named by its source spelling (`1.50`). A null, list or map key, `1` beside `"1"`, or a second YAML document (`...`) keeps the whole block as text. So do two shapes yamerl misreads: `date:2024` above `b: 1` (it joins them into one key, at any depth, also across a blank line) and an alias of a flow collection (`a: &x [p, q]`, `b: *x` reads `b` as `p`).
- A stored value with no place in the order is a lost property's last copy: a save that lacks it keeps it (`CrdtBridge.apply_frontmatter`). A key IN the order and missing from the text is a real delete. Compaction rebuilds from text, so it still drops these.

## Cost of a format-only change
A pass over a note whose text changed only in frontmatter format sends nothing to Voyage: body chunk fingerprints exclude byte offsets, and the raw frontmatter chunk is keyword-only (BM25, computed locally). The properties-only dense chunk reads parsed values, so it is unchanged too. Pinned by "a frontmatter format-only change" in `test/engram/indexing_chunk_reuse_test.exs`.

## Reading the block back in the web app
The raw editor parses the text it was shown, and a YAML reader does not always get the stored value back: the text `.5` is written plain and reads as a number, and a plain JS number would lose the digits of a long integer or turn `1.0` into `1` (hence `intAsBigInt`). So `applyParsedFrontmatter` compares against the text the edit started from and writes only the keys that differ. Key order comes from the YAML document, never from a `^key:` line regex, which skips the quoted keys this serializer writes.

## Not yet
- The plugin still renders with the `yaml` npm package until it switches to the WASM build (#3036 PR B).
- Stored `content_ct` written under older rules (keys written twice in August 2026, verbatim flow lists) is rewritten by the off-peak normalization pass, #3065, gated on the plugin release.

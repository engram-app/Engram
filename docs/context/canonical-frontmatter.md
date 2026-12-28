# The canonical frontmatter block: one Rust serializer

_Last verified: 2026-12-28 (#1932, web edits of a degraded key)_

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

## A number typed another way is text (#3392)
A plain number whose characters we would not write back (`01234`, `1.10`, `+5`, `1e3`, `.5`, `1000.0`) is read as text, its source, at any depth, and is then written quoted (`'01234'`). For a postcode, a phone number or a version the characters are the value. Decided by Todd 2026-12-27: kept as typed, although a number filter then skips it (`4.50` is text, `4.5` is a number).
- The rule is one comparison, "the source is what the emitter writes for this value", in each reader: `yaml.rs` (integers; floats go to yamerl), `Frontmatter.term/2`, and `keepNumbersAsTyped` in the web app's `frontmatter-codec.ts` (it asks the wasm emitter, so there is no second float printer). A nested map where `01` and `"01"` would share a name is kept as source, never merged. One list of cases is in the tests of each.
- The quotes make the note safe for a client that does not have the rule yet.
- State written before this can hold 1.1 for a stored `1.10`. `Frontmatter.parse_by_value/1` reads that way, so the drift audit still calls such a note `frontmatter_lost_number_text`.

## Cost of a format-only change
A pass over a note whose text changed only in frontmatter format sends nothing to Voyage: body chunk fingerprints exclude byte offsets, and the raw frontmatter chunk is keyword-only (BM25, computed locally). The properties-only dense chunk reads parsed values, so it is unchanged too. Pinned by "a frontmatter format-only change" in `test/engram/indexing_chunk_reuse_test.exs`.

## Reading the block back in the web app
The raw editor parses the text it was shown, and a YAML reader does not always get the stored value back: the text `.5` is written plain and reads as a number, and a plain JS number would lose the digits of a long integer or turn `1.0` into `1` (hence `intAsBigInt`). So `applyParsedFrontmatter` compares against the text the edit started from and writes only the keys that differ. Key order comes from the YAML document, never from a `^key:` line regex, which skips the quoted keys this serializer writes.

## Editing a degraded key in the web app (#1932)
The span wins over a value in every reader, so a value written beside a span is shown in the properties widget and never reaches the text. `putValue` and `dropValue` in `frontmatter-doc.ts` are the only writers: they clear the span in the same transaction. A type change of a key that holds only a span leaves the span alone (nothing was typed, and an empty value would wipe it).
- A rename of such a key rewrites the name inside the span and copies every other byte (`respellSpan`). The shared emitter spells the name, so `on` or `2024` is quoted; while `engram_core.wasm` is not loaded every name is double-quoted. When the span is not readable YAML, or does not hold exactly that one property, the rename is refused with "invalid YAML" and nothing changes.
- A new span written by another device at the same time survives the clear and wins everywhere; the value stays in the doc, hidden, until the next edit of that key.
- Undo brings a cleared span back, so `dropStaleSpans` (`undo.ts`) drops it again when another device has written the value since, or the key has left the order.
- A span holds the comment lines below its property too, so clearing it removes them.
- A web page loaded before this fix still leaves the span. The next edit of the key from a current page clears it.

## Not yet
- The plugin still renders with the `yaml` npm package until it switches to the WASM build (#3036 PR B).
- Stored `content_ct` written under older rules (keys written twice in August 2026, verbatim flow lists) is rewritten by the off-peak normalization pass, #3065, gated on the plugin release.

## The normalization pass (#3065)
- `Engram.Workers.NormalizeFrontmatter`, a cursor chain (100 notes a page, next page 30 s later) that runs only inside the 10:00-11:15 UTC window. Flag `frontmatter_normalize` (flags-only, default OFF). Start it with `NormalizeFrontmatter.start(user_id: ...)` over rpc. Keep it off until the plugin renders with this serializer (Trap 0b).
- It writes only notes classified `:frontmatter_format_only` (`BodyDrift.derive_classify/4`), through `CrdtCheckpoint.checkpoint_pruning/5` with `format_only: {stored_hash, canonical_hash}`. That is a normal content write (version, seq, fanout, announce) with no NoteCommitted job, and it moves `embed_hash`/`dense_indexed_hash` forward where they were current. So the cost is 0 embeds.
- The text it replaces goes into version history first (`DriftedBody`, one row per note); if that copy fails, the note is not written.
- It leaves alone every note whose stored text holds something the canonical one lacks (`:frontmatter_lost_*`, `:frontmatter_quotes_only`): a comment, a second value of a repeated key, `1.10`, an unquoted `.5`.
- `updated_at` stays, so a rewritten note does not lead the recent lists.
- One chain at a time (`Engram.Jobs` policy), on `crdt_backfill` (one slot a node, shared with every other backfill): a hop gives the slot up after 20 s or when the flag goes off, and the next goes on from its last note. At most about 15,000 notes a day (75 min, 100 per 30 s).
- It skips notes being edited: a tail, a live room, `updated_at` after `EmbedNoteDense.quiet_before/1`, or `embed_hash != content_hash`. A skipped note gets another chance on a later run.

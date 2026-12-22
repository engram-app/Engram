# Context Doc: kwsearch gen-2 on-disk layout (schema v5)

_Last verified: 2026-12-22 (index shrink, before any prod gen 2)_

## What This Is

Gen 2 of the kwsearch index (`native/kwsearch`, `schema_for(2)`, `SCHEMA_VERSION` 5) is laid out for the machine, not for a human reading terms: it has to fit the page cache of a t4g.micro (1 GiB RAM, about 640 MB free for cache) with word pairs on. Gen 1 keeps its frozen layout byte for byte (`gen_1_segment_bytes_are_golden`). `F::layout` (`Layout::Hex` or `Layout::Packed`) is read from the schema on disk, so every code path asks the shard, never the generation number.

## Where the bytes go

Measured on the English eval corpus (10,671 chunks), the old gen 2 layout: word pairs (`tp`) were about two thirds of the index (term dictionary 36%, postings 31%), body terms (`t`, `tm`) about a quarter, everything else (ids, fast fields, fieldnorms, doc store) under 10%. Pairs make most terms unique (346k distinct pair terms against 38k body terms), so per-term cost dominates. Full numbers: workspace `reports/2026-12-20-kwsearch-gen2-shrink.md`.

## Layout::Packed (gen 2)

- **Terms**: `packed_term(user, dim)`: the user id's 16 bytes then the dim big-endian, in base32 (`b32`), 32 ASCII bytes (hex was 40). Base32 keeps byte order, so one user's terms stay one contiguous range. A text field needs UTF-8 terms to keep term counts (a bytes field indexes doc ids only). Do not pack tighter: 7-bit terms made the pair dictionary 28% bigger than hex, because Tantivy's FST stores common ASCII bytes cheaper.
- **Ids**: `point`, `note`, `user`, marker and stats ids are base32 text; `vault` and `unote` are raw bytes. None has fieldnorms.
- **Fieldnorms** only on the scored fields (`t`, `tm`, `tp`): a fieldnorm costs one byte per doc of the segment for every field that has one.
- **Vault**: the `vault` bytes field is also a dictionary-encoded fast column (a few bits a doc); `vh`/`vl` (two u64s) are gone. `Vaults` resolves a search's vaults to dictionary ordinals once per segment.
- **Pairs (`tp`)**: term counts stay (`WithFreqs`). Doc ids only cut the pair postings 37% but lost exact-phrase queries 1.1% held out.
- **Pair buckets**: a pair is stored and searched under the low 22 bits of its 32-bit id (`pair_bucket`, `PAIR_HASH_BITS`). This is the biggest saving in the layout (13 to 15% of the index): most pairs occur once, so the term dictionary was a third of the index. Fewer bits save more but lose ranking: at 20 the German set fell below level, at 18 exact phrases did. Collisions can only add a stray boost: `BodyMatch` drops a doc that matches a pair bucket and none of the query's words, checked only for docs about to enter the top list.
- **`crc`**: the low 32 bits of the column's FNV (`F::crc_of`); it only tells a re-key from a replay.
- **Doc store**: LZ4 (`settings_for`); no field is stored, so it holds only per-doc offsets.
- **Field names** stay readable: Tantivy keeps them once in `meta.json`, never per doc or per term, so shorter names save nothing.

## Junk pairs (app side, `engram_native`)

`tokenizer::pair_kept` drops a pair whose two words are both English stopwords (`native/engram_native/src/stopwords_en.txt`, the list `Engram.KeywordIndex.Stopwords` also reads) or where either word is over `PAIR_WORD_MAX_CHARS` (24). Documents (`count_terms`) and queries (`phrase_pairs`, so `query_pairs`) apply it alike. Number pairs stay: dropping them lost exact-phrase queries (versions, dates) on the held-out set.

## Gotchas

- Any change to gen 2's layout or pair rule bumps `SCHEMA_VERSION`: the node drops the old gen 2 and the reconcile reloads it from Postgres (`index-version-self-heal.md`). Never change gen 1.
- Tests that look for a user id in raw segment bytes (security F1, F5) must look for every form the layout writes (`holds_user` in `shard_tests.rs`). A base32 prefix is not enough: 25 characters hold only 125 of the user id's 128 bits, so two near-equal ids look the same. Decode the term.

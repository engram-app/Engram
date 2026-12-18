//! A note's text read straight off its stored CRDT state: `crdt_text`, the
//! decode half of "store the note body once" (SQL phase 2 workstream B,
//! `docs/superpowers/specs/2026-12-12-sql-phase2-db-cleanup-perf-design.md`).
//!
//! One call per note: the snapshot (`note_bodies.crdt_ct`, may be absent)
//! and the `crdt_update_log` tail go in, in the order `Notes.current_text/3`
//! applies them, and the text comes out, with no `Yex.Doc` resource and no
//! per-key round trips. What comes out, for a `:text` doc
//! (`CrdtBridge.project_doc/1`):
//!
//! * [`Derived::Text`]: the whole projected text, for a doc with no
//!   frontmatter order (`Frontmatter.project([], _, body, _)` is the body).
//! * [`Derived::Parts`]: the body plus the order, values and raw spans
//!   `Frontmatter.project/4` takes. The YAML emit stays in Elixir: a Rust
//!   port of `Ymlr` was byte-identical on 200k pairs but only 2-3x faster and
//!   was not shipped (native-nifs.md, #1877), and any drift there moves
//!   `content_hash` (a paid re-embed).
//! * [`Derived::Fallback`]: the doc decoded but holds a value whose Elixir
//!   term only Yex defines (a frontmatter value or order entry that is not a
//!   string, a nested shared type). The caller projects through Yex as today.
//!
//! The values map and order array hold strings in every doc the server or
//! the plugin writes (`Frontmatter.encode_values/1`), so Fallback is the
//! hostile-peer case, not a hot path. Canvas docs are not decoded here yet:
//! `CanvasCodec.project/1` is JSON with Jason's number formatting.
//!
//! Every input is walked by [`yjs_bounds::update_ok`] before any of it
//! reaches yrs: the tail rows are client bytes, and yrs sizes buffers from
//! wire counts (an abort no `catch_unwind` stops). Errors carry no input.
use std::collections::HashMap;

use yrs::updates::decoder::Decode;
use yrs::{Any, Array, Doc, GetString, Map, Out, ReadTxn, Transact, Update};

use crate::yjs_bounds;

/// `CrdtBridge`'s root names (`@text_name`, `@order_name`,
/// `@frontmatter_name`, `@raw_frontmatter_name`).
pub const TEXT: &str = "content";
pub const ORDER: &str = "frontmatter_order";
pub const FRONTMATTER: &str = "frontmatter";
pub const FRONTMATTER_RAW: &str = "frontmatter_raw";

#[derive(Debug, PartialEq)]
pub enum Derived {
    Text(String),
    Parts {
        body: String,
        order: Vec<String>,
        values: HashMap<String, String>,
        raws: HashMap<String, String>,
    },
    Fallback,
}

/// Why no doc was built. `Unsafe`: an input failed the bounds walk.
/// `Undecodable`: it walked but yrs refused it (both would make
/// `Yex.apply_update/2` return an error or worse).
#[derive(Debug, PartialEq)]
pub enum Refused {
    Unsafe,
    Undecodable,
}

/// The derived text, how many client ids the doc holds (the drift audit
/// buckets decode time by it: bloated multi-client states decode slowest)
/// and how many tail rows were skipped because they failed the bounds walk,
/// did not decode or did not apply. The caller warns on a skip, as
/// `CrdtPersistence.apply_tail_rows/4` does, so a corrupt row stays visible.
#[derive(Debug, PartialEq)]
pub struct Decoded {
    pub derived: Derived,
    pub clients: usize,
    pub skipped: usize,
}

/// Decode `state` (if any) then each of `tail`, in order, into one doc and
/// read its text. No input at all is the empty doc, as in
/// `CrdtBridge.doc_from_state(nil)`.
///
/// A state that fails is refused (`CrdtBridge.doc_from_state/1` errors). A
/// tail row that fails the bounds walk or does not decode or apply is
/// skipped and the rest still apply, as today's read does
/// (`CrdtPersistence.apply_tail_rows/4` logs it and leaves it in the tail
/// for a later replay): refusing the whole note there would make one bad
/// row hide a body every reader serves today.
pub fn derive(state: Option<&[u8]>, tail: &[&[u8]]) -> Result<Decoded, Refused> {
    let doc = Doc::new();
    let mut skipped = 0;
    {
        let mut txn = doc.transact_mut();
        if let Some(bytes) = state {
            if !yjs_bounds::update_ok(bytes) {
                return Err(Refused::Unsafe);
            }
            let update = Update::decode_v1(bytes).map_err(|_| Refused::Undecodable)?;
            txn.apply_update(update).map_err(|_| Refused::Undecodable)?;
        }
        for bytes in tail {
            if !yjs_bounds::update_ok(bytes) {
                skipped += 1;
                continue;
            }
            // An apply error leaves the row out, as `Yex.apply_update/2`
            // returning an error does in `apply_tail_rows/4`.
            let applied = Update::decode_v1(bytes)
                .ok()
                .map(|update| txn.apply_update(update).is_ok());
            if applied != Some(true) {
                skipped += 1;
            }
        }
    }

    // Root refs after the apply, as Yex takes them (`Yex.Doc.get_text/2`
    // on a loaded doc); a root's items are integrated whatever its type.
    let text = doc.get_or_insert_text(TEXT);
    let order = doc.get_or_insert_array(ORDER);
    let values = doc.get_or_insert_map(FRONTMATTER);
    let raws = doc.get_or_insert_map(FRONTMATTER_RAW);

    let txn = doc.transact();
    let clients = txn.state_vector().len();
    let body = text.get_string(&txn);

    let derived = if order.len(&txn) == 0 {
        Derived::Text(body)
    } else {
        match (
            strings(order.iter(&txn)),
            string_map(values.iter(&txn)),
            string_map(raws.iter(&txn)),
        ) {
            (Some(order), Some(values), Some(raws)) => Derived::Parts {
                body,
                order,
                values,
                raws,
            },
            _ => Derived::Fallback,
        }
    };
    Ok(Decoded {
        derived,
        clients,
        skipped,
    })
}

fn string(out: Out) -> Option<String> {
    match out {
        Out::Any(Any::String(s)) => Some(s.to_string()),
        _ => None,
    }
}

fn strings(items: impl Iterator<Item = Out>) -> Option<Vec<String>> {
    items.map(string).collect()
}

fn string_map<'a>(
    entries: impl Iterator<Item = (&'a str, Out)>,
) -> Option<HashMap<String, String>> {
    entries
        .map(|(k, v)| string(v).map(|v| (k.to_string(), v)))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use yrs::{ArrayPrelim, ClientID, OffsetKind, Options, StateVector, Text};

    /// A doc counting offsets in UTF-16 units, as Yex (`CrdtBridge`) and the
    /// JS clients do; yrs's default counts bytes.
    fn utf16_doc(client: u64) -> Doc {
        let mut options = Options::with_client_id(ClientID::new(client));
        options.offset_kind = OffsetKind::Utf16;
        Doc::with_options(options)
    }

    /// xorshift64*: deterministic edits without a rand dependency.
    struct Rng(u64);

    impl Rng {
        fn next(&mut self) -> u64 {
            self.0 ^= self.0 >> 12;
            self.0 ^= self.0 << 25;
            self.0 ^= self.0 >> 27;
            self.0.wrapping_mul(0x2545_F491_4F6C_DD1D)
        }

        fn below(&mut self, n: u64) -> u64 {
            if n == 0 {
                0
            } else {
                self.next() % n
            }
        }
    }

    fn state(doc: &Doc) -> Vec<u8> {
        doc.transact()
            .encode_state_as_update_v1(&StateVector::default())
    }

    fn typed(client: u64, text: &str, piece: usize) -> Doc {
        let doc = utf16_doc(client);
        let t = doc.get_or_insert_text(TEXT);
        let mut at = 0u32;
        let chars: Vec<char> = text.chars().collect();
        for c in chars.chunks(piece.max(1)) {
            let s: String = c.iter().collect();
            t.insert(&mut doc.transact_mut(), at, &s);
            at += s.encode_utf16().count() as u32;
        }
        doc
    }

    fn text_of(bytes: &[u8]) -> String {
        match derive(Some(bytes), &[]).unwrap().derived {
            Derived::Text(s) => s,
            other => panic!("expected Text, got {other:?}"),
        }
    }

    #[test]
    fn empty_doc_and_no_input_are_empty_text() {
        let doc = Doc::new();
        assert_eq!(text_of(&state(&doc)), "");
        let none = derive(None, &[]).unwrap();
        assert_eq!(none.derived, Derived::Text(String::new()));
        assert_eq!(none.clients, 0);
    }

    #[test]
    fn unicode_round_trips_byte_exact() {
        let s = "héllo wörld\n日本語のノート\n👩‍👩‍👧 emoji zwj 🇺🇸 flags\r\nCRLF kept\u{0}nul \u{FEFF}bom \u{200D}";
        assert_eq!(text_of(&state(&typed(7, s, 3))), s);
    }

    #[test]
    fn tombstone_heavy_doc_reads_its_live_text() {
        let doc = typed(1, &"abcdefghij".repeat(200), 5);
        let t = doc.get_or_insert_text(TEXT);
        let mut rng = Rng(0x9E37_79B9_7F4A_7C15);
        for i in 0..2_000 {
            let mut txn = doc.transact_mut();
            let len = t.len(&txn);
            if i % 2 == 0 && len > 10 {
                let at = rng.below(len as u64 - 5) as u32;
                t.remove_range(&mut txn, at, 1 + rng.below(4) as u32);
            } else {
                let at = rng.below(len as u64 + 1) as u32;
                t.insert(&mut txn, at, "xyz");
            }
        }
        let want = t.get_string(&doc.transact());
        assert_eq!(text_of(&state(&doc)), want);
    }

    #[test]
    fn tail_updates_apply_after_the_state_in_order() {
        let doc = typed(1, "base text", 4);
        let snapshot = state(&doc);
        let t = doc.get_or_insert_text(TEXT);
        let mut tail = Vec::new();
        for (at, s) in [(4u32, " one"), (0, "zero "), (9, "!")] {
            let sv = doc.transact().state_vector();
            t.insert(&mut doc.transact_mut(), at, s);
            tail.push(doc.transact().encode_state_as_update_v1(&sv));
        }
        let rows: Vec<&[u8]> = tail.iter().map(Vec::as_slice).collect();
        let got = derive(Some(&snapshot), &rows).unwrap();
        assert_eq!(got.derived, Derived::Text(t.get_string(&doc.transact())));
        // A note whose snapshot is NULL and whose body lives in the tail
        // (genesis insert, #1339).
        let full = state(&doc);
        let got = derive(None, &[full.as_slice()]).unwrap();
        assert_eq!(got.derived, Derived::Text(t.get_string(&doc.transact())));
    }

    #[test]
    fn frontmatter_comes_back_as_parts() {
        let doc = typed(3, "body\n", 8);
        {
            let order = doc.get_or_insert_array(ORDER);
            let fm = doc.get_or_insert_map(FRONTMATTER);
            let raw = doc.get_or_insert_map(FRONTMATTER_RAW);
            let mut txn = doc.transact_mut();
            order.push_back(&mut txn, "title");
            order.push_back(&mut txn, "bad");
            order.push_back(&mut txn, "title");
            fm.insert(&mut txn, "title", "\"Hi\"");
            raw.insert(&mut txn, "bad", "bad: [unclosed\n");
        }
        let got = derive(Some(&state(&doc)), &[]).unwrap();
        assert_eq!(got.clients, 1);
        let Derived::Parts {
            body,
            order,
            values,
            raws,
        } = got.derived
        else {
            panic!("expected Parts");
        };
        assert_eq!(body, "body\n");
        // Raw order, duplicates kept: `Frontmatter.emit/3` dedupes.
        assert_eq!(order, ["title", "bad", "title"]);
        assert_eq!(values["title"], "\"Hi\"");
        assert_eq!(raws["bad"], "bad: [unclosed\n");
    }

    #[test]
    fn values_without_order_are_ignored_like_project() {
        let doc = typed(3, "only body", 8);
        {
            let fm = doc.get_or_insert_map(FRONTMATTER);
            fm.insert(&mut doc.transact_mut(), "stray", 42i64);
        }
        assert_eq!(text_of(&state(&doc)), "only body");
    }

    #[test]
    fn non_string_values_fall_back_to_yex() {
        let doc = typed(3, "b", 8);
        {
            let order = doc.get_or_insert_array(ORDER);
            let fm = doc.get_or_insert_map(FRONTMATTER);
            let mut txn = doc.transact_mut();
            order.push_back(&mut txn, "n");
            fm.insert(&mut txn, "n", 1.5f64);
        }
        assert_eq!(
            derive(Some(&state(&doc)), &[]).unwrap().derived,
            Derived::Fallback
        );

        let doc = typed(3, "b", 8);
        {
            let order = doc.get_or_insert_array(ORDER);
            order.push_back(&mut doc.transact_mut(), ArrayPrelim::default());
        }
        assert_eq!(
            derive(Some(&state(&doc)), &[]).unwrap().derived,
            Derived::Fallback
        );
    }

    #[test]
    fn crafted_and_garbage_bytes_are_refused_before_yrs() {
        // A struct count no input could back: yrs would size a buffer from it.
        assert_eq!(
            derive(Some(&[0xFF, 0xFF, 0xFF, 0xFF, 0x0F]), &[]),
            Err(Refused::Unsafe)
        );
        assert_eq!(derive(Some(&[]), &[]), Err(Refused::Unsafe));
    }

    /// A bad tail row is skipped and the rows after it still apply, as
    /// `CrdtPersistence.apply_tail_rows/4` does today.
    #[test]
    fn a_bad_tail_row_is_skipped_like_apply_tail_rows() {
        let doc = typed(1, "base", 4);
        let snapshot = state(&doc);
        let sv = doc.transact().state_vector();
        let t = doc.get_or_insert_text(TEXT);
        t.insert(&mut doc.transact_mut(), 4, " more");
        let row = doc.transact().encode_state_as_update_v1(&sv);
        let crafted: &[u8] = &[0xFF, 0xFF, 0xFF, 0xFF, 0x0F];
        let got = derive(Some(&snapshot), &[&[0x01], crafted, row.as_slice()]).unwrap();
        assert_eq!(got.derived, Derived::Text("base more".to_string()));
        assert_eq!(
            got.skipped, 2,
            "the two bad rows are counted, the good one is not"
        );
    }

    #[test]
    fn concurrent_clients_merge_like_yjs() {
        let a = typed(1, "shared line\n", 4);
        let b = utf16_doc(2);
        b.transact_mut()
            .apply_update(Update::decode_v1(&state(&a)).unwrap())
            .unwrap();
        a.get_or_insert_text(TEXT)
            .insert(&mut a.transact_mut(), 0, "A: ");
        b.get_or_insert_text(TEXT)
            .insert(&mut b.transact_mut(), 12, "B tail\n");
        let (sa, sb) = (state(&a), state(&b));
        a.transact_mut()
            .apply_update(Update::decode_v1(&sb).unwrap())
            .unwrap();
        let got = derive(Some(&sa), &[sb.as_slice()]).unwrap();
        assert_eq!(got.clients, 2);
        assert_eq!(
            got.derived,
            Derived::Text(a.get_or_insert_text(TEXT).get_string(&a.transact()))
        );
    }

    /// Decode cost per size bucket of the B0 gate (spec section 3), against
    /// today's read of the same text (`content_ct`: AES-GCM open + zstd).
    /// "after" opens the state envelope and derives; "added" is after minus
    /// today at the same percentile. Peak is the native peak of one derive.
    /// CI's Rust step prints it; it asserts nothing about time.
    #[test]
    #[ignore = "bench"]
    fn crdt_text_bench() {
        use engram_core::envelope::{self, Mode, Opened};
        use std::time::{Duration, Instant};

        let key = [7u8; 32];
        let aad = b"note_bodies\0content_ct\0................";
        let seal = |plain: &[u8]| {
            envelope::seal(plain, &key, aad, Mode::Auto, [1; 12], |n| {
                Some(vec![0u8; n])
            })
            .unwrap()
        };
        let open = |(ct, nonce): &(Vec<u8>, Vec<u8>)| -> Vec<u8> {
            match envelope::open(ct, nonce, &key, aad, usize::MAX, |n| Some(vec![0u8; n])).unwrap()
            {
                Opened::InPlace(mut b, skip) => {
                    b.drain(..skip);
                    b
                }
                Opened::Inflated(v) => v,
                Opened::OverBudget => unreachable!(),
            }
        };
        let pct = |v: &mut Vec<Duration>, p: f64| {
            v.sort();
            v[((v.len() - 1) as f64 * p).round() as usize]
        };
        let prose = "The quick brown fox jumps over the lazy dog; Ünïcödé 日本語 ok.\n";

        println!("crdt_text bench: bucket, shape, text KB, state/text, today p50/p99, after p50/p99, added p99, peak MB");
        for (bucket, bytes, runs) in [
            ("<4KB", 2_000usize, 400),
            ("4-64KB", 32_000, 200),
            ("64KB-1MB", 512_000, 30),
            ("1-10MB", 4_000_000, 6),
        ] {
            let text: String = prose
                .repeat(bytes / prose.len() + 1)
                .chars()
                .take(bytes)
                .collect();
            // typed: one client, 32-char inserts (a paste then typing).
            // edited: plus 3 more clients and an edit per 400 chars, half
            // of them deletes (tombstones), as a note several devices touched.
            let typed_doc = typed(1, &text, 32);
            let edited_doc = typed(1, &text, 32);
            let mut rng = Rng(bytes as u64 | 1);
            let peers: Vec<Doc> = (2..5).map(utf16_doc).collect();
            let sync = |from: &Doc, to: &Doc| {
                let sv = to.transact().state_vector();
                let delta = from.transact().encode_state_as_update_v1(&sv);
                to.transact_mut()
                    .apply_update(Update::decode_v1(&delta).unwrap())
                    .unwrap();
            };
            for i in 0..(bytes / 400).max(4) {
                let peer = &peers[i % peers.len()];
                sync(&edited_doc, peer);
                let t = peer.get_or_insert_text(TEXT);
                let len = t.len(&peer.transact()) as u64;
                let at = rng.below(len.saturating_sub(8)) as u32;
                if i % 2 == 0 {
                    t.remove_range(&mut peer.transact_mut(), at, 1 + rng.below(6) as u32);
                } else {
                    t.insert(&mut peer.transact_mut(), at, "edit ");
                }
                sync(peer, &edited_doc);
            }
            for (shape, doc) in [("typed", &typed_doc), ("edited", &edited_doc)] {
                let st = state(doc);
                let live = doc.get_or_insert_text(TEXT).get_string(&doc.transact());
                assert_eq!(
                    derive(Some(&st), &[]).unwrap().derived,
                    Derived::Text(live.clone())
                );
                let derived_len = live.len();
                let content_env = seal(live.as_bytes());
                let state_env = seal(&st);
                let (mut today, mut after) = (Vec::new(), Vec::new());
                let mut peak = 0usize;
                for _ in 0..runs {
                    let t0 = Instant::now();
                    std::hint::black_box(open(&content_env));
                    today.push(t0.elapsed());

                    let t0 = Instant::now();
                    let opened = open(&state_env);
                    let (r, p) = crate::memory::measured(|| derive(Some(&opened), &[]));
                    std::hint::black_box(r.unwrap());
                    after.push(t0.elapsed());
                    peak = peak.max(p);
                }
                let (t50, t99) = (pct(&mut today, 0.5), pct(&mut today, 0.99));
                let (a50, a99) = (pct(&mut after, 0.5), pct(&mut after, 0.99));
                println!(
                    "crdt_text {bucket:>9} {shape:>6} {:>6} KB ratio {:.2} today {t50:>10?}/{t99:>10?} after {a50:>10?}/{a99:>10?} added p99 {:>10?} peak {:.1} MB ({:.1}x state)",
                    derived_len / 1024,
                    st.len() as f64 / derived_len.max(1) as f64,
                    a99.saturating_sub(t99),
                    peak as f64 / 1e6,
                    peak as f64 / st.len().max(1) as f64,
                );
            }
        }
    }
}

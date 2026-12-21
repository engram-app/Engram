//! One Tantivy shard (an index holding the users with `hash(user) % 256`).
//!
//! The commit payload holds the feed cursor the shard has applied up to, its
//! tombstones and the time of its oldest unpurged delete, so a crash between
//! two shard commits replays each shard exactly from where IT stopped.
//!
//! Three kinds of doc live in a shard:
//! * chunk docs (`t`, `point`, `note`, `vault`, `user`, `unote`, `ph`/`pl`,
//!   `len`, `crc`);
//! * note markers (`mnote`, ...): a note's highest applied index stamp and
//!   its full point set, needed only while ops for the note can still
//!   arrive out of order (roadmap P2 task 4a, 4g) and for `MARKER_HOLD_S`
//!   after they were applied, so a bulk batch read before the op is
//!   recognised as older (`bulk`);
//! * user stats (`suser`, `sdocs`, `stokens`, `stokens_p`): the user's live chunk count
//!   (docs with at least one term), token total and word-pair total, maintained on apply and read in O(1) at search time
//!   (P2 task 4). The POC scanned them per search: ~166 ms at 193k chunks,
//!   and the cache died on every commit of the shard.

use crate::budget::WriterBudget;
use crate::pool::{Slot, WriterPool};
use crate::row::Row;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::ops::Bound;
use std::path::Path;
use std::sync::atomic::AtomicI64;
use std::sync::atomic::Ordering::Relaxed;
use std::sync::{Arc, Mutex};
use std::time::Instant;
use tantivy::collector::DocSetCollector;
use tantivy::columnar::{BytesColumn, Column};
use tantivy::directory::MmapDirectory;
use tantivy::indexer::{LogMergePolicy, MergePolicy, NoMergePolicy};
use tantivy::postings::SegmentPostings;
use tantivy::query::{
    Bm25StatisticsProvider, BooleanQuery, BoostQuery, ConstScoreQuery, EnableScoring, Occur, Query,
    RangeQuery, TermQuery, TermSetQuery,
};
use tantivy::schema::{
    BytesOptions, Field, IndexRecordOption, NumericOptions, Schema, TextFieldIndexing, TextOptions,
    FAST, INDEXED, STRING,
};
use tantivy::tokenizer::{PreTokenizedString, Token};
use tantivy::{
    BitSet, DocId, Index, IndexReader, IndexWriter, ReloadPolicy, Score, Searcher, SegmentReader,
    TantivyDocument, Term,
};
use uuid::Uuid;

pub const SHARDS: usize = 256;

/// Version of `schema_for(gen)` for every generation but gen 1. Bump it on any
/// schema change: `feed::Index::open` drops a generation built under another
/// version and starts it as a new epoch, which the reconcile reloads from
/// Postgres. There is no migration path; a new format builds as a new
/// generation beside the served one.
/// 2: `unote` (review I2 on #2717). 3: word pairs (`tp`, `lenp`,
/// `stokens_p`, index vnext; never gen 1, whose schema stays v2).
/// 4: merged body (`tm`). A heading field (`th`) was tried under 4 and
/// removed before any gen 2 was built (quality gate 2026-12-18), so no
/// index under 4 ever held it.
/// 5: machine-shaped layout (`Layout::Packed`): base32 terms and ids, pairs
/// stored by bucket (`PAIR_HASH_BITS`), fieldnorms only on the scored
/// fields, the vault as one dictionary-encoded column, a 32-bit `crc`, an
/// LZ4 doc store. Built before any prod gen 2 (2026-12-22).
pub const SCHEMA_VERSION: u32 = 5;

/// Gen 1's schema version, frozen: gen 1 keeps the format it was built in
/// for as long as it exists. Its version file sits at the top of the data
/// dir, where binaries from before per-generation versions compare it to
/// their own `SCHEMA_VERSION` (2) and wipe every generation on a mismatch,
/// so it must never take a newer generation's number.
pub const GEN1_SCHEMA_VERSION: u32 = 2;

/// The schema version `gen` is built and kept under.
pub fn schema_version(gen: i16) -> u32 {
    if gen == 1 {
        GEN1_SCHEMA_VERSION
    } else {
        version_override().unwrap_or(SCHEMA_VERSION)
    }
}

#[cfg(test)]
fn version_override() -> Option<u32> {
    TEST_SCHEMA_VERSION.with(|v| v.get())
}

#[cfg(not(test))]
fn version_override() -> Option<u32> {
    None
}

#[cfg(test)]
thread_local! {
    /// Test hook: the version new generations get, to stand in for a
    /// format bump without changing `SCHEMA_VERSION`.
    pub static TEST_SCHEMA_VERSION: std::cell::Cell<Option<u32>> =
        const { std::cell::Cell::new(None) };
}

/// Merge a segment once a tenth of its docs are deleted (Tantivy's default
/// is 1.0: a deleted doc's bytes could stay on disk forever, security F1).
pub const DEL_DOCS_RATIO: f32 = 0.1;

/// A bulk batch (backfill, reconcile) read longer ago than this is refused:
/// the per-note markers that order it against live feed ops are only kept
/// this long (roadmap P2 task 5).
pub const BULK_MAX_AGE_S: u64 = 3_600;

/// How long a note marker outlives its apply, past the feed's own bound
/// (the snapshot xmax): the bulk age plus 10 minutes of clock skew between
/// the app and this node. A bulk batch is accepted only while every note
/// op applied after its read still has its marker here.
pub const MARKER_HOLD_S: u64 = BULK_MAX_AGE_S + 600;

/// Heap one queued token takes in a built doc (a `Token`: 56 B, plus its
/// 40-char text). Tantivy queues up to 10,000 built docs for its indexing
/// thread outside the writer's heap budget: ~30 KiB each for a 150-term
/// chunk, so ~300 MiB when a feed round or a bulk batch runs ahead of the
/// thread (FastRaid bigtenant, #2927). `queue_full` bounds it.
pub const QUEUED_BYTES_PER_TOKEN: usize = 104;

/// Re-keyed upserts (same point, other terms: a DEK rotation or a tokenizer
/// change) purge the shard once none has arrived for this long (F5).
pub const REKEY_SETTLE_S: u64 = 600;

/// FNV-1a 64. Shard placement must never change across Rust releases
/// (std's DefaultHasher may).
pub fn fnv(bytes: &[u8]) -> u64 {
    bytes.iter().fold(0xcbf2_9ce4_8422_2325u64, |h, b| {
        (h ^ *b as u64).wrapping_mul(0x0100_0000_01b3)
    })
}

/// A point's share of the reconcile checksum: its id's two 64-bit halves
/// XORed. A note's digest is the wrapping sum over its live docs, a user's
/// the same over all of theirs (order-independent; the app computes the
/// same sum over its chunk rows, `Engram.KeywordStore.Tantivy.Digest`).
pub fn point_digest(p: &Uuid) -> u64 {
    let (hi, lo) = p.as_u64_pair();
    hi ^ lo
}

pub fn shard_of(user: &Uuid) -> usize {
    (fnv(user.as_bytes()) % SHARDS as u64) as usize
}

/// A term token is the user's id + the HMAC dim. HMAC dims are only 32 bits,
/// so in a shard holding thousands of users two users DO share dims; the
/// prefix keeps posting lists and document frequencies per user (task 4c).
/// This is the hex form (`Layout::Hex`, gen 1): 40 bytes per term.
pub fn tok(user: &Uuid, term: u32) -> String {
    format!("{}{:08x}", user.simple(), term)
}

/// Base32 digits in ASCII order (RFC 4648's extended hex alphabet, lower
/// case), so encoded keys of one length sort as their bytes do.
const B32: &[u8; 32] = b"0123456789abcdefghijklmnopqrstuv";

/// `raw` in base32 (`B32`), most significant bits first, no padding.
///
/// Every key of `Layout::Packed` is spelled this way. Measured against hex,
/// raw bytes and 6- and 7-bit packings on the gen-2 English set (2026-12-20,
/// harness `enc_bench`): a 20-byte term costs about the same in every form
/// (the term dictionary's bytes are mostly per-term postings metadata, not
/// key bytes), but the FST stores the common ASCII bytes of hex and base32
/// cheaper than raw or 7-bit bytes (7-bit terms cost 28% more, raw 16-byte
/// ids 3% more than hex), and base32 is 16% under hex on random ids.
pub fn b32(raw: &[u8]) -> String {
    let (mut acc, mut bits) = (0u32, 0u32);
    let mut out = String::with_capacity((raw.len() * 8).div_ceil(5));
    for &b in raw {
        acc = (acc << 8) | u32::from(b);
        bits += 8;
        while bits >= 5 {
            bits -= 5;
            out.push(char::from(B32[((acc >> bits) & 31) as usize]));
        }
        acc &= (1 << bits) - 1;
    }
    if bits > 0 {
        out.push(char::from(B32[((acc << (5 - bits)) & 31) as usize]));
    }
    out
}

/// The same token in `Layout::Packed` (gen 2 from schema v5): the user id's
/// 16 bytes then the dim big-endian, in base32: 32 bytes, not 40. Order is
/// kept, so a user's terms stay one contiguous range of the dictionary.
pub fn packed_term(user: &Uuid, term: u32) -> String {
    let mut raw = [0u8; 20];
    raw[..16].copy_from_slice(user.as_bytes());
    raw[16..].copy_from_slice(&term.to_be_bytes());
    b32(&raw)
}

/// How many bits of a pair's 32-bit id the index keeps. Pairs are most of
/// gen 2's terms and most occur once, so what each costs in the term
/// dictionary decides the index size: fewer bits make the keys denser and
/// put a rare pair in with another. A collision can add a stray boost to a
/// doc that holds a query word, never bring in one that holds none
/// (`BodyMatch`).
///
/// 22, measured 2026-12-22 against all 32 bits: 13 to 15% off the index and
/// every held-out set level. Fewer bits save more but lose: at 20 German
/// fell below level (0 up, 4 down of 153), at 18 exact phrases did (0 up, 4
/// down of 177). Changing it changes the format: bump `SCHEMA_VERSION`.
pub const PAIR_HASH_BITS: u32 = 22;

/// The term id pair `dim` is stored and searched under in `tp`.
pub fn pair_bucket(dim: u32) -> u32 {
    dim & ((1 << PAIR_HASH_BITS) - 1)
}

/// The search's word-pair clauses (index vnext): pair term ids in `tp`,
/// quoted-phrase pairs at `w_quoted`, other adjacent query pairs at
/// `w_adjacent`. A weight of 0 sends no clause. Pairs only add to a doc's
/// score: the exact phrase check stays in the app (`PhraseCheck`).
#[derive(Clone, Copy, Default)]
pub struct Pairs<'a> {
    pub quoted: &'a [u32],
    pub adjacent: &'a [u32],
    pub w_quoted: Score,
    pub w_adjacent: Score,
}

/// Query-time ranking knobs of the body fields. The app owns
/// their values (`Engram.KeywordStore.Tantivy.Ranking`, sent per search),
/// so retuning needs neither a deploy nor a rebuild; kwsearch only bounds
/// them. The default is neutral: today's ranking exactly. `m_body` works on
/// every generation (it only changes a query-time average); `m` needs gen
/// 2's merged field.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Rank {
    /// A merged chunk's (`tm`) length term is `1 - B + B * len / (m * avg)`:
    /// BM25 with the user's average length stretched by `m`.
    pub m: Score,
    /// The same stretch for an unmerged chunk's body (`t`). Not literally a
    /// lower b: see `UserStats::tokens_of`.
    pub m_body: Score,
}

impl Default for Rank {
    fn default() -> Rank {
        Rank {
            m: 1.0,
            m_body: 1.0,
        }
    }
}

impl Rank {
    pub const M: std::ops::RangeInclusive<Score> = 1.0..=4.0;

    pub fn valid(&self) -> bool {
        Rank::M.contains(&self.m) && Rank::M.contains(&self.m_body)
    }
}

/// What a search scores: body term ids (`t`, and `tm` for merged chunks),
/// its word pairs (`tp`), and the knobs.
#[derive(Clone, Copy)]
pub struct SearchTerms<'a> {
    pub terms: &'a [u32],
    pub pairs: Pairs<'a>,
    pub rank: Rank,
}

impl<'a> SearchTerms<'a> {
    /// Body terms alone, no pair clause, neutral ranking.
    pub fn terms(terms: &'a [u32]) -> Self {
        SearchTerms {
            terms,
            pairs: Pairs::default(),
            rank: Rank::default(),
        }
    }

    pub fn with_pairs(self, pairs: Pairs<'a>) -> Self {
        SearchTerms { pairs, ..self }
    }

    pub fn with_rank(self, rank: Rank) -> Self {
        SearchTerms { rank, ..self }
    }
}

impl Pairs<'_> {
    /// (bucket, boost) of every pair clause sent, quoted first, each bucket
    /// once (a pair both quoted and adjacent keeps its quoted weight).
    fn clauses(&self) -> Vec<(u32, Score)> {
        let mut out: Vec<(u32, Score)> = Vec::new();
        for (terms, w) in [
            (self.quoted, self.w_quoted),
            (self.adjacent, self.w_adjacent),
        ] {
            for t in terms.iter().filter(|_| w > 0.0).map(|&t| pair_bucket(t)) {
                if !out.iter().any(|&(x, _)| x == t) {
                    out.push((t, w));
                }
            }
        }
        out
    }
}

pub fn id(u: &Uuid) -> String {
    u.simple().to_string()
}

/// A chunk doc's `unote` term: user bytes then note bytes. Byte order is
/// Uuid order, so one user's notes are one contiguous, note-sorted range of
/// the term dictionary, and no other user's term falls inside it.
pub fn unote(user: &Uuid, note: &Uuid) -> [u8; 32] {
    let mut k = [0u8; 32];
    k[..16].copy_from_slice(user.as_bytes());
    k[16..].copy_from_slice(note.as_bytes());
    k
}

/// How a shard spells its terms and ids on disk, read from its schema.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Layout {
    /// Gen 1 (frozen): hex text terms and ids, fieldnorms on every indexed
    /// field, the vault as two u64 halves.
    Hex,
    /// Gen 2 from schema v5: base32 terms and ids (`b32`), fieldnorms only
    /// on the scored fields, the vault as one dictionary-encoded bytes
    /// column.
    Packed,
}

#[derive(Clone, Copy)]
pub struct F {
    pub layout: Layout,
    pub t: Field,
    /// Word pairs, `lenp` and `stokens_p` (index vnext): only in generations
    /// from `kwfeed::V2_FROM_GEN` on. Gen 1 keeps its schema byte for byte.
    pub tp: Option<Field>,
    pub point: Field,
    pub note: Field,
    pub vault: Field,
    pub user: Field,
    pub unote: Field,
    pub ph: Field,
    pub pl: Field,
    pub len: Field,
    pub lenp: Option<Field>,
    pub crc: Field,
    /// The vault's u64 halves: `Layout::Hex` only (`Packed` reads the
    /// `vault` column, `Vaults`).
    pub vh: Option<Field>,
    pub vl: Option<Field>,
    pub mnote: Field,
    pub muser: Field,
    pub mvault: Field,
    pub stamp: Field,
    pub mhaskeep: Field,
    pub mkeep: Field,
    pub mexp: Field,
    pub mat: Field,
    pub suser: Field,
    pub sdocs: Field,
    pub stokens: Field,
    pub stokens_p: Option<Field>,
    /// Merged chunks' body terms (index vnext, gen 2 on).
    pub tm: Option<Field>,
}

impl F {
    /// The term of id `u` in id field `field`, in this shard's layout
    /// (`Packed` keeps the vault as raw bytes, the column it is read back
    /// from; every other id is base32).
    pub fn id_term(&self, field: Field, u: &Uuid) -> Term {
        match self.layout {
            Layout::Hex => Term::from_field_text(field, &id(u)),
            Layout::Packed if field == self.vault => Term::from_field_bytes(field, u.as_bytes()),
            Layout::Packed => Term::from_field_text(field, &b32(u.as_bytes())),
        }
    }

    /// Adds id `u` to `doc`'s id field `field`, in this shard's layout.
    fn add_id(&self, doc: &mut TantivyDocument, field: Field, u: &Uuid) {
        match self.layout {
            Layout::Hex => doc.add_text(field, id(u)),
            Layout::Packed if field == self.vault => doc.add_bytes(field, u.as_bytes()),
            Layout::Packed => doc.add_text(field, b32(u.as_bytes())),
        }
    }

    /// The token text of `user`'s term id `term` (body or pair field).
    pub fn term_text(&self, user: &Uuid, term: u32) -> String {
        match self.layout {
            Layout::Hex => tok(user, term),
            Layout::Packed => packed_term(user, term),
        }
    }

    /// A chunk doc's `crc`: the FNV-1a of its feed column, 64 bits in
    /// `Layout::Hex`, its low 32 in `Packed` (the column bit-packs to 32
    /// bits a doc). It only tells a re-key (same point, other terms) from a
    /// replay; a 1 in 2^32 miss leaves the old doc's bytes until the next
    /// merge instead of purging them at once (F5).
    pub fn crc_of(&self, column: &[u8]) -> u64 {
        match self.layout {
            Layout::Hex => fnv(column),
            Layout::Packed => fnv(column) & u64::from(u32::MAX),
        }
    }

    /// A Must clause on id `v` in id field `field`.
    fn must(&self, field: Field, v: &Uuid) -> (Occur, Box<dyn Query>) {
        (
            Occur::Must,
            Box::new(TermQuery::new(
                self.id_term(field, v),
                IndexRecordOption::Basic,
            )),
        )
    }

    /// The docs holding any of `ids` in id field `field`.
    fn id_set(&self, field: Field, ids: &[Uuid]) -> Box<dyn Query> {
        Box::new(TermSetQuery::new(
            ids.iter().map(|u| self.id_term(field, u)),
        ))
    }
}

/// One segment's vault column, in its shard's layout.
enum Vaults {
    Halves(Column<u64>, Column<u64>),
    Dict(BytesColumn),
}

/// The vaults a search allows, resolved against one segment's `Vaults`.
enum VaultSet {
    Halves(Vec<(u64, u64)>),
    /// Dictionary ordinals of the allowed vaults this segment holds.
    Ords(Vec<u64>),
}

impl Vaults {
    fn open(seg: &SegmentReader, f: F) -> tantivy::Result<Vaults> {
        let ff = seg.fast_fields();
        Ok(match f.layout {
            Layout::Hex => Vaults::Halves(ff.u64("vh")?, ff.u64("vl")?),
            Layout::Packed => Vaults::Dict(
                ff.bytes("vault")?
                    .ok_or_else(|| tantivy::TantivyError::SchemaError("no vault column".into()))?,
            ),
        })
    }

    /// The vault of chunk doc `doc` (None for a marker or stats doc).
    fn of(&self, doc: DocId) -> tantivy::Result<Option<Uuid>> {
        Ok(match self {
            Vaults::Halves(h, l) => h
                .first(doc)
                .zip(l.first(doc))
                .map(|(h, l)| Uuid::from_u64_pair(h, l)),
            Vaults::Dict(c) => {
                let Some(ord) = c.ords().first(doc) else {
                    return Ok(None);
                };
                let mut b = Vec::with_capacity(16);
                c.ord_to_bytes(ord, &mut b)?;
                Uuid::from_slice(&b).ok()
            }
        })
    }

    fn resolve(&self, vaults: &[Uuid]) -> tantivy::Result<VaultSet> {
        Ok(match self {
            Vaults::Halves(..) => VaultSet::Halves(vaults.iter().map(Uuid::as_u64_pair).collect()),
            Vaults::Dict(c) => {
                let mut ords = Vec::with_capacity(vaults.len());
                for v in vaults {
                    if let Some(o) = c.dictionary().term_ord(v.as_bytes())? {
                        ords.push(o);
                    }
                }
                VaultSet::Ords(ords)
            }
        })
    }

    /// None of the asked vaults is in this segment: no doc of it can pass.
    fn none_in(set: &VaultSet) -> bool {
        match set {
            VaultSet::Halves(v) => v.is_empty(),
            VaultSet::Ords(o) => o.is_empty(),
        }
    }

    /// Is chunk doc `doc` in one of the `set` vaults?
    fn allows(&self, set: &VaultSet, doc: DocId) -> bool {
        match (self, set) {
            (Vaults::Halves(h, l), VaultSet::Halves(v)) => h
                .first(doc)
                .zip(l.first(doc))
                .is_some_and(|p| v.contains(&p)),
            (Vaults::Dict(c), VaultSet::Ords(o)) => {
                c.ords().first(doc).is_some_and(|x| o.contains(&x))
            }
            _ => false,
        }
    }
}

/// The schema generation `gen` is created with. Gen 1's is exactly the
/// schema it was built in (field set and order), so a rollback binary opens
/// it; the pair fields come last and only from `kwfeed::V2_FROM_GEN` on.
pub fn schema_for(gen: i16) -> (Schema, F) {
    if gen >= kwfeed::V2_FROM_GEN {
        return packed_schema();
    }
    let mut s = Schema::builder();
    let freqs = TextOptions::default().set_indexing_options(
        TextFieldIndexing::default()
            .set_tokenizer("raw")
            .set_index_option(IndexRecordOption::WithFreqs),
    );
    s.add_text_field("t", freqs.clone());
    s.add_text_field("point", STRING);
    s.add_text_field("note", STRING);
    s.add_text_field("vault", STRING);
    s.add_text_field("user", STRING);
    s.add_bytes_field("unote", INDEXED);
    s.add_u64_field("ph", FAST);
    s.add_u64_field("pl", FAST);
    s.add_u64_field("len", FAST);
    s.add_u64_field("crc", FAST);
    s.add_u64_field("vh", FAST);
    s.add_u64_field("vl", FAST);
    s.add_text_field("mnote", STRING);
    s.add_text_field("muser", STRING);
    s.add_text_field("mvault", STRING);
    s.add_u64_field("stamp", FAST);
    s.add_u64_field("mhaskeep", FAST);
    s.add_text_field("mkeep", STRING);
    s.add_u64_field("mexp", INDEXED | FAST);
    s.add_u64_field("mat", INDEXED | FAST);
    s.add_text_field("suser", STRING);
    s.add_u64_field("sdocs", FAST);
    s.add_u64_field("stokens", FAST);
    let schema = s.build();
    let f = fields(&schema).expect("schema_for names every field");
    (schema, f)
}

/// Gen 2's schema (v5, `Layout::Packed`): same field names and roles as
/// gen 1 plus the pair and merged fields, every byte machine-shaped. Field
/// names cost nothing per doc (Tantivy keeps them once, in meta.json), so
/// they stay readable.
fn packed_schema() -> (Schema, F) {
    let mut s = Schema::builder();
    let scored = TextOptions::default().set_indexing_options(
        TextFieldIndexing::default()
            .set_tokenizer("raw")
            .set_index_option(IndexRecordOption::WithFreqs),
    );
    // A base32 id term: doc ids only, no fieldnorms (one byte per doc of
    // the segment each, read by nothing but BM25).
    let id = TextOptions::default().set_indexing_options(
        TextFieldIndexing::default()
            .set_tokenizer("raw")
            .set_index_option(IndexRecordOption::Basic)
            .set_fieldnorms(false),
    );
    let flag = NumericOptions::default().set_fast();
    let indexed_flag = NumericOptions::default().set_indexed().set_fast();
    s.add_text_field("t", scored.clone());
    s.add_text_field("point", id.clone());
    s.add_text_field("note", id.clone());
    // Indexed for the scope paths, a dictionary-encoded column for the
    // per-doc vault check: a few bits per doc, not two u64 halves. Raw
    // bytes: a user holds a handful of vaults, so its key bytes are noise,
    // and the column hands back the Uuid's own bytes.
    s.add_bytes_field("vault", BytesOptions::default().set_indexed().set_fast());
    s.add_text_field("user", id.clone());
    s.add_bytes_field("unote", BytesOptions::default().set_indexed());
    s.add_u64_field("ph", flag.clone());
    s.add_u64_field("pl", flag.clone());
    s.add_u64_field("len", flag.clone());
    s.add_u64_field("crc", flag.clone());
    s.add_text_field("mnote", id.clone());
    s.add_text_field("muser", id.clone());
    s.add_text_field("mvault", id.clone());
    s.add_u64_field("stamp", flag.clone());
    s.add_u64_field("mhaskeep", flag.clone());
    s.add_text_field("mkeep", id.clone());
    s.add_u64_field("mexp", indexed_flag.clone());
    s.add_u64_field("mat", indexed_flag);
    s.add_text_field("suser", id);
    s.add_u64_field("sdocs", flag.clone());
    s.add_u64_field("stokens", flag.clone());
    // Their own field, so the body's BM25 length norms and stats are
    // exactly what they were without pairs. Term counts stay: doc ids only
    // cut the pair postings 37% but lost exact-phrase queries 1.1% held out
    // (2026-12-20).
    s.add_text_field("tp", scored.clone());
    s.add_u64_field("lenp", flag.clone());
    s.add_u64_field("stokens_p", flag);
    // A merged chunk's body in its own field, normalized against a
    // stretched average (`Rank::m`).
    s.add_text_field("tm", scored);
    let schema = s.build();
    let f = fields(&schema).expect("packed_schema names every field");
    (schema, f)
}

/// The index settings generation `gen` is created with. Gen 1 keeps
/// Tantivy's defaults as built (no doc store compression). Gen 2 compresses
/// its doc store: no field is stored, so it holds only a 4-byte offset and
/// an empty doc per doc, which LZ4 takes to almost nothing.
fn settings_for(gen: i16) -> tantivy::IndexSettings {
    let mut s = tantivy::IndexSettings {
        docstore_compression: tantivy::store::Compressor::None,
        ..Default::default()
    };
    if gen >= kwfeed::V2_FROM_GEN {
        s.docstore_compression = tantivy::store::Compressor::Lz4;
    }
    s
}

/// The fields of a shard's own schema (the one on disk for an existing
/// index): the pair fields are optional, every other one required.
fn fields(s: &Schema) -> tantivy::Result<F> {
    let req = |name: &str| s.get_field(name);
    let opt = |name: &str| s.get_field(name).ok();
    let vault = req("vault")?;
    let layout = match s.get_field_entry(vault).field_type() {
        tantivy::schema::FieldType::Bytes(_) => Layout::Packed,
        _ => Layout::Hex,
    };
    Ok(F {
        layout,
        t: req("t")?,
        tp: opt("tp"),
        point: req("point")?,
        note: req("note")?,
        vault,
        user: req("user")?,
        unote: req("unote")?,
        ph: req("ph")?,
        pl: req("pl")?,
        len: req("len")?,
        lenp: opt("lenp"),
        crc: req("crc")?,
        vh: opt("vh"),
        vl: opt("vl"),
        mnote: req("mnote")?,
        muser: req("muser")?,
        mvault: req("mvault")?,
        stamp: req("stamp")?,
        mhaskeep: req("mhaskeep")?,
        mkeep: req("mkeep")?,
        mexp: req("mexp")?,
        mat: req("mat")?,
        suser: req("suser")?,
        sdocs: req("sdocs")?,
        stokens: req("stokens")?,
        stokens_p: opt("stokens_p"),
        tm: opt("tm"),
    })
}

/// Commit payload.
#[derive(Serialize, Deserialize, Default, Clone, Debug)]
pub struct Meta {
    /// (xid, seq) of the last feed row this shard applied (or skipped as not
    /// its own) when it committed.
    pub cursor: (u64, i64),
    /// Deleted users and vaults -> unix seconds of the delete. A late upsert
    /// (higher xid, committed before the delete) is dropped against them.
    /// Each expires after the tombstone TTL (>= snapshot retention, F12).
    pub tomb_users: BTreeMap<Uuid, u64>,
    pub tomb_vaults: BTreeMap<Uuid, u64>,
    /// Unix seconds of the oldest delete not yet purged from disk (F1).
    #[serde(default)]
    pub first_delete_at: Option<u64>,
    /// Unix seconds of the last re-keyed upsert not yet purged (F5).
    #[serde(default)]
    pub rekey_at: Option<u64>,
}

pub struct Writer {
    pub w: IndexWriter,
    pub used: Instant,
    /// After `w`: the slot goes back to the pool once the writer has dropped.
    _slot: Slot,
}

/// A chunk doc added since the last commit (not visible to the searcher).
struct Pending {
    user: Uuid,
    note: Uuid,
    vault: Uuid,
    len: Lens,
}

/// A chunk doc's token counts: body (`len`, `t` or `tm`) and word pairs
/// (`lenp`).
#[derive(Clone, Copy, Default, Debug, PartialEq)]
struct Lens {
    t: u64,
    p: u64,
}

/// Per-user change this round: (docs, body, pair tokens).
type Delta = (i64, i64, i64);

impl Lens {
    /// This doc's share of its user's stats: a doc with no body term is not
    /// in N (it holds no term and must not lower avgdl).
    fn delta(self) -> Delta {
        ((self.t > 0) as i64, self.t as i64, self.p as i64)
    }
}

pub struct State {
    pub writer: Option<Writer>,
    pub meta: Meta,
    pub dirty: bool,
    /// Keyed by (user, note): a note id names a marker only within its user,
    /// so a row or a bulk body naming another tenant's note reads and sets
    /// nothing of theirs (review M6).
    markers: HashMap<(Uuid, Uuid), Marker>,
    /// Keyed by (user, point), like the markers (review L1).
    pending: HashMap<(Uuid, Uuid), Pending>,
    /// Committed (searcher-visible) chunk docs deleted this round.
    gone: HashSet<(Uuid, Uuid)>,
    /// Per-user (docs, tokens) change this round, folded into the stats doc
    /// on commit.
    delta: HashMap<Uuid, Delta>,
    /// Users whose stats doc `drop_user` deleted this round: the commit
    /// takes their committed docs off `Shard::live`.
    dropped: HashSet<Uuid>,
    /// A delete_user / delete_vault ran: purge right after the commit (F1).
    pub purge_now: bool,
    /// Unix seconds of the apply in progress (stamped on markers).
    now: u64,
    /// Tokens of the docs added since the last commit (`queue_full`).
    queued_tokens: usize,
}

/// A note's highest applied index stamp and, if the op that set it named
/// one, the note's full point set at that stamp (`committed`: read it from
/// the index; else `keep` holds it).
pub struct Marker {
    stamp: u64,
    keep: Option<HashSet<Uuid>>,
    committed: bool,
}

/// One note of a bulk batch: its full point set at `stamp` (taken under the
/// note's row lock when the batch read it) and the docs of those points.
#[derive(Debug, Clone)]
pub struct BulkNote {
    pub vault: Uuid,
    pub note: Uuid,
    pub stamp: i64,
    /// xmax of the snapshot the batch was read under (marker expiry, 4g).
    pub xmax: u64,
    pub keep: Vec<Uuid>,
    pub docs: Vec<(Uuid, Vec<u8>)>,
    /// A later part of a note sent in several requests: it carries no point
    /// set and applies only on top of its first part (same stamp applied).
    pub cont: bool,
}

pub struct Shard {
    pub index: Index,
    pub reader: IndexReader,
    pub f: F,
    pub state: Mutex<State>,
    /// The writer cap this shard shares with every other shard of the node.
    pool: Arc<WriterPool>,
    /// Committed live chunk docs (every stats doc's `sdocs` summed): walked
    /// once at open, then moved by each commit, so /metrics reads it in O(1).
    live: AtomicI64,
    /// Test hook: runs inside `commit`, after the commit and before the
    /// reader reload (the window review H1 found).
    #[cfg(test)]
    pub after_commit: Mutex<Option<Box<dyn Fn() + Send>>>,
    /// Test hook: the committed-marker lookup fails.
    #[cfg(test)]
    pub fail_marker_lookup: std::sync::atomic::AtomicBool,
    /// Test counter: index entries (terms and postings) `notes` read.
    #[cfg(test)]
    pub notes_reads: std::sync::atomic::AtomicU64,
    /// Test counter: docs `search` scored (offered to its top k).
    #[cfg(test)]
    pub scored: std::sync::atomic::AtomicU64,
    /// Test counter: full walks of every user's stats doc.
    #[cfg(test)]
    pub live_walks: std::sync::atomic::AtomicU64,
}

#[derive(Default, Debug, PartialEq)]
pub struct Applied {
    pub applied: u64,
    /// Rows that cannot be applied (ragged terms, a note op without its note
    /// or vault): skipped and counted, never a panic, so one bad row cannot
    /// crash-loop the service for every tenant.
    pub skipped_malformed: u64,
    pub filled_stale: u64,
    pub skipped_stale: u64,
    pub skipped_tomb: u64,
}

impl Applied {
    /// No ids or terms in the log line: the feed seq is enough to find it.
    fn malformed(&mut self, r: &Row) {
        self.skipped_malformed += 1;
        eprintln!("feed row skipped: malformed (seq {})", r.seq);
    }
}

enum Scope<'a> {
    Point(Uuid),
    Note(Uuid, Option<&'a HashSet<Uuid>>),
    Vault(Uuid),
}

/// Closes the open writer once its merge threads are done; its pool slot
/// goes back with it. False when none was open. The one close path for
/// `close_writer`, `purge` and pool eviction.
fn drop_writer(st: &mut State) -> tantivy::Result<bool> {
    match st.writer.take() {
        Some(w) => {
            w.w.wait_merging_threads()?;
            Ok(true)
        }
        None => Ok(false),
    }
}

impl Shard {
    /// A shard of the newest generation's schema (an existing index keeps
    /// its own). Tests and the harness; the service opens by generation.
    #[cfg(any(test, feature = "harness"))]
    pub fn open(dir: &Path, pool: Arc<WriterPool>) -> tantivy::Result<Shard> {
        Self::open_gen(dir, kwfeed::V2_FROM_GEN, pool)
    }

    /// A shard of generation `gen`: a new index is created with
    /// `schema_for(gen)`, an existing one opens with the schema it holds.
    pub fn open_gen(dir: &Path, gen: i16, pool: Arc<WriterPool>) -> tantivy::Result<Shard> {
        std::fs::create_dir_all(dir)?;
        let mdir = MmapDirectory::open(dir)?;
        let index = if Index::exists(&mdir)? {
            Index::open(mdir)?
        } else {
            Index::create(mdir, schema_for(gen).0, settings_for(gen))?
        };
        let f = fields(&index.schema())?;
        // No payload: a shard never committed. An unreadable one fails the
        // open: defaulting would reset the cursor and drop every tombstone,
        // so deleted users and vaults could come back (review #11).
        let meta = match index.load_metas()?.payload {
            None => Meta::default(),
            Some(p) => serde_json::from_str(&p).map_err(|e| {
                tantivy::TantivyError::InvalidArgument(format!(
                    "shard {dir:?}: unreadable commit payload: {e}"
                ))
            })?,
        };
        let reader: IndexReader = index
            .reader_builder()
            .reload_policy(ReloadPolicy::Manual)
            .try_into()?;
        let shard = Shard {
            index,
            reader,
            f,
            state: Mutex::new(State {
                writer: None,
                meta,
                dirty: false,
                markers: HashMap::new(),
                pending: HashMap::new(),
                gone: HashSet::new(),
                delta: HashMap::new(),
                dropped: HashSet::new(),
                purge_now: false,
                now: 0,
                queued_tokens: 0,
            }),
            pool,
            live: AtomicI64::new(0),
            #[cfg(test)]
            after_commit: Mutex::new(None),
            #[cfg(test)]
            fail_marker_lookup: std::sync::atomic::AtomicBool::new(false),
            #[cfg(test)]
            notes_reads: std::sync::atomic::AtomicU64::new(0),
            #[cfg(test)]
            scored: std::sync::atomic::AtomicU64::new(0),
            #[cfg(test)]
            live_walks: std::sync::atomic::AtomicU64::new(0),
        };
        shard.live.store(shard.walk_live() as i64, Relaxed);
        Ok(shard)
    }

    #[cfg(test)]
    fn hook(&self) {
        if let Some(h) = self.after_commit.lock().unwrap().as_ref() {
            h();
        }
    }

    pub fn cursor(&self) -> (u64, i64) {
        self.state.lock().unwrap().meta.cursor
    }

    pub fn first_delete_at(&self) -> Option<u64> {
        self.state.lock().unwrap().meta.first_delete_at
    }

    pub fn rekey_at(&self) -> Option<u64> {
        self.state.lock().unwrap().meta.rekey_at
    }

    fn ensure_writer(&self, st: &mut State, writer: WriterBudget) -> tantivy::Result<()> {
        if st.writer.is_none() {
            // The slot first: at the cap this evicts another shard's writer.
            let slot = self.pool.acquire(self)?;
            let w: IndexWriter = self
                .index
                .writer_with_num_threads(writer.threads, writer.heap_bytes)?;
            // No background merges: `compact` runs them on a clean shard
            // right after a commit, on this thread. A background merge racing
            // the next round's deletes brought deleted docs back (property
            // test, seed 343 of 3000).
            w.set_merge_policy(Box::new(NoMergePolicy));
            // A kill -9 leaves files the dead writer created but never
            // committed (e.g. `<segment>.<opstamp>.del`). The new writer
            // restarts from the committed opstamp, reuses those names and
            // its commit fails with FileAlreadyExists. Collect them first.
            w.garbage_collect_files().wait()?;
            st.writer = Some(Writer {
                w,
                used: Instant::now(),
                _slot: slot,
            });
        }
        Ok(())
    }

    /// Applies rows in (xid, seq) order. Rows at or below the shard's
    /// committed cursor were applied before a crash and are skipped.
    pub fn apply(&self, rows: &[&Row], writer: WriterBudget, now: u64) -> tantivy::Result<Applied> {
        let mut guard = self.state.lock().unwrap();
        let st = &mut *guard;
        st.now = now;
        let mut out = Applied::default();
        for r in rows {
            if (r.xid, r.seq) <= st.meta.cursor {
                continue;
            }
            self.drain_queue(st, writer)?;
            if !(kwfeed::UPSERT..=kwfeed::DELETE_NOTE_EXCEPT).contains(&r.op) {
                out.skipped_stale += 1; // unknown op code from a newer writer
                continue;
            }
            // A deleted user's docs and stats are gone: every later row for
            // them is a no-op (a vault delete still leaves its tombstone).
            if st.meta.tomb_users.contains_key(&r.user) {
                if let (kwfeed::DELETE_VAULT, Some(v)) = (r.op, r.vault) {
                    st.meta.tomb_vaults.insert(v, now);
                }
                out.skipped_tomb += 1;
                continue;
            }
            self.ensure_writer(st, writer)?;
            let tomb = r
                .vault
                .is_some_and(|v| st.meta.tomb_vaults.contains_key(&v));
            match r.op {
                kwfeed::DELETE_USER => {
                    self.drop_user(st, &r.user)?;
                    st.meta.tomb_users.insert(r.user, now);
                    st.purge_now = true;
                }
                kwfeed::DELETE_VAULT => {
                    let Some(v) = r.vault else {
                        out.malformed(r);
                        continue;
                    };
                    self.drop_vault(st, &r.user, &v)?;
                    st.meta.tomb_vaults.insert(v, now);
                    st.purge_now = true;
                }
                _ if tomb => {
                    out.skipped_tomb += 1;
                    continue;
                }
                kwfeed::DELETE_POINTS if r.note.is_none() => {
                    // Bare point delete (tenant known, note not): no marker.
                    if let Some(p) = r.point {
                        self.remove(st, &r.user, Scope::Point(p))?;
                    }
                }
                op => {
                    let (Some(note), Some(vault)) = (r.note, r.vault) else {
                        out.malformed(r);
                        continue;
                    };
                    if op == kwfeed::UPSERT
                        && (r.point.is_none()
                            || kwfeed::decode(r.gen, r.terms.as_deref().unwrap_or_default())
                                .is_none())
                    {
                        out.malformed(r);
                        continue;
                    }
                    if !self.note_op(st, r, op, note, vault, &mut out)? {
                        continue;
                    }
                }
            }
            out.applied += 1;
            st.dirty = true;
            if r.op != kwfeed::UPSERT && st.meta.first_delete_at.is_none() {
                st.meta.first_delete_at = Some(now);
            }
        }
        Ok(out)
    }

    /// A note-scoped op. Returns false when it was skipped as stale.
    fn note_op(
        &self,
        st: &mut State,
        r: &Row,
        op: i16,
        note: Uuid,
        vault: Uuid,
        out: &mut Applied,
    ) -> tantivy::Result<bool> {
        let stamp = r.stamp.max(0) as u64;
        let key = (r.user, note);
        if let std::collections::hash_map::Entry::Vacant(e) = st.markers.entry(key) {
            e.insert(self.committed_marker(&r.user, &note)?);
        }
        let have = st.markers[&key].stamp;
        if stamp < have {
            // Stale: a newer pass for this note was applied first (lower
            // xid, later commit). Its keep set says which points survive;
            // this pass's upsert of a kept point that is not indexed yet is
            // the only content for it. Point ids are content-derived, so an
            // indexed point already holds this content. Everything else is
            // a no-op.
            let p = r.point.filter(|_| op == kwfeed::UPSERT);
            let fill = p.is_some_and(|p| {
                self.kept(&st.markers[&key], &key, &p) && !self.indexed(st, &r.user, &p)
            });
            if !fill {
                out.skipped_stale += 1;
                return Ok(false);
            }
            let p = p.unwrap();
            self.remove(st, &r.user, Scope::Point(p))?;
            self.add(st, r, &p, vault)?;
            out.filled_stale += 1;
            return Ok(true);
        }
        let keep: Option<Vec<Uuid>> = match op {
            kwfeed::DELETE_NOTE_EXCEPT => Some(r.keep.clone().unwrap_or_default()),
            kwfeed::DELETE_NOTE => Some(Vec::new()),
            _ => None,
        };
        if stamp > have || keep.is_some() {
            self.set_marker(st, r, note, vault, stamp, keep.as_deref())?;
        }
        match op {
            kwfeed::UPSERT => {
                let Some(p) = r.point else { return Ok(false) };
                // A pass's upserts are a subset of its own keep set. An upsert
                // at the marker's stamp naming a point outside it came from a
                // keep set read too early (review #1): drop it rather than
                // bring back a point the note no longer has.
                let m = &st.markers[&key];
                if stamp == m.stamp && (m.keep.is_some() || m.committed) && !self.kept(m, &key, &p)
                {
                    out.skipped_stale += 1;
                    return Ok(false);
                }
                self.upsert_doc(st, r, &p, vault)?;
            }
            kwfeed::DELETE_POINTS => {
                let Some(p) = r.point else { return Ok(false) };
                self.remove(st, &r.user, Scope::Point(p))?;
                if let Some(k) = st.markers.get_mut(&key).and_then(|m| m.keep.as_mut()) {
                    k.remove(&p);
                }
            }
            kwfeed::DELETE_NOTE => self.remove(st, &r.user, Scope::Note(note, None))?,
            kwfeed::DELETE_NOTE_EXCEPT => {
                let keep: HashSet<Uuid> = r.keep.iter().flatten().copied().collect();
                self.remove(st, &r.user, Scope::Note(note, Some(&keep)))?;
            }
            _ => unreachable!("op checked in apply"),
        }
        Ok(true)
    }

    /// A fresh upsert: the point's doc is replaced. Same point, other terms
    /// means the key or the tokenizer changed (point ids follow content);
    /// the old doc's bytes stay in its segment until a merge, so the shard
    /// purges once the re-key settles (F5).
    fn upsert_doc(&self, st: &mut State, r: &Row, p: &Uuid, vault: Uuid) -> tantivy::Result<()> {
        let new_crc = self.f.crc_of(r.terms.as_deref().unwrap_or_default());
        if self.committed_crc(&r.user, p).is_some_and(|c| c != new_crc) {
            st.meta.rekey_at = Some(st.now);
        }
        self.remove(st, &r.user, Scope::Point(*p))?;
        self.add(st, r, p, vault)
    }

    fn set_marker(
        &self,
        st: &mut State,
        r: &Row,
        note: Uuid,
        vault: Uuid,
        stamp: u64,
        keep: Option<&[Uuid]>,
    ) -> tantivy::Result<()> {
        let f = self.f;
        let w = &st.writer.as_ref().unwrap().w;
        w.delete_query(Box::new(BooleanQuery::new(vec![
            f.must(f.mnote, &note),
            f.must(f.muser, &r.user),
        ])))?;
        let mut m = TantivyDocument::default();
        f.add_id(&mut m, f.mnote, &note);
        f.add_id(&mut m, f.muser, &r.user);
        f.add_id(&mut m, f.mvault, &vault);
        m.add_u64(f.stamp, stamp);
        m.add_u64(f.mhaskeep, keep.is_some() as u64);
        // Expires once every row with an xid below the xmax of the snapshot
        // this row was read in has been applied: a stale pass for this note
        // committed before this one, so its xid is below that xmax.
        m.add_u64(f.mexp, r.xmax);
        m.add_u64(f.mat, st.now);
        for p in keep.iter().copied().flatten() {
            f.add_id(&mut m, f.mkeep, p);
        }
        w.add_document(m)?;
        let keep = keep.map(|k| k.iter().copied().collect());
        st.markers.insert(
            (r.user, note),
            Marker {
                stamp,
                keep,
                committed: false,
            },
        );
        Ok(())
    }

    fn add(&self, st: &mut State, r: &Row, p: &Uuid, vault: Uuid) -> tantivy::Result<()> {
        let doc = self.doc(r, p, vault)?;
        let len = doc.1;
        st.writer.as_ref().unwrap().w.add_document(doc.0)?;
        st.queued_tokens += (len.t + len.p) as usize;
        // Dirty with every doc, not only at the end of an op: a mid-note
        // `drain_queue` commit leaves the rest of the note to commit.
        st.dirty = true;
        st.pending.insert(
            (r.user, *p),
            Pending {
                user: r.user,
                note: r.note.unwrap(),
                vault,
                len,
            },
        );
        // A doc with no terms (the unedited Welcome note, security F3) is
        // not in the user's BM25 N (`Lens::delta`). `remove` reads the doc's
        // own lens, so both sides agree.
        let (dn, dt, dp) = len.delta();
        let d = st.delta.entry(r.user).or_default();
        d.0 += dn;
        d.1 += dt;
        d.2 += dp;
        Ok(())
    }

    /// Deletes the user's chunk docs in `scope`, keeping the user's stats
    /// exact: every removed doc's length comes off its user's total. The
    /// delete is always scoped by user as well (F7): a row for user B that
    /// names user A's vault, note or point removes nothing of A's.
    fn remove(&self, st: &mut State, user: &Uuid, scope: Scope) -> tantivy::Result<()> {
        let f = self.f;
        let mut q = vec![f.must(f.user, user)];
        let mut keep_terms = None;
        match &scope {
            Scope::Point(p) => q.push(f.must(f.point, p)),
            Scope::Note(n, keep) => {
                q.push(f.must(f.note, n));
                keep_terms =
                    keep.map(|k| k.iter().map(|p| f.id_term(f.point, p)).collect::<Vec<_>>());
            }
            Scope::Vault(v) => q.push(f.must(f.vault, v)),
        }
        if let Some(k) = keep_terms {
            q.push((Occur::MustNot, Box::new(TermSetQuery::new(k))));
        }
        let q = BooleanQuery::new(q);
        let s = self.reader.searcher();
        let mut freed: Delta = (0, 0, 0);
        let mut free = |l: Lens| {
            let (n, t, p) = l.delta();
            freed = (freed.0 + n, freed.1 + t, freed.2 + p);
        };
        for a in s.search(&q, &DocSetCollector)? {
            let ff = s.segment_reader(a.segment_ord).fast_fields();
            let hi = ff.u64("ph")?.first(a.doc_id).unwrap_or(0);
            let lo = ff.u64("pl")?.first(a.doc_id).unwrap_or(0);
            if st.gone.insert((*user, Uuid::from_u64_pair(hi, lo))) {
                free(Lens {
                    t: ff.u64("len")?.first(a.doc_id).unwrap_or(0),
                    p: ff
                        .u64("lenp")
                        .ok()
                        .and_then(|c| c.first(a.doc_id))
                        .unwrap_or(0),
                });
            }
        }
        st.pending.retain(|(_, p), d| {
            let hit = d.user == *user
                && match &scope {
                    Scope::Point(x) => p == x,
                    Scope::Note(n, keep) => d.note == *n && !keep.is_some_and(|k| k.contains(p)),
                    Scope::Vault(v) => d.vault == *v,
                };
            if hit {
                free(d.len);
            }
            !hit
        });
        let d = st.delta.entry(*user).or_default();
        d.0 -= freed.0;
        d.1 -= freed.1;
        d.2 -= freed.2;
        st.writer.as_ref().unwrap().w.delete_query(Box::new(q))?;
        Ok(())
    }

    fn drop_user(&self, st: &mut State, user: &Uuid) -> tantivy::Result<()> {
        let f = self.f;
        let w = &st.writer.as_ref().unwrap().w;
        for field in [f.user, f.muser, f.suser] {
            w.delete_term(f.id_term(field, user));
        }
        st.pending.retain(|_, d| d.user != *user);
        // In-memory markers stay: clearing them all would make the next op
        // of ANOTHER note in this shard read its committed (older) marker and
        // apply a stale pass as fresh. The deleted user's are never read again
        // (every later row for the user or vault is tombstoned).
        st.delta.remove(user);
        st.dropped.insert(*user);
        Ok(())
    }

    fn drop_vault(&self, st: &mut State, user: &Uuid, vault: &Uuid) -> tantivy::Result<()> {
        self.remove(st, user, Scope::Vault(*vault))?;
        let f = self.f;
        let q = BooleanQuery::new(vec![f.must(f.mvault, vault), f.must(f.muser, user)]);
        st.writer.as_ref().unwrap().w.delete_query(Box::new(q))?;
        Ok(())
    }

    fn doc(&self, r: &Row, p: &Uuid, vault: Uuid) -> tantivy::Result<(TantivyDocument, Lens)> {
        let f = self.f;
        let raw = r.terms.as_deref().unwrap_or_default();
        let parsed = kwfeed::decode(r.gen, raw)
            .ok_or_else(|| tantivy::TantivyError::InvalidArgument("ragged terms".into()))?;
        let tokens_of = |entries: &[(u32, u32)]| {
            let mut tokens = Vec::new();
            for &(term, n) in entries {
                let text = f.term_text(&r.user, term);
                for _ in 0..n {
                    tokens.push(Token {
                        position: tokens.len(),
                        text: text.clone(),
                        ..Token::default()
                    });
                }
            }
            tokens
        };
        let buckets: Vec<_> = parsed
            .pairs
            .iter()
            .map(|&(t, n)| (pair_bucket(t), n))
            .collect();
        let (body, pairs) = (tokens_of(&parsed.body), tokens_of(&buckets));
        let len = Lens {
            t: body.len() as u64,
            p: pairs.len() as u64,
        };
        let mut d = TantivyDocument::default();
        // A merged chunk's body goes to `tm`. A gen 1 shard has no pair or
        // merged field (and a v1 row neither).
        let body_field = match (parsed.merged, f.tm) {
            (true, Some(tm)) => tm,
            _ => f.t,
        };
        let pair_field = f.tp.map(|tp| (tp, pairs));
        for (field, tokens) in std::iter::once((body_field, body)).chain(pair_field) {
            d.add_pre_tokenized_text(
                field,
                PreTokenizedString {
                    text: String::new(),
                    tokens,
                },
            );
        }
        f.add_id(&mut d, f.point, p);
        f.add_id(&mut d, f.note, &r.note.unwrap());
        f.add_id(&mut d, f.vault, &vault);
        f.add_id(&mut d, f.user, &r.user);
        d.add_bytes(f.unote, &unote(&r.user, &r.note.unwrap()));
        let (hi, lo) = p.as_u64_pair();
        d.add_u64(f.ph, hi);
        d.add_u64(f.pl, lo);
        d.add_u64(f.len, len.t);
        if let Some(lenp) = f.lenp {
            d.add_u64(lenp, len.p);
        }
        d.add_u64(f.crc, f.crc_of(raw));
        if let (Some(fh), Some(fl)) = (f.vh, f.vl) {
            let (vh, vl) = vault.as_u64_pair();
            d.add_u64(fh, vh);
            d.add_u64(fl, vl);
        }
        Ok((d, len))
    }

    /// Commits pending ops with `cursor`, folds the round's stats changes
    /// into each touched user's stats doc, expires markers every row of
    /// which has been applied (`watermark`: every feed row with a lower xid
    /// is applied) once they are also older than `MARKER_HOLD_S`, and
    /// tombstones older than `tomb_ttl_s`, then reloads.
    pub fn commit(
        &self,
        cursor: (u64, i64),
        watermark: u64,
        now: u64,
        tomb_ttl_s: u64,
    ) -> tantivy::Result<bool> {
        let mut guard = self.state.lock().unwrap();
        guard.meta.cursor = cursor;
        if !self.commit_held(&mut guard, watermark, now, tomb_ttl_s)? {
            return Ok(false);
        }
        drop(guard);
        self.compact()?;
        Ok(true)
    }

    /// `commit` on a held lock, at `st.meta.cursor`, without the compaction.
    /// False when there was nothing to commit.
    fn commit_held(
        &self,
        st: &mut State,
        watermark: u64,
        now: u64,
        tomb_ttl_s: u64,
    ) -> tantivy::Result<bool> {
        if !st.dirty {
            return Ok(false);
        }
        let f = self.f;
        let s = self.reader.searcher();
        let w = &st.writer.as_ref().expect("dirty shard without writer").w;
        // The change to `live` this commit makes, read off the committed
        // searcher: a dropped user's stats doc is gone unless a later op of
        // this round writes it again (then the loop below counts it).
        let mut live = 0i64;
        for user in std::mem::take(&mut st.dropped) {
            if st.delta.get(&user).is_none_or(|d| *d == (0, 0, 0)) {
                live -= stats_of(&s, f, &user).n as i64;
            }
        }
        for (user, (dn, dt, dp)) in st.delta.drain() {
            if (dn, dt, dp) == (0, 0, 0) {
                continue;
            }
            let UserTotals {
                n,
                tokens: t,
                pairs,
            } = stats_of(&s, f, &user);
            w.delete_term(f.id_term(f.suser, &user));
            let docs = (n as i64 + dn).max(0);
            live += docs - n as i64;
            let mut d = TantivyDocument::default();
            f.add_id(&mut d, f.suser, &user);
            d.add_u64(f.sdocs, docs as u64);
            d.add_u64(f.stokens, (t as i64 + dt).max(0) as u64);
            if let Some(sp) = f.stokens_p {
                d.add_u64(sp, (pairs as i64 + dp).max(0) as u64);
            }
            w.add_document(d)?;
        }
        let held = now.saturating_sub(MARKER_HOLD_S);
        w.delete_query(Box::new(BooleanQuery::new(vec![
            (
                Occur::Must,
                Box::new(RangeQuery::new(
                    Bound::Unbounded,
                    Bound::Included(Term::from_field_u64(f.mexp, watermark)),
                )) as Box<dyn Query>,
            ),
            (
                Occur::Must,
                Box::new(RangeQuery::new(
                    Bound::Unbounded,
                    Bound::Included(Term::from_field_u64(f.mat, held)),
                )),
            ),
        ])))?;
        let cutoff = now.saturating_sub(tomb_ttl_s);
        st.meta.tomb_users.retain(|_, at| *at > cutoff);
        st.meta.tomb_vaults.retain(|_, at| *at > cutoff);
        let payload = serde_json::to_string(&st.meta).unwrap();
        let w = st.writer.as_mut().unwrap();
        let mut prepared = w.w.prepare_commit()?;
        prepared.set_payload(&payload);
        prepared.commit()?;
        self.live.fetch_add(live, Relaxed);
        w.used = Instant::now();
        #[cfg(test)]
        self.hook();
        // Reload BEFORE the in-memory state goes and before the lock drops:
        // a bulk call on an HTTP thread that took the lock in between would
        // read markers from the old searcher (review H1).
        self.reader.reload()?;
        st.dirty = false;
        st.markers.clear();
        st.pending.clear();
        st.gone.clear();
        st.queued_tokens = 0;
        Ok(true)
    }

    /// The docs added since the last commit fill the writer's heap budget:
    /// commit them (at the shard's own cursor, no marker or tombstone
    /// expiry, as an eviction does) so the indexing queue never holds more
    /// than the budget. A crash after it replays the round on top: every op
    /// is idempotent (review L1). True when it committed.
    fn drain_queue(&self, st: &mut State, writer: WriterBudget) -> tantivy::Result<bool> {
        if st.queued_tokens * QUEUED_BYTES_PER_TOKEN < writer.heap_bytes {
            return Ok(false);
        }
        let now = st.now;
        self.commit_held(st, 0, now, u64::MAX)
    }

    /// Log merges (Tantivy's default shape) plus any segment with a tenth
    /// of its docs deleted (F1), run synchronously on a clean shard.
    fn compact(&self) -> tantivy::Result<()> {
        let mut mp = LogMergePolicy::default();
        mp.set_del_docs_ratio_before_merge(DEL_DOCS_RATIO);
        let candidates = mp.compute_merge_candidates(&self.index.searchable_segment_metas()?);
        if candidates.is_empty() {
            return Ok(());
        }
        let mut guard = self.state.lock().unwrap();
        if guard.dirty {
            return Ok(());
        }
        // The pool may have evicted the writer since the commit let go of
        // the lock: the next commit compacts.
        let Some(w) = guard.writer.as_mut().map(|w| &mut w.w) else {
            return Ok(());
        };
        for c in candidates {
            w.merge(&c.0).wait()?;
        }
        self.reader.reload()?;
        drop(guard);
        Ok(())
    }

    /// Physically drops deleted docs: merges every segment holding deletes
    /// into a new one, then removes the old files (security F1). Run right
    /// after a delete_user / delete_vault and on a schedule. Returns false
    /// when there was nothing to purge or a background merge holds one of
    /// the segments (try again next round). Only on a clean shard.
    pub fn purge(&self, writer: WriterBudget) -> tantivy::Result<bool> {
        let mut guard = self.state.lock().unwrap();
        let st = &mut *guard;
        if st.dirty {
            return Ok(false);
        }
        st.purge_now = false;
        // Let any merge the policy already started finish first: merging a
        // segment that is in a merge fails. Then merge what still holds deletes.
        if drop_writer(st)? {
            self.reader.reload()?;
        }
        let ids: Vec<_> = self
            .reader
            .searcher()
            .segment_readers()
            .iter()
            .filter(|s| s.num_deleted_docs() > 0)
            .map(|s| s.segment_id())
            .collect();
        self.ensure_writer(st, writer)?;
        st.meta.rekey_at = None;
        if ids.is_empty() {
            st.meta.first_delete_at = None;
            st.dirty = true;
            return Ok(true);
        }
        let w = &mut st.writer.as_mut().unwrap().w;
        w.merge(&ids).wait()?;
        // Persist "no unpurged deletes" with the next commit, and let the
        // reader drop the old segments before their files are collected.
        st.meta.first_delete_at = None;
        st.dirty = true;
        self.reader.reload()?;
        st.writer
            .as_ref()
            .unwrap()
            .w
            .garbage_collect_files()
            .wait()?;
        Ok(true)
    }

    /// Closes the writer (flushes its arena, joins its threads). Only on a
    /// clean shard, so no uncommitted op is lost.
    pub fn close_writer(&self) -> bool {
        let mut st = self.state.lock().unwrap();
        if st.dirty {
            return false;
        }
        // A merge-thread error still closed it.
        drop_writer(&mut st).unwrap_or(true)
    }

    /// When the open writer was last used, if this shard has one and its
    /// lock is free right now (the pool's eviction order).
    pub fn writer_used(&self) -> Option<Instant> {
        let st = self.state.try_lock().ok()?;
        st.writer.as_ref().map(|w| w.used)
    }

    /// Pool eviction: closes this shard's writer if its lock is free right
    /// now, never waiting for it. Uncommitted ops (another call's apply or
    /// bulk, before its own commit) are committed first at the shard's own
    /// cursor, as a bulk `commit_here` may (review L1): a replay above it is
    /// idempotent. No marker or tombstone expiry here (watermark 0, no TTL):
    /// that waits for the next regular commit.
    pub fn try_evict(&self) -> tantivy::Result<bool> {
        let Ok(mut st) = self.state.try_lock() else {
            return Ok(false);
        };
        if st.writer.is_none() {
            return Ok(false);
        }
        self.commit_held(&mut st, 0, crate::feed::now(), u64::MAX)?;
        drop_writer(&mut st)?;
        Ok(true)
    }

    /// Test stand-in for kill -9: drops every uncommitted op and lets any
    /// background merge of COMMITTED segments finish, so no thread of the
    /// "dead" writer outlives it (a real crash kills those threads; an
    /// in-process drop would let one save its meta over the next writer's).
    #[cfg(test)]
    pub fn crash(&self) {
        let mut st = self.state.lock().unwrap();
        if let Some(mut w) = st.writer.take() {
            w.w.rollback().unwrap();
            w.w.wait_merging_threads().unwrap();
        }
    }

    /// Deletes from the durable deletion log, applied on boot before the
    /// service serves (a restored snapshot must never undo a later delete).
    /// Hard deletes with no marker and no cursor move: the feed, if it still
    /// holds the row, replays it with its stamp afterwards.
    pub fn apply_deletion(
        &self,
        op: i16,
        user: &Uuid,
        vault: Option<Uuid>,
        note: Option<Uuid>,
        writer: WriterBudget,
        now: u64,
    ) -> tantivy::Result<bool> {
        let mut guard = self.state.lock().unwrap();
        let st = &mut *guard;
        if st.meta.tomb_users.contains_key(user) {
            return Ok(false);
        }
        self.ensure_writer(st, writer)?;
        match (op, vault, note) {
            (kwfeed::DELETE_USER, _, _) => {
                self.drop_user(st, user)?;
                st.meta.tomb_users.insert(*user, now);
            }
            (kwfeed::DELETE_VAULT, Some(v), _) => {
                self.drop_vault(st, user, &v)?;
                st.meta.tomb_vaults.insert(v, now);
            }
            (kwfeed::DELETE_NOTE, _, Some(n)) => self.remove(st, user, Scope::Note(n, None))?,
            _ => return Ok(false),
        }
        st.dirty = true;
        st.purge_now = true;
        st.meta.first_delete_at.get_or_insert(now);
        Ok(true)
    }

    /// Applies one bulk batch of `user` (backfill, reconcile; roadmap P2
    /// task 5). Each note is a whole pass at its own stamp: the note's full
    /// point set, then its docs. The feed's ordering does not cover a batch,
    /// so each note is checked here instead:
    /// * a tombstoned user or vault: dropped (a batch read before the delete);
    /// * a note whose applied stamp (its marker, kept `MARKER_HOLD_S` after
    ///   apply) is above the batch's: dropped, so a batch read before an
    ///   edit or a delete never brings back older content.
    ///
    /// The batch's age bound is what makes a missing marker safe: every op
    /// applied after the batch was read is younger than the hold. `fresh`
    /// says whether the batch is still inside `BULK_MAX_AGE_S`; it is asked
    /// HERE, under the shard lock, after any wait for it, and measured on
    /// this node's clock plus the app's monotonic age of the read (review
    /// M3: no app wall clock). `None`: too old, nothing applied. Commit with
    /// `commit_here`.
    pub fn bulk(
        &self,
        user: &Uuid,
        gen: i16,
        notes: &[BulkNote],
        writer: WriterBudget,
        now: u64,
        fresh: impl Fn() -> bool,
    ) -> tantivy::Result<Option<Applied>> {
        let mut guard = self.state.lock().unwrap();
        if !fresh() {
            return Ok(None);
        }
        let st = &mut *guard;
        st.now = now;
        let mut out = Applied::default();
        for n in notes {
            if st.meta.tomb_users.contains_key(user) || st.meta.tomb_vaults.contains_key(&n.vault) {
                out.skipped_tomb += 1;
                continue;
            }
            if n.stamp <= 0 || n.docs.iter().any(|d| kwfeed::decode(gen, &d.1).is_none()) {
                out.skipped_malformed += 1;
                continue;
            }
            let key = (*user, n.note);
            if let std::collections::hash_map::Entry::Vacant(e) = st.markers.entry(key) {
                e.insert(self.committed_marker(user, &n.note)?);
            }
            // Stamps are unique per note op, so an equal one is this same
            // batch note again: the rest of a note too big for one request,
            // or a retry. Its point set is already applied; its docs still
            // go through the marker's keep check.
            let have = st.markers[&key].stamp;
            // A later part whose first part never landed would otherwise
            // read as a fresh pass with an empty point set.
            if (n.stamp as u64) < have || (n.cont && n.stamp as u64 != have) {
                out.skipped_stale += 1;
                continue;
            }
            self.ensure_writer(st, writer)?;
            let row = Row {
                xmax: n.xmax,
                user: *user,
                gen,
                op: kwfeed::UPSERT,
                vault: Some(n.vault),
                note: Some(n.note),
                stamp: n.stamp,
                ..Row::default()
            };
            if n.stamp as u64 > have {
                // The note now has exactly `keep`, at this stamp.
                let keep: HashSet<Uuid> = n.keep.iter().copied().collect();
                self.set_marker(st, &row, n.note, n.vault, n.stamp as u64, Some(&n.keep))?;
                self.remove(st, user, Scope::Note(n.note, Some(&keep)))?;
            }
            for (p, terms) in &n.docs {
                if self.drain_queue(st, writer)? {
                    // The commit dropped the in-memory markers; this note's
                    // is on disk now.
                    st.markers
                        .insert(key, self.committed_marker(user, &n.note)?);
                }
                // Only points of the note's set at this stamp.
                if !self.kept(&st.markers[&key], &key, p) {
                    out.skipped_stale += 1;
                    continue;
                }
                let r = Row {
                    point: Some(*p),
                    terms: Some(terms.clone()),
                    ..row.clone()
                };
                self.upsert_doc(st, &r, p, n.vault)?;
            }
            out.applied += 1;
            st.dirty = true;
            st.meta.first_delete_at.get_or_insert(now);
        }
        Ok(Some(out))
    }

    /// Commits at the shard's own cursor (a bulk batch moves no cursor).
    pub fn commit_here(&self, now: u64, tomb_ttl_s: u64) -> tantivy::Result<bool> {
        let c = self.cursor();
        self.commit(c, 0, now, tomb_ttl_s)
    }

    /// The crc of `user`'s committed doc for point `p`, if indexed.
    fn committed_crc(&self, user: &Uuid, p: &Uuid) -> Option<u64> {
        let f = self.f;
        let s = self.reader.searcher();
        let q = BooleanQuery::new(vec![f.must(f.user, user), f.must(f.point, p)]);
        let a = s.search(&q, &DocSetCollector).ok()?.into_iter().next()?;
        s.segment_reader(a.segment_ord)
            .fast_fields()
            .u64("crc")
            .ok()?
            .first(a.doc_id)
    }

    /// `user`'s committed chunk docs per note as (note, vault, count), notes
    /// after `after` and up to `until` (inclusive) in id order, at most
    /// `limit` (the reconcile's drift check and orphan pass, one page of the
    /// app's notes at a time).
    ///
    /// Reads the `unote` term range from `user||after` per segment and stops
    /// once the segment gave `limit` notes with a live doc, so a page costs
    /// its own notes' entries per segment, not the user's whole doc set
    /// (review I2: a walk was (notes / page) x docs). A note a segment did
    /// not reach sorts after that segment's `limit` notes, so it is outside
    /// the page and its partial count is never returned.
    ///
    /// Test-only: the app reads `note_digests` (`/notes`); outside tests
    /// this would be dead code under clippy `-D warnings`.
    #[cfg(test)]
    pub fn notes(
        &self,
        user: &Uuid,
        after: Option<Uuid>,
        until: Option<Uuid>,
        limit: usize,
    ) -> tantivy::Result<Vec<(Uuid, Uuid, u64)>> {
        Ok(self
            .note_digests(user, after, until, limit)?
            .into_iter()
            .map(|(n, v, c, _)| (n, v, c))
            .collect())
    }

    /// `notes` with each note's point digest (`point_digest`, summed over
    /// its live docs): `(note, vault, docs, digest)`.
    pub fn note_digests(
        &self,
        user: &Uuid,
        after: Option<Uuid>,
        until: Option<Uuid>,
        limit: usize,
    ) -> tantivy::Result<Vec<(Uuid, Uuid, u64, u64)>> {
        use tantivy::{DocSet, TERMINATED};
        let lo = unote(user, &after.unwrap_or(Uuid::nil()));
        let hi = unote(user, &until.unwrap_or(Uuid::max()));
        let mut counts: BTreeMap<Uuid, (Uuid, u64, u64)> = BTreeMap::new();
        let s = self.reader.searcher();
        for seg in s.segment_readers() {
            let inv = seg.inverted_index(self.f.unote)?;
            let range = inv.terms().range().le(hi);
            let range = match after {
                Some(_) => range.gt(lo),
                None => range.ge(lo),
            };
            let mut terms = range.into_stream()?;
            let ff = seg.fast_fields();
            let seg_vaults = Vaults::open(seg, self.f)?;
            let (ph, pl) = (ff.u64("ph")?, ff.u64("pl")?);
            let alive = seg.alive_bitset();
            let mut found = 0;
            while found < limit && terms.advance() {
                #[cfg(test)]
                self.notes_reads
                    .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                let note = Uuid::from_slice(&terms.key()[16..])
                    .map_err(|e| tantivy::TantivyError::InternalError(e.to_string()))?;
                let mut p =
                    inv.read_postings_from_terminfo(terms.value(), IndexRecordOption::Basic)?;
                let (mut live, mut first, mut digest) = (0, None, 0u64);
                let mut doc = p.doc();
                while doc != TERMINATED {
                    #[cfg(test)]
                    self.notes_reads
                        .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                    if alive.is_none_or(|a| a.is_alive(doc)) {
                        live += 1;
                        first.get_or_insert(doc);
                        // Every chunk doc has both (`doc`); a missing one
                        // reads 0, a digest mismatch the reconcile repairs.
                        let (h, l) = (ph.first(doc), pl.first(doc));
                        let point = Uuid::from_u64_pair(h.unwrap_or(0), l.unwrap_or(0));
                        digest = digest.wrapping_add(point_digest(&point));
                    }
                    doc = p.advance();
                }
                let Some(doc) = first else { continue };
                let Some(vault) = seg_vaults.of(doc)? else {
                    continue;
                };
                let e = counts.entry(note).or_insert((vault, 0, 0));
                e.1 += live;
                e.2 = e.2.wrapping_add(digest);
                found += 1;
            }
        }
        Ok(counts
            .into_iter()
            .take(limit)
            .map(|(n, (v, c, d))| (n, v, c, d))
            .collect())
    }

    /// The user's doc count and point digest over every note (the
    /// reconcile skips a user whose digest equals the app's).
    pub fn user_digest(&self, user: &Uuid) -> tantivy::Result<(u64, u64)> {
        Ok(self
            .note_digests(user, None, None, usize::MAX)?
            .iter()
            .fold((0, 0u64), |(c, d), (_, _, n, nd)| {
                (c + n, d.wrapping_add(*nd))
            }))
    }

    /// A failed lookup is an error, never "no marker": stamp 0 would let a
    /// stale batch or row apply as fresh (review L2).
    fn committed_marker(&self, user: &Uuid, note: &Uuid) -> tantivy::Result<Marker> {
        #[cfg(test)]
        if self
            .fail_marker_lookup
            .load(std::sync::atomic::Ordering::SeqCst)
        {
            return Err(tantivy::TantivyError::InternalError(
                "test: marker lookup".into(),
            ));
        }
        let s = self.reader.searcher();
        let mut m = Marker {
            stamp: 0,
            keep: None,
            committed: false,
        };
        let q = BooleanQuery::new(vec![
            self.f.must(self.f.mnote, note),
            self.f.must(self.f.muser, user),
        ]);
        for a in s.search(&q, &DocSetCollector)? {
            let ff = s.segment_reader(a.segment_ord).fast_fields();
            m.stamp = m.stamp.max(ff.u64("stamp")?.first(a.doc_id).unwrap_or(0));
            m.committed = ff.u64("mhaskeep")?.first(a.doc_id) == Some(1);
        }
        Ok(m)
    }

    /// Is `p` in the note's point set as of its marker?
    fn kept(&self, m: &Marker, (user, note): &(Uuid, Uuid), p: &Uuid) -> bool {
        if let Some(k) = &m.keep {
            return k.contains(p);
        }
        if !m.committed {
            return false;
        }
        let q = BooleanQuery::new(vec![
            self.f.must(self.f.mnote, note),
            self.f.must(self.f.muser, user),
            self.f.must(self.f.mkeep, p),
        ]);
        self.reader
            .searcher()
            .search(&q, &tantivy::collector::Count)
            .unwrap_or(0)
            > 0
    }

    fn indexed(&self, st: &State, user: &Uuid, p: &Uuid) -> bool {
        let key = (*user, *p);
        if st.pending.contains_key(&key) {
            return true;
        }
        if st.gone.contains(&key) {
            return false;
        }
        let q = BooleanQuery::new(vec![
            self.f.must(self.f.user, user),
            self.f.must(self.f.point, p),
        ]);
        self.reader
            .searcher()
            .search(&q, &tantivy::collector::Count)
            .unwrap_or(0)
            > 0
    }

    /// Committed (docs, tokens) of a user: one term lookup.
    #[cfg(any(test, feature = "harness"))]
    pub fn user_stats(&self, user: &Uuid) -> (u64, u64) {
        let t = stats_of(&self.reader.searcher(), self.f, user);
        (t.n, t.tokens)
    }

    /// Committed word-pair token total of a user.
    #[cfg(test)]
    pub fn user_pair_tokens(&self, user: &Uuid) -> u64 {
        stats_of(&self.reader.searcher(), self.f, user).pairs
    }

    /// Does a narrow scope drive this search (see `narrow_scope`)?
    #[cfg(test)]
    pub fn scope_drives(&self, user: &Uuid, vaults: &[Uuid], include: Option<&[Uuid]>) -> bool {
        let s = self.reader.searcher();
        let n = stats_of(&s, self.f, user).n;
        narrow_scope(&s, self.f, include, vaults, n)
            .unwrap()
            .is_some()
    }

    pub fn search(
        &self,
        user: &Uuid,
        vaults: &[Uuid],
        q: SearchTerms<'_>,
        include: Option<&[Uuid]>,
        exclude: &[Uuid],
        limit: usize,
    ) -> tantivy::Result<Vec<(Uuid, f32)>> {
        let f = self.f;
        let s = self.reader.searcher();
        if limit == 0 || include.is_some_and(|i| i.is_empty()) {
            return Ok(Vec::new());
        }
        // Only the user's own term postings are scored, as a pure union, so
        // Block-WAND skips every block that cannot reach the top `limit`.
        // The user-prefixed terms scope the search to one user. Vault, alive
        // and note filters are checked per offered doc: as zero-score Must
        // clauses they turned the union into an intersection (no pruning,
        // every matching doc scored) and rebuilt a bitset of the whole vault
        // per segment per search, O(tenant size) on a 2M-chunk tenant.
        let asked = q;
        let union = BooleanQuery::new(should_clauses(f, user, q));
        let totals = stats_of(&s, f, user);
        let n = totals.n;
        let stats = UserStats {
            s: &s,
            f,
            totals,
            rank: q.rank,
        };
        let avgs = stats.field_avgs(q);
        let q: Box<dyn Query> = match narrow_scope(&s, f, include, vaults, n)? {
            Some(scope) => Box::new(BooleanQuery::new(vec![
                (Occur::Must, Box::new(union) as Box<dyn Query>),
                (Occur::Must, Box::new(ConstScoreQuery::new(scope, 0.0))),
            ])),
            None => Box::new(union),
        };
        let w = q.weight(EnableScoring::enabled_from_statistics_provider(&stats, &s))?;
        let mut top = TopK::new(limit);
        for (ord, seg) in s.segment_readers().iter().enumerate() {
            let slack = block_max_slack(seg, &avgs)?;
            let bar = |t: Score| if t > 0.0 { t / slack } else { t };
            let seg_vaults = Vaults::open(seg, f)?;
            let allowed = seg_vaults.resolve(vaults)?;
            if Vaults::none_in(&allowed) {
                // Another tenant's segment (or none of the asked vaults):
                // skip its postings instead of scoring and refusing each doc.
                continue;
            }
            let alive = seg.alive_bitset();
            let inc = include.map(|ids| note_docs(seg, f, ids)).transpose()?;
            let exc = (!exclude.is_empty())
                .then(|| note_docs(seg, f, exclude))
                .transpose()?;
            let mut body = BodyMatch::open(seg, f, user, asked)?;
            let start = bar(top.threshold());
            let mut cb = |doc: DocId, score: Score| -> Score {
                #[cfg(test)]
                self.scored
                    .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                let keep = alive.is_none_or(|a| a.is_alive(doc))
                    && inc.as_ref().is_none_or(|b| b.contains(doc))
                    && !exc.as_ref().is_some_and(|b| b.contains(doc))
                    && seg_vaults.allows(&allowed, doc)
                    && body.as_mut().is_none_or(|b| b.holds(doc));
                if keep {
                    top.push(score, ord as u32, doc);
                }
                bar(top.threshold())
            };
            w.for_each_pruning(start, seg, &mut cb)?;
        }
        top.into_sorted()
            .into_iter()
            .map(|(score, ord, doc)| {
                let ff = s.segment_reader(ord).fast_fields();
                let hi = ff.u64("ph")?.first(doc).unwrap_or(0);
                let lo = ff.u64("pl")?.first(doc).unwrap_or(0);
                Ok((Uuid::from_u64_pair(hi, lo), score))
            })
            .collect()
    }

    /// The search as one BooleanQuery scored by `TopDocs` (no pruning): the
    /// oracle `search` is tested against.
    #[cfg(test)]
    pub fn search_reference(
        &self,
        user: &Uuid,
        vaults: &[Uuid],
        q: SearchTerms<'_>,
        include: Option<&[Uuid]>,
        exclude: &[Uuid],
        limit: usize,
    ) -> tantivy::Result<Vec<(Uuid, f32)>> {
        let f = self.f;
        let s = self.reader.searcher();
        let rank = q.rank;
        let should = should_clauses(f, user, q);
        let set = |field, ids: &[Uuid]| f.id_set(field, ids);
        let zero = |q: Box<dyn Query>| -> Box<dyn Query> { Box::new(ConstScoreQuery::new(q, 0.0)) };
        // The user-prefixed terms already scope the search to one user; the
        // zero-score user clause is a second guard if that prefix ever changes.
        let user_clause: Box<dyn Query> = Box::new(TermQuery::new(
            f.id_term(f.user, user),
            IndexRecordOption::Basic,
        ));
        let mut clauses: Vec<(Occur, Box<dyn Query>)> = vec![
            (Occur::Must, Box::new(BooleanQuery::new(should))),
            (Occur::Must, zero(set(f.vault, vaults))),
            (Occur::Must, zero(user_clause)),
        ];
        if f.tp.is_some() && !q.terms.is_empty() {
            let body = TermSetQuery::new(body_terms(f, user, q.terms));
            clauses.push((Occur::Must, zero(Box::new(body))));
        }
        if let Some(inc) = include {
            clauses.push((Occur::Must, zero(set(f.note, inc))));
        }
        if !exclude.is_empty() {
            clauses.push((Occur::MustNot, set(f.note, exclude)));
        }
        let q = BooleanQuery::new(clauses);
        let top = tantivy::collector::TopDocs::with_limit(limit).order_by_score();
        let stats = UserStats {
            s: &s,
            f,
            totals: stats_of(&s, f, user),
            rank,
        };
        let hits = s.search_with_statistics_provider(&q, &top, &stats)?;
        hits.into_iter()
            .map(|(score, a)| {
                let ff = s.segment_reader(a.segment_ord).fast_fields();
                let hi = ff.u64("ph")?.first(a.doc_id).unwrap_or(0);
                let lo = ff.u64("pl")?.first(a.doc_id).unwrap_or(0);
                Ok((Uuid::from_u64_pair(hi, lo), score))
            })
            .collect()
    }

    /// Every live chunk doc: (point, len, crc of its terms).
    #[cfg(any(test, feature = "harness"))]
    pub fn dump(&self) -> Vec<(Uuid, u64, u64)> {
        let s = self.reader.searcher();
        let mut out = Vec::new();
        for seg in s.segment_readers() {
            let ff = seg.fast_fields();
            let (ph, pl, len, crc) = (
                ff.u64("ph").unwrap(),
                ff.u64("pl").unwrap(),
                ff.u64("len").unwrap(),
                ff.u64("crc").unwrap(),
            );
            for doc in 0..seg.max_doc() {
                if seg.alive_bitset().is_some_and(|a| !a.is_alive(doc)) {
                    continue;
                }
                if let (Some(hi), Some(lo)) = (ph.first(doc), pl.first(doc)) {
                    out.push((
                        Uuid::from_u64_pair(hi, lo),
                        len.first(doc).unwrap(),
                        crc.first(doc).unwrap(),
                    ));
                }
            }
        }
        out
    }

    /// Live chunk docs of every user in the shard (their stats docs'
    /// `sdocs` summed) for /metrics: the maintained count, no index read.
    pub fn live_docs(&self) -> u64 {
        self.live.load(Relaxed).max(0) as u64
    }

    /// `live_docs` the slow way, for tests: one walk of every stats doc.
    #[cfg(test)]
    pub fn walk_live_docs(&self) -> u64 {
        self.walk_live()
    }

    /// Every user's stats doc `sdocs` summed: one read per user, so only at
    /// open (`Shard::live` keeps it from there). The one walk: the test
    /// counter sits here so any caller that walks per read is seen.
    fn walk_live(&self) -> u64 {
        #[cfg(test)]
        self.live_walks.fetch_add(1, Relaxed);
        let (s, f) = (self.reader.searcher(), self.f);
        let mut n = 0;
        for seg in s.segment_readers() {
            let (Ok(inv), Ok(sdocs)) =
                (seg.inverted_index(f.suser), seg.fast_fields().u64("sdocs"))
            else {
                continue;
            };
            let Ok(mut users) = inv.terms().stream() else {
                continue;
            };
            while users.advance() {
                let Ok(p) =
                    inv.read_postings_from_terminfo(users.value(), IndexRecordOption::Basic)
                else {
                    continue;
                };
                each_alive(seg, p, &mut |_, doc| n += sdocs.first(doc).unwrap_or(0));
            }
        }
        n
    }

    /// (segments, deleted docs) for /metrics.
    pub fn segment_stats(&self) -> (usize, u64) {
        let s = self.reader.searcher();
        let segs = s.segment_readers();
        (
            segs.len(),
            segs.iter().map(|x| x.num_deleted_docs() as u64).sum(),
        )
    }
}

/// A user's committed stats doc: live docs (N), body tokens (`t` + `tm`),
/// pair tokens.
#[derive(Clone, Copy, Default)]
struct UserTotals {
    n: u64,
    tokens: u64,
    pairs: u64,
}

fn stats_of(s: &Searcher, f: F, user: &Uuid) -> UserTotals {
    let mut out = UserTotals::default();
    for_each_doc(s, &f.id_term(f.suser, user), |seg, doc| {
        let ff = seg.fast_fields();
        // A gen 1 shard has no `stokens_p`: 0.
        let get = |name: &str| ff.u64(name).ok().and_then(|c| c.first(doc)).unwrap_or(0);
        out = UserTotals {
            n: get("sdocs"),
            tokens: get("stokens"),
            pairs: get("stokens_p"),
        };
    });
    out
}

/// The query's body terms, each once, in every field that holds a body.
fn body_terms(f: F, user: &Uuid, terms: &[u32]) -> Vec<Term> {
    let mut terms = terms.to_vec();
    terms.sort_unstable();
    terms.dedup();
    let in_field = |field, t| Term::from_field_text(field, &f.term_text(user, t));
    terms
        .iter()
        .flat_map(|&t| std::iter::once(in_field(f.t, t)).chain(f.tm.map(|tm| in_field(tm, t))))
        .collect()
}

/// Does a doc of one segment hold any of the query's body terms? Asked in
/// ascending doc order, so each posting list is walked once. A pair is
/// stored by its bucket (`pair_bucket`), so a doc can match a pair clause by
/// collision alone: without a word of the query it is no result.
struct BodyMatch(Vec<SegmentPostings>);

impl BodyMatch {
    /// None when no pair clause can match on its own.
    fn open(
        seg: &SegmentReader,
        f: F,
        user: &Uuid,
        q: SearchTerms<'_>,
    ) -> tantivy::Result<Option<Self>> {
        if f.tp.is_none() || q.terms.is_empty() || q.pairs.clauses().is_empty() {
            return Ok(None);
        }
        let mut lists = Vec::new();
        for t in body_terms(f, user, q.terms) {
            let inv = seg.inverted_index(t.field())?;
            lists.extend(inv.read_postings(&t, IndexRecordOption::Basic)?);
        }
        Ok(Some(BodyMatch(lists)))
    }

    fn holds(&mut self, doc: DocId) -> bool {
        use tantivy::DocSet;
        self.0
            .iter_mut()
            .any(|p| p.doc() == doc || (p.doc() < doc && p.seek(doc) == doc))
    }
}

/// The scored Should clauses of a search: each distinct body term in `t`
/// and `tm` (a doc holds its body in exactly one, so nothing counts twice),
/// then each pair clause in `tp` boosted by its weight. Every clause is a `TermQuery` (a boost keeps
/// it one), so Block-WAND still prunes the union.
fn should_clauses(f: F, user: &Uuid, q: SearchTerms<'_>) -> Vec<(Occur, Box<dyn Query>)> {
    let SearchTerms { terms, pairs, .. } = q;
    let scored =
        |t: Term| -> Box<dyn Query> { Box::new(TermQuery::new(t, IndexRecordOption::WithFreqs)) };
    let body = body_terms(f, user, terms)
        .into_iter()
        .map(|t| (Occur::Should, scored(t)));
    // A gen 1 shard has no pair field: its search is the body terms alone.
    let clauses = if f.tp.is_some() {
        pairs.clauses()
    } else {
        Vec::new()
    };
    let pairs = clauses.into_iter().filter_map(|(t, w)| {
        let t = Term::from_field_text(f.tp?, &f.term_text(user, t));
        let q: Box<dyn Query> = Box::new(BoostQuery::new(scored(t), w));
        Some((Occur::Should, q))
    });
    body.chain(pairs).collect()
}

/// Tantivy's BM25 constants (private in `tantivy::query::bm25`; the test
/// `bm25_constants_match_tantivy` fails if an upgrade changes them).
pub(crate) const BM25_K1: Score = 1.2;
pub(crate) const BM25_B: Score = 0.75;

/// How far a block's stored max score can undershoot its real max for this
/// search, as a factor (>= 1) to divide the Block-WAND bar by.
///
/// Tantivy stores per block the (length, tf) pair that maximises BM25 under
/// the segment's own average length (its tokens over its max_doc), and
/// rescores only that pair at query time. Our scorer uses the user's
/// average length, so another doc of the block can outscore the stored
/// pair and Block-WAND skips it (query x019 in the 200-filler eval lost
/// its rank-40 doc). With m = K1 * (1 - B + B * len / avg) / tf, a doc's
/// tf factor is 1 / (1 + m). Changing avg from the segment's to the user's
/// (a = segment avg / user avg) moves m by at most K1 * (1 - B) * |1 - a|
/// against the stored pair (tf >= 1), so every doc of the block scores at
/// most (1 + K1 * (1 - B) * |1 - a|) times the stored pair's score: at most
/// 1.3 while the user's docs are longer than the segment's average. The
/// bound holds per term, so it holds for their sum. The small extra margin
/// covers f32 rounding in Tantivy's argmax.
///
/// Per field: each scored field has its own segment average and its own
/// average at query time (`UserStats::field_avgs`). A boost scales a term's
/// stored and real scores alike. The bound holds per term, so the largest
/// field's bound holds for the sum.
fn block_max_slack(seg: &SegmentReader, avgs: &[(Field, Score)]) -> tantivy::Result<Score> {
    let docs = seg.max_doc();
    if docs == 0 {
        return Ok(1.0);
    }
    let mut worst: Score = 1.0;
    for &(field, user_avg) in avgs {
        // Exactly the average `FieldSerializer::create` computed at write time.
        let seg_avg = seg.inverted_index(field)?.total_num_tokens() as Score / docs as Score;
        let slack = (1.0 + BM25_K1 * (1.0 - BM25_B) * (1.0 - seg_avg / user_avg).abs()) * 1.0001;
        worst = worst.max(if slack.is_finite() {
            slack
        } else {
            Score::INFINITY
        });
    }
    Ok(worst)
}

/// The scope that drives a search, if it is narrow. Block-WAND's bar only
/// rises from docs the filter keeps, so a narrow scope (a few notes, or a
/// small vault of a big tenant) never raises it and the union scores every
/// tenant doc holding a query term. There the scope drives the search
/// instead: cost O(scope), not O(tenant). But the scope path scores every
/// in-scope doc holding a term (no pruning), so a wider scope keeps
/// Block-WAND. The per-doc checks in `search` still run on every doc.
fn narrow_scope(
    s: &Searcher,
    f: F,
    include: Option<&[Uuid]>,
    vaults: &[Uuid],
    n: u64,
) -> tantivy::Result<Option<Box<dyn Query>>> {
    Ok(match include {
        Some(ids) if few_docs(s, f, f.note, ids, n)? => Some(f.id_set(f.note, ids)),
        Some(_) => None,
        None if few_docs(s, f, f.vault, vaults, n)? => Some(f.id_set(f.vault, vaults)),
        None => None,
    })
}

/// A scope drives the search only while it holds under 1 / NARROW_DIV of
/// the user's docs (bigtenant A/B: a 4-note include scoped p95 111 -> 32 ms,
/// a 10k-note include, 5% of the docs, scoped about 100 -> 159 ms).
const NARROW_DIV: u64 = 64;

/// Do the docs holding any of `ids` in `field` number under 1 / NARROW_DIV
/// of the user's `n` docs? Deleted docs count until merged (a heuristic,
/// not a filter); stops at the bar, so a long id list costs at most one
/// term lookup per id per segment.
fn few_docs(s: &Searcher, f: F, field: Field, ids: &[Uuid], n: u64) -> tantivy::Result<bool> {
    let bar = n / NARROW_DIV;
    let mut docs = 0u64;
    for seg in s.segment_readers() {
        let inv = seg.inverted_index(field)?;
        for v in ids {
            docs += u64::from(inv.doc_freq(&f.id_term(field, v))?);
            if docs >= bar {
                return Ok(false);
            }
        }
    }
    Ok(true)
}

/// The docs of `seg` in any of `notes` (cost: those notes' chunks, plus a
/// zeroed bitset of max_doc / 8 bytes, as `TermSetQuery` also allocates).
fn note_docs(seg: &SegmentReader, f: F, notes: &[Uuid]) -> tantivy::Result<BitSet> {
    use tantivy::{DocSet, TERMINATED};
    let mut out = BitSet::with_max_value(seg.max_doc());
    let inv = seg.inverted_index(f.note)?;
    for n in notes {
        let term = f.id_term(f.note, n);
        if let Some(mut p) = inv.read_postings(&term, IndexRecordOption::Basic)? {
            let mut doc = p.doc();
            while doc != TERMINATED {
                out.insert(doc);
                doc = p.advance();
            }
        }
    }
    Ok(out)
}

/// The best `k` (score, segment, doc) seen so far. Ties keep the lower doc
/// address, as `TopDocs` does.
struct TopK {
    k: usize,
    heap: std::collections::BinaryHeap<Worst>,
}

/// Heap order: the greatest entry is the worst hit (lowest score, then
/// highest address), so the heap's top is the one to evict.
#[derive(PartialEq)]
struct Worst(Score, u32, DocId);

impl Eq for Worst {}

impl Ord for Worst {
    fn cmp(&self, o: &Self) -> std::cmp::Ordering {
        o.0.total_cmp(&self.0)
            .then((self.1, self.2).cmp(&(o.1, o.2)))
    }
}

impl PartialOrd for Worst {
    fn partial_cmp(&self, o: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(o))
    }
}

impl TopK {
    fn new(k: usize) -> TopK {
        TopK {
            k,
            heap: std::collections::BinaryHeap::with_capacity(k + 1),
        }
    }

    fn push(&mut self, score: Score, ord: u32, doc: DocId) {
        let e = Worst(score, ord, doc);
        if self.heap.len() < self.k {
            self.heap.push(e);
        } else if self.heap.peek().is_some_and(|w| e < *w) {
            self.heap.pop();
            self.heap.push(e);
        }
    }

    /// The score a doc must beat to enter (Block-WAND skips the rest).
    fn threshold(&self) -> Score {
        match self.heap.peek() {
            Some(w) if self.heap.len() == self.k => w.0,
            _ => Score::MIN,
        }
    }

    /// Best first.
    fn into_sorted(self) -> Vec<(Score, u32, DocId)> {
        self.heap
            .into_sorted_vec()
            .into_iter()
            .map(|Worst(s, o, d)| (s, o, d))
            .collect()
    }
}

/// Calls `f` for every live doc holding `term`.
fn for_each_doc(s: &Searcher, term: &Term, mut f: impl FnMut(&SegmentReader, DocId)) {
    for seg in s.segment_readers() {
        let Ok(inv) = seg.inverted_index(term.field()) else {
            continue;
        };
        let Ok(Some(p)) = inv.read_postings(term, IndexRecordOption::Basic) else {
            continue;
        };
        each_alive(seg, p, &mut f);
    }
}

/// Calls `f` for every doc of one postings list in `seg` that is not
/// deleted: the walk `for_each_doc` and `Shard::walk_live` share.
fn each_alive(
    seg: &SegmentReader,
    mut p: tantivy::postings::SegmentPostings,
    f: &mut impl FnMut(&SegmentReader, DocId),
) {
    use tantivy::{DocSet, TERMINATED};
    let alive = seg.alive_bitset();
    let mut doc = p.doc();
    while doc != TERMINATED {
        if alive.is_none_or(|a| a.is_alive(doc)) {
            f(seg, doc);
        }
        doc = p.advance();
    }
}

/// BM25 over the asking user's own docs: N and the average doc length come
/// from the user's stats doc, document frequency from the user-prefixed
/// term. Tantivy's `doc_freq` still counts deleted docs until their segment
/// merges, so it is clamped to N (an idf over a df above N would go NaN).
/// The pair field `tp` averages the user's pair tokens per doc, the body
/// fields its body tokens,
/// stretched (`tokens_of`). `t` and `tm` are one body over the user's whole
/// corpus: a term's document frequency counts both, so they share one IDF.
struct UserStats<'a> {
    s: &'a Searcher,
    f: F,
    totals: UserTotals,
    rank: Rank,
}

impl UserStats<'_> {
    /// Each field search `q` scores and the average length Tantivy
    /// normalizes it by, computed as `Bm25Weight::for_terms` does (for the
    /// Block-WAND slack). A field whose average is 0 holds no token of this
    /// user, so none of the user-prefixed query terms has a posting there
    /// (and its slack would be infinite: no pruning).
    fn field_avgs(&self, q: SearchTerms<'_>) -> Vec<(Field, Score)> {
        let f = self.f;
        let n = self.totals.n.max(1) as Score;
        let pairs = f.tp.filter(|_| !q.pairs.clauses().is_empty());
        [Some(f.t), f.tm, pairs]
            .into_iter()
            .flatten()
            .map(|field| (field, self.tokens_of(field) as Score / n))
            .filter(|&(_, avg)| avg > 0.0)
            .collect()
    }

    /// A stretch `s` of the average turns the length term into
    /// `(1 - B) + (B / s) * len / avg`: the slope of b = B / s, but the
    /// intercept stays 1 - B. Exactly a lower b would also need K1 scaled by
    /// (1 - b) / (1 - B), and Tantivy's K1 is private. `m` (merged, `tm`)
    /// and `m_body` (unmerged, `t`) both stretch the user's real average.
    fn tokens_of(&self, field: Field) -> u64 {
        let f = self.f;
        let stretched = |s: Score| (self.totals.tokens as f64 * s as f64).ceil() as u64;
        if Some(field) == f.tp {
            self.totals.pairs
        } else if Some(field) == f.tm {
            stretched(self.rank.m)
        } else {
            stretched(self.rank.m_body)
        }
    }
}

impl Bm25StatisticsProvider for UserStats<'_> {
    fn total_num_tokens(&self, field: Field) -> tantivy::Result<u64> {
        Ok(self.tokens_of(field))
    }
    fn total_num_docs(&self) -> tantivy::Result<u64> {
        Ok(self.totals.n.max(1))
    }
    fn doc_freq(&self, term: &Term) -> tantivy::Result<u64> {
        let n = self.totals.n.max(1);
        let field = term.field();
        let df = match self.f.tm {
            Some(tm) if field == self.f.t || field == tm => {
                let text = std::str::from_utf8(term.serialized_value_bytes()).unwrap_or_default();
                self.s.doc_freq(&Term::from_field_text(self.f.t, text))?
                    + self.s.doc_freq(&Term::from_field_text(tm, text))?
            }
            _ => self.s.doc_freq(term)?,
        };
        Ok(df.min(n))
    }
}

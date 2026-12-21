//! Shard unit and property tests (no Postgres): out-of-order apply, crash
//! and reopen, maintained per-user stats, user-scoped deletes, tombstones,
//! marker expiry and the purge.

use crate::budget::WriterBudget;
use crate::pool::WriterPool;
use crate::row::Row;
use crate::shard::{
    fnv, id, point_digest, shard_of, Applied, BulkNote, Pairs, Rank, SearchTerms, Shard,
    BULK_MAX_AGE_S, MARKER_HOLD_S,
};
use rand::rngs::StdRng;
use rand::{Rng, SeedableRng};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::path::Path;
use uuid::Uuid;

const MB: WriterBudget = WriterBudget::MIN;
const TTL: u64 = 30 * 86_400;
const NOW: u64 = 1_800_000_000;

/// A scratch index dir, in RAM when the host has /dev/shm: every shard
/// commit fsyncs, which on a disk-backed tmp made the property run minutes long.
pub fn tmp() -> tempfile::TempDir {
    let shm = std::path::Path::new("/dev/shm");
    if shm.is_dir() {
        tempfile::tempdir_in(shm)
    } else {
        tempfile::tempdir()
    }
    .unwrap()
}

fn u(n: u64) -> Uuid {
    Uuid::from_u64_pair(0xabc, n)
}

fn terms_of(p: &Uuid) -> Vec<u8> {
    let h = fnv(p.as_bytes());
    kwfeed::pack((0..3 + h % 5).map(|i| ((h >> (i * 3)) as u32 % 40, 1 + (i as u32 % 3))))
}

/// A feed column in generation `gen`'s format (kwfeed v1 for gen 1, v2
/// from `kwfeed::V2_FROM_GEN` on) holding `entries` as body terms.
pub fn col(gen: i16, entries: &[(u32, u32)]) -> Vec<u8> {
    if gen < kwfeed::V2_FROM_GEN {
        kwfeed::pack(entries.iter().copied())
    } else {
        kwfeed::pack_v2(false, entries.iter().copied(), [])
    }
}

/// `r` as a row of generation `gen`, its terms in that generation's format.
fn to_gen(r: &mut Row, gen: i16) {
    r.gen = gen;
    r.terms = r
        .terms
        .take()
        .map(|t| col(gen, &kwfeed::unpack(&t).unwrap()));
}

fn len_of(terms: &[u8]) -> u64 {
    kwfeed::unpack(terms)
        .unwrap()
        .iter()
        .map(|p| p.1 as u64)
        .sum()
}

struct Rows {
    seq: i64,
    out: Vec<Row>,
}

impl Rows {
    fn new() -> Rows {
        Rows {
            seq: 0,
            out: Vec::new(),
        }
    }
    #[allow(clippy::too_many_arguments)]
    fn push(
        &mut self,
        xid: u64,
        xmax: u64,
        user: Uuid,
        op: i16,
        vault: Option<Uuid>,
        note: Option<Uuid>,
        point: Option<Uuid>,
        stamp: i64,
        keep: Option<Vec<Uuid>>,
    ) {
        self.seq += 1;
        let terms = (op == kwfeed::UPSERT).then(|| terms_of(&point.unwrap()));
        self.out.push(Row {
            seq: self.seq,
            xid,
            xmax,
            user,
            gen: 1,
            op,
            vault,
            note,
            point,
            stamp,
            terms,
            keep,
        });
    }
}

fn apply_all(s: &Shard, rows: &[Row]) {
    let refs: Vec<&Row> = rows.iter().collect();
    s.apply(&refs, MB, NOW).unwrap();
    let last = rows
        .iter()
        .map(|r| (r.xid, r.seq))
        .max()
        .unwrap_or_default();
    s.commit(last, 0, NOW, TTL).unwrap();
}

fn points(s: &Shard) -> HashSet<Uuid> {
    s.dump().into_iter().map(|d| d.0).collect()
}

fn hits(s: &Shard, user: &Uuid, vault: &Uuid, terms: &[u32]) -> Vec<(Uuid, f32)> {
    s.search(user, &[*vault], SearchTerms::terms(terms), None, &[], 100)
        .unwrap()
}

// Task 4a: the exact 2-point-loss sequence from the POC crash run. Pass A
// (stamp 1) commits FIRST but holds the HIGHER xid; pass B (stamp 2) keeps
// A's chunk K unchanged, so B writes no row for K. xid order applies B,
// then A: A is stale, but K is in B's keep set and not indexed, so A's
// upsert of K must still land. The old "skip any older stamp" rule lost K.
#[test]
fn stale_pass_fills_a_point_the_newer_pass_kept() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (user, vault, note) = (u(1), u(2), u(3));
    let (k, x, y) = (u(10), u(11), u(12));
    let mut r = Rows::new();
    // B: lower xid, stamp 2.
    r.push(
        10,
        30,
        user,
        kwfeed::DELETE_NOTE_EXCEPT,
        Some(vault),
        Some(note),
        None,
        2,
        Some(vec![k, y]),
    );
    r.push(
        10,
        30,
        user,
        kwfeed::UPSERT,
        Some(vault),
        Some(note),
        Some(y),
        2,
        None,
    );
    // A: higher xid, stamp 1, committed first.
    r.push(
        20,
        30,
        user,
        kwfeed::DELETE_NOTE_EXCEPT,
        Some(vault),
        Some(note),
        None,
        1,
        Some(vec![k, x]),
    );
    r.push(
        20,
        30,
        user,
        kwfeed::UPSERT,
        Some(vault),
        Some(note),
        Some(k),
        1,
        None,
    );
    r.push(
        20,
        30,
        user,
        kwfeed::UPSERT,
        Some(vault),
        Some(note),
        Some(x),
        1,
        None,
    );
    apply_all(&s, &r.out);
    assert_eq!(points(&s), HashSet::from([k, y]));
}

// A vault or user delete between a newer pass and a stale one (same round,
// same shard) must not forget the newer pass's uncommitted marker: the POC
// cleared every marker there, so the stale pass read the older committed
// marker, applied as fresh and deleted the newer pass's points (property
// test, seed 1130 of 3000).
#[test]
fn a_vault_delete_between_passes_keeps_the_newer_marker() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (user, vault, note, other_vault) = (u(1), u(2), u(3), u(4));
    let (old, a, b) = (u(10), u(11), u(12));
    let mut r = Rows::new();
    r.push(
        1,
        2,
        user,
        kwfeed::DELETE_NOTE_EXCEPT,
        Some(vault),
        Some(note),
        None,
        1,
        Some(vec![old]),
    );
    r.push(
        1,
        2,
        user,
        kwfeed::UPSERT,
        Some(vault),
        Some(note),
        Some(old),
        1,
        None,
    );
    apply_all(&s, &r.out);
    let mut r = Rows {
        seq: 10,
        out: vec![],
    };
    // Stamp 3 took the lower xid; stamp 2 committed before it.
    r.push(
        5,
        9,
        user,
        kwfeed::DELETE_NOTE_EXCEPT,
        Some(vault),
        Some(note),
        None,
        3,
        Some(vec![a, b]),
    );
    r.push(
        5,
        9,
        user,
        kwfeed::UPSERT,
        Some(vault),
        Some(note),
        Some(a),
        3,
        None,
    );
    r.push(
        5,
        9,
        user,
        kwfeed::UPSERT,
        Some(vault),
        Some(note),
        Some(b),
        3,
        None,
    );
    r.push(
        6,
        9,
        user,
        kwfeed::DELETE_VAULT,
        Some(other_vault),
        None,
        None,
        0,
        None,
    );
    r.push(
        8,
        9,
        user,
        kwfeed::DELETE_NOTE_EXCEPT,
        Some(vault),
        Some(note),
        None,
        2,
        Some(vec![old]),
    );
    apply_all(&s, &r.out);
    assert_eq!(points(&s), HashSet::from([a, b]));
}

// Review #1 guard: an upsert at the marker's stamp for a point outside that
// pass's keep set (a keep set read before a newer pass committed) is dropped,
// never indexed.
#[test]
fn an_upsert_outside_its_passs_keep_set_is_dropped() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (user, vault, note, kept, stray) = (u(1), u(2), u(3), u(10), u(11));
    let mut r = Rows::new();
    r.push(
        1,
        2,
        user,
        kwfeed::DELETE_NOTE_EXCEPT,
        Some(vault),
        Some(note),
        None,
        2,
        Some(vec![kept]),
    );
    r.push(
        1,
        2,
        user,
        kwfeed::UPSERT,
        Some(vault),
        Some(note),
        Some(kept),
        2,
        None,
    );
    r.push(
        1,
        2,
        user,
        kwfeed::UPSERT,
        Some(vault),
        Some(note),
        Some(stray),
        2,
        None,
    );
    apply_all(&s, &r.out);
    assert_eq!(points(&s), HashSet::from([kept]));
    // Also against the committed marker in a later round.
    let mut r = Rows {
        seq: 10,
        out: vec![],
    };
    r.push(
        3,
        4,
        user,
        kwfeed::UPSERT,
        Some(vault),
        Some(note),
        Some(stray),
        2,
        None,
    );
    apply_all(&s, &r.out);
    assert_eq!(points(&s), HashSet::from([kept]));
}

// Review #11: an unreadable commit payload fails the open instead of
// resetting the cursor and dropping every tombstone.
#[test]
fn an_unreadable_payload_fails_the_open() {
    let dir = tmp();
    {
        let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
        let mut r = Rows::new();
        r.push(1, 2, u(1), kwfeed::DELETE_USER, None, None, None, 0, None);
        apply_all(&s, &r.out);
    }
    let meta = dir.path().join("meta.json");
    let text = std::fs::read_to_string(&meta).unwrap();
    let mut v: serde_json::Value = serde_json::from_str(&text).unwrap();
    v["payload"] = serde_json::json!("{not json");
    std::fs::write(&meta, v.to_string()).unwrap();
    assert!(Shard::open(dir.path(), WriterPool::unbounded()).is_err());
}

// Review N2: a malformed row (ragged terms, a note op without its note) is
// skipped and counted; the rows around it still apply and apply returns Ok.
#[test]
fn a_malformed_row_is_skipped_not_fatal() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (user, vault) = (u(1), u(2));
    let mut r = Rows::new();
    r.push(
        1,
        2,
        user,
        kwfeed::UPSERT,
        Some(vault),
        Some(u(3)),
        Some(u(10)),
        1,
        None,
    );
    r.push(
        1,
        2,
        user,
        kwfeed::UPSERT,
        Some(vault),
        Some(u(4)),
        Some(u(11)),
        1,
        None,
    );
    r.out[1].terms = Some(vec![1, 2, 3]); // not a multiple of 8
    r.push(
        1,
        2,
        user,
        kwfeed::DELETE_NOTE,
        Some(vault),
        None,
        None,
        1,
        None,
    );
    r.push(
        1,
        2,
        user,
        kwfeed::UPSERT,
        Some(vault),
        Some(u(5)),
        Some(u(12)),
        1,
        None,
    );
    let refs: Vec<&Row> = r.out.iter().collect();
    let a = s.apply(&refs, MB, NOW).unwrap();
    assert_eq!(a.skipped_malformed, 2);
    s.commit((1, 4), 0, NOW, TTL).unwrap();
    assert_eq!(points(&s), HashSet::from([u(10), u(12)]));
}

// Task 4c: two users whose 32-bit dims collide in one shard. Each user's
// document frequency, and so each score, is unchanged by the other.
#[test]
fn colliding_dims_of_two_users_do_not_mix() {
    let a = u(100);
    let b = (101..)
        .map(u)
        .find(|b| shard_of(b) == shard_of(&a))
        .unwrap();
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (va, vb) = (u(200), u(201));
    let mut r = Rows::new();
    for i in 0..5u64 {
        let p = Uuid::from_u64_pair(1, i);
        r.push(
            1,
            2,
            a,
            kwfeed::UPSERT,
            Some(va),
            Some(u(300 + i)),
            Some(p),
            1,
            None,
        );
    }
    apply_all(&s, &r.out);
    let dims: Vec<u32> = kwfeed::unpack(&terms_of(&Uuid::from_u64_pair(1, 0)))
        .unwrap()
        .iter()
        .map(|p| p.0)
        .collect();
    let before = hits(&s, &a, &va, &dims);
    assert!(!before.is_empty());
    // B floods the same dims in the same shard.
    let mut r = Rows::new();
    r.seq = 100;
    for i in 0..200u64 {
        let p = Uuid::from_u64_pair(1, i); // same terms as A's points
        let mut row = Row {
            seq: 0,
            xid: 5,
            xmax: 6,
            user: b,
            gen: 1,
            op: kwfeed::UPSERT,
            vault: Some(vb),
            note: Some(u(900 + i)),
            point: Some(Uuid::from_u64_pair(2, i)),
            stamp: 1,
            terms: Some(terms_of(&p)),
            keep: None,
        };
        r.seq += 1;
        row.seq = r.seq;
        r.out.push(row);
    }
    apply_all(&s, &r.out);
    assert_eq!(hits(&s, &a, &va, &dims), before);
    assert!(
        hits(&s, &a, &vb, &dims).is_empty(),
        "A naming B's vault gets nothing"
    );
    assert_eq!(hits(&s, &b, &vb, &dims).len(), 100);
}

// Security F7: a row for user B that names user A's vault, note or point
// deletes nothing of A's.
#[test]
fn deletes_are_scoped_by_user() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (a, b, va, na, pa) = (u(1), u(2), u(3), u(4), u(5));
    let mut r = Rows::new();
    r.push(
        1,
        2,
        a,
        kwfeed::UPSERT,
        Some(va),
        Some(na),
        Some(pa),
        1,
        None,
    );
    apply_all(&s, &r.out);
    let mut r = Rows {
        seq: 10,
        out: vec![],
    };
    r.push(
        3,
        4,
        b,
        kwfeed::DELETE_POINTS,
        None,
        None,
        Some(pa),
        0,
        None,
    );
    r.push(
        3,
        4,
        b,
        kwfeed::DELETE_POINTS,
        Some(va),
        Some(na),
        Some(pa),
        9,
        None,
    );
    r.push(
        3,
        4,
        b,
        kwfeed::DELETE_NOTE,
        Some(va),
        Some(na),
        None,
        9,
        None,
    );
    r.push(
        3,
        4,
        b,
        kwfeed::DELETE_NOTE_EXCEPT,
        Some(va),
        Some(na),
        None,
        10,
        Some(vec![]),
    );
    r.push(3, 4, b, kwfeed::DELETE_VAULT, Some(va), None, None, 0, None);
    apply_all(&s, &r.out);
    assert_eq!(points(&s), HashSet::from([pa]));
    assert_eq!(s.user_stats(&a), (1, len_of(&terms_of(&pa))));
}

// /metrics reads every shard's live doc count on each scrape: it must be a
// maintained number, not a walk of every user's stats doc (O(users) per
// scrape, ~1M term and postings reads at 1M users). It stays exact through
// edits, a user delete, a vault delete and a reopen.
#[test]
fn live_docs_is_maintained_not_walked_per_read() {
    use std::sync::atomic::Ordering::Relaxed;
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let walks = s.live_walks.load(Relaxed);
    let (a, b, va, vb, na, nb) = (u(1), u(2), u(3), u(4), u(5), u(6));
    let (pa1, pa2, pb) = (u(7), u(8), u(9));
    let mut r = Rows::new();
    for p in [pa1, pa2] {
        r.push(
            1,
            2,
            a,
            kwfeed::UPSERT,
            Some(va),
            Some(na),
            Some(p),
            1,
            None,
        );
    }
    r.push(
        1,
        2,
        b,
        kwfeed::UPSERT,
        Some(vb),
        Some(nb),
        Some(pb),
        1,
        None,
    );
    apply_all(&s, &r.out);
    for _ in 0..3 {
        assert_eq!(s.live_docs(), 3);
    }
    let mut r = Rows {
        seq: 10,
        out: vec![],
    };
    r.push(3, 4, b, kwfeed::DELETE_USER, None, None, None, 0, None);
    apply_all(&s, &r.out);
    assert_eq!(s.live_docs(), 2);
    let mut r = Rows {
        seq: 20,
        out: vec![],
    };
    r.push(5, 6, a, kwfeed::DELETE_VAULT, Some(va), None, None, 0, None);
    apply_all(&s, &r.out);
    assert_eq!(s.live_docs(), 0);
    assert_eq!(
        s.live_walks.load(Relaxed),
        walks,
        "a live_docs read walked every user's stats doc"
    );
    drop(s);
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    assert_eq!(s.live_docs(), 0);
}

// A late upsert (higher xid, committed before the delete) never brings a
// deleted user or vault back, also after a reopen; tombstones expire after
// their TTL (F12).
#[test]
fn tombstones_drop_late_upserts_and_expire() {
    let dir = tmp();
    let (a, va, vb) = (u(1), u(2), u(3));
    {
        let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
        let mut r = Rows::new();
        r.push(
            1,
            2,
            a,
            kwfeed::UPSERT,
            Some(vb),
            Some(u(5)),
            Some(u(6)),
            1,
            None,
        );
        r.push(2, 3, a, kwfeed::DELETE_VAULT, Some(vb), None, None, 0, None);
        r.push(
            3,
            4,
            a,
            kwfeed::UPSERT,
            Some(vb),
            Some(u(5)),
            Some(u(7)),
            2,
            None,
        );
        r.push(4, 5, a, kwfeed::DELETE_USER, None, None, None, 0, None);
        apply_all(&s, &r.out);
    }
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let mut r = Rows {
        seq: 10,
        out: vec![],
    };
    r.push(
        5,
        6,
        a,
        kwfeed::UPSERT,
        Some(va),
        Some(u(8)),
        Some(u(9)),
        1,
        None,
    );
    apply_all(&s, &r.out);
    assert!(points(&s).is_empty());
    assert_eq!(s.user_stats(&a), (0, 0));
    // TTL passes: the next commit forgets the account ever existed.
    let mut r = Rows {
        seq: 20,
        out: vec![],
    };
    r.push(
        6,
        7,
        u(50),
        kwfeed::UPSERT,
        Some(u(51)),
        Some(u(52)),
        Some(u(53)),
        1,
        None,
    );
    let refs: Vec<&Row> = r.out.iter().collect();
    s.apply(&refs, MB, NOW).unwrap();
    s.commit((6, 21), 0, NOW + TTL + 1, TTL).unwrap();
    let st = s.state.lock().unwrap();
    assert!(st.meta.tomb_users.is_empty() && st.meta.tomb_vaults.is_empty());
}

// Task 4g: a marker lives only until every row below its snapshot's xmax is
// applied, so the marker set tracks notes in flight, not the corpus.
#[test]
fn markers_expire_once_the_watermark_passes() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let mut r = Rows::new();
    r.push(
        10,
        15,
        u(1),
        kwfeed::DELETE_NOTE_EXCEPT,
        Some(u(2)),
        Some(u(3)),
        None,
        1,
        Some(vec![u(4)]),
    );
    r.push(
        10,
        15,
        u(1),
        kwfeed::UPSERT,
        Some(u(2)),
        Some(u(3)),
        Some(u(4)),
        1,
        None,
    );
    let refs: Vec<&Row> = r.out.iter().collect();
    s.apply(&refs, MB, NOW).unwrap();
    s.commit((10, 2), 12, NOW, TTL).unwrap();
    let markers = |s: &Shard| {
        s.reader
            .searcher()
            .doc_freq(&s.f.id_term(s.f.mnote, &u(3)))
            .unwrap()
    };
    assert_eq!(
        markers(&s),
        1,
        "kept while rows below xmax 15 may still arrive"
    );
    let mut r = Rows {
        seq: 5,
        out: vec![],
    };
    r.push(
        16,
        17,
        u(9),
        kwfeed::UPSERT,
        Some(u(8)),
        Some(u(7)),
        Some(u(6)),
        1,
        None,
    );
    let refs: Vec<&Row> = r.out.iter().collect();
    s.apply(&refs, MB, NOW).unwrap();
    s.commit((16, 6), 16, NOW, TTL).unwrap();
    assert_eq!(
        markers(&s),
        1,
        "past the watermark but held for the bulk window (MARKER_HOLD_S)"
    );
    let later = NOW + MARKER_HOLD_S;
    let mut r = Rows {
        seq: 6,
        out: vec![],
    };
    r.push(
        18,
        19,
        u(9),
        kwfeed::UPSERT,
        Some(u(8)),
        Some(u(7)),
        Some(u(5)),
        2,
        None,
    );
    let refs: Vec<&Row> = r.out.iter().collect();
    s.apply(&refs, MB, later).unwrap();
    s.commit((18, 7), 18, later, TTL).unwrap();
    assert!(s.purge(MB).unwrap());
    s.commit((18, 7), 18, later, TTL).unwrap();
    assert_eq!(markers(&s), 0);
    assert_eq!(points(&s), HashSet::from([u(4), u(5), u(6)]));
}

/// Every term of every field in every live segment, as strings/bytes, and
/// whether every segment file on disk belongs to a live segment.
fn segment_terms_and_orphans(dir: &Path) -> (Vec<Vec<u8>>, Vec<String>) {
    let s = Shard::open(dir, WriterPool::unbounded()).unwrap();
    let searcher = s.reader.searcher();
    let mut terms = Vec::new();
    let mut live = HashSet::new();
    for seg in searcher.segment_readers() {
        live.insert(seg.segment_id().uuid_string());
        for (field, _) in s.index.schema().fields() {
            let inv = seg.inverted_index(field).unwrap();
            let mut st = inv.terms().stream().unwrap();
            while st.advance() {
                terms.push(st.key().to_vec());
            }
        }
    }
    let orphans = std::fs::read_dir(dir)
        .unwrap()
        .filter_map(|e| e.ok()?.file_name().into_string().ok())
        .filter(|n| n.len() > 32 && n.as_bytes()[..32].iter().all(u8::is_ascii_hexdigit))
        .filter(|n| !live.contains(&n[..32]))
        .collect();
    (terms, orphans)
}

// Security F1: after delete_user and the purge, the user's id prefix is in
// no term dictionary of any segment, and no file of a merged-away segment
// is left on disk.
#[test]
fn purge_removes_a_deleted_users_terms_from_disk() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (gone, kept) = (u(1), u(2));
    for round in 0..3u64 {
        let mut r = Rows {
            seq: (round * 100) as i64,
            out: vec![],
        };
        for i in 0..20u64 {
            for user in [gone, kept] {
                r.push(
                    round + 1,
                    round + 2,
                    user,
                    kwfeed::UPSERT,
                    Some(Uuid::from_u64_pair(user.as_u64_pair().1, 9)),
                    Some(Uuid::from_u64_pair(user.as_u64_pair().1, i)),
                    Some(Uuid::from_u128(
                        fnv(&[round as u8, i as u8, user.as_u64_pair().1 as u8]) as u128,
                    )),
                    1,
                    None,
                );
            }
        }
        apply_all(&s, &r.out); // one segment per round
    }
    let f = s.f;
    let has = |terms: &[Vec<u8>]| holds_user(f, terms, &gone);
    assert!(has(&segment_terms_and_orphans(dir.path()).0));
    let mut r = Rows {
        seq: 1000,
        out: vec![],
    };
    r.push(10, 11, gone, kwfeed::DELETE_USER, None, None, None, 0, None);
    let refs: Vec<&Row> = r.out.iter().collect();
    s.apply(&refs, MB, NOW).unwrap();
    s.commit((10, 1001), 11, NOW, TTL).unwrap();
    assert!(s.state.lock().unwrap().purge_now);
    assert!(s.first_delete_at().is_some());
    assert!(s.purge(MB).unwrap());
    s.commit((10, 1001), 11, NOW, TTL).unwrap();
    assert!(s.first_delete_at().is_none());
    s.close_writer();
    drop(s);
    let (terms, orphans) = segment_terms_and_orphans(dir.path());
    assert!(
        !has(&terms),
        "deleted user's prefix still in a term dictionary"
    );
    assert!(
        orphans.is_empty(),
        "files of merged-away segments left: {orphans:?}"
    );
    assert!(holds_user(f, &terms, &kept));
}

/// Does any of `terms` carry `user`'s id, in any form the shard's layout
/// writes it (an id term, or a body or pair term's user prefix)?
fn holds_user(f: crate::shard::F, terms: &[Vec<u8>], user: &Uuid) -> bool {
    let contains = |t: &[u8], m: &[u8]| t.windows(m.len()).any(|w| w == m);
    terms.iter().any(|t| match f.layout {
        crate::shard::Layout::Hex => contains(t, id(user).as_bytes()),
        // Raw id bytes (vault, unote), a base32 id, or a base32 term whose
        // first 16 decoded bytes are the user id (no shorter text prefix
        // holds all 128 bits).
        crate::shard::Layout::Packed => {
            contains(t, user.as_bytes())
                || t.as_slice() == crate::shard::b32(user.as_bytes()).as_bytes()
                || (t.len() == 32 && b32_decode(t).get(..16) == Some(user.as_bytes().as_slice()))
        }
    })
}

/// Inverse of `shard::b32`; a byte that is no digit decodes as 0.
fn b32_decode(s: &[u8]) -> Vec<u8> {
    let (mut acc, mut bits, mut out) = (0u32, 0u32, Vec::new());
    for &c in s {
        let v = match c {
            b'0'..=b'9' => c - b'0',
            b'a'..=b'v' => c - b'a' + 10,
            _ => 0,
        };
        acc = (acc << 5) | u32::from(v);
        bits += 5;
        if bits >= 8 {
            bits -= 8;
            out.push((acc >> bits) as u8);
            acc &= (1 << bits) - 1;
        }
    }
    out
}

// Boot restore: the deletion log removes docs a restored snapshot still
// holds, before any search.
#[test]
fn deletion_log_applies_on_a_restored_shard() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (a, b, va, vb, n) = (u(1), u(2), u(3), u(4), u(5));
    let mut r = Rows::new();
    r.push(
        1,
        2,
        a,
        kwfeed::UPSERT,
        Some(va),
        Some(n),
        Some(u(10)),
        1,
        None,
    );
    r.push(
        1,
        2,
        a,
        kwfeed::UPSERT,
        Some(va),
        Some(u(6)),
        Some(u(11)),
        1,
        None,
    );
    r.push(
        1,
        2,
        b,
        kwfeed::UPSERT,
        Some(vb),
        Some(u(7)),
        Some(u(12)),
        1,
        None,
    );
    r.push(
        1,
        2,
        b,
        kwfeed::UPSERT,
        Some(u(8)),
        Some(u(9)),
        Some(u(13)),
        1,
        None,
    );
    apply_all(&s, &r.out);
    assert!(s
        .apply_deletion(kwfeed::DELETE_NOTE, &a, Some(va), Some(n), MB, NOW)
        .unwrap());
    assert!(s
        .apply_deletion(kwfeed::DELETE_VAULT, &b, Some(vb), None, MB, NOW)
        .unwrap());
    s.commit(s.cursor(), 0, NOW, TTL).unwrap();
    assert_eq!(points(&s), HashSet::from([u(11), u(13)]));
    assert!(s
        .apply_deletion(kwfeed::DELETE_USER, &b, None, None, MB, NOW)
        .unwrap());
    s.commit(s.cursor(), 0, NOW, TTL).unwrap();
    assert_eq!(points(&s), HashSet::from([u(11)]));
    assert_eq!(s.user_stats(&a), (1, len_of(&terms_of(&u(11)))));
}

// Task 4 (maintained stats): scores use the user's own N and avgdl, read
// from the stats doc, identical whether the user is alone in the shard or
// shares it with many others.
#[test]
fn per_user_stats_make_shared_and_alone_scores_equal() {
    let mk = |fillers: u64| {
        let dir = tmp();
        let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
        let mut r = Rows::new();
        for i in 0..30u64 {
            r.push(
                1,
                2,
                u(1),
                kwfeed::UPSERT,
                Some(u(2)),
                Some(Uuid::from_u64_pair(3, i % 7)),
                Some(Uuid::from_u64_pair(4, i)),
                1,
                None,
            );
        }
        for f in 0..fillers {
            for i in 0..40u64 {
                r.push(
                    1,
                    2,
                    Uuid::from_u64_pair(9, f),
                    kwfeed::UPSERT,
                    Some(Uuid::from_u64_pair(8, f)),
                    Some(Uuid::from_u64_pair(7, i)),
                    Some(Uuid::from_u64_pair(6, f * 1000 + i)),
                    1,
                    None,
                );
            }
        }
        apply_all(&s, &r.out);
        (dir, s)
    };
    let (_d1, alone) = mk(0);
    let (_d2, shared) = mk(25);
    for t in 0..40u32 {
        assert_eq!(
            hits(&alone, &u(1), &u(2), &[t]),
            hits(&shared, &u(1), &u(2), &[t]),
            "term {t}"
        );
    }
}

/// Truth of the property run: point -> (user, vault, terms).
type Truth = BTreeMap<Uuid, (Uuid, Uuid, Vec<u8>)>;

/// One feed row of a generated transaction, before it gets an xid:
/// (op, user, vault, note, point, stamp, keep).
type Op = (
    i16,
    Uuid,
    Option<Uuid>,
    Option<Uuid>,
    Option<Uuid>,
    i64,
    Option<Vec<Uuid>>,
);

// Property (tasks 4a, 4d, 4g, F7): a random edit/delete workload whose
// transactions take xids out of commit order, applied in xid order in
// random batches with random crashes (drop without commit, reopen from
// disk), ends with exactly the truth: same points, same terms, and each
// user's maintained stats equal a scan of the truth.
#[test]
fn random_out_of_order_workload_with_crashes_matches_truth() {
    let only: Option<u64> = std::env::var("KW_SEED").ok().and_then(|v| v.parse().ok());
    // KW_SEEDS widens the run (CI keeps 60).
    let n: u64 = std::env::var("KW_SEEDS")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(60);
    for seed in (0..n).filter(|s| only.is_none_or(|o| o == *s)) {
        run_property(seed);
    }
}

fn run_property(seed: u64) {
    let mut rng = StdRng::seed_from_u64(seed);
    let users: Vec<Uuid> = (0..3).map(|i| Uuid::from_u64_pair(seed + 1, i)).collect();
    let vault = |user: &Uuid, k: u64| Uuid::from_u64_pair(user.as_u64_pair().1 + 100, k);
    let mut truth: Truth = BTreeMap::new();
    let mut note_pts: HashMap<Uuid, BTreeSet<Uuid>> = HashMap::new();
    let mut stamps: HashMap<Uuid, i64> = HashMap::new();
    let mut dead_users = HashSet::new();
    let mut dead_vaults = HashSet::new();
    // (commit order index, rows without xid) per transaction.
    let mut txns: Vec<Vec<Op>> = Vec::new();
    // Bulk batches (backfill, reconcile): a note's truth read under its
    // lock at a point in commit order, with the next stamp of the note,
    // pushed at a random later point of the apply (before or after feed
    // rows of earlier and later transactions, deletes included).
    let mut owner: HashMap<Uuid, (Uuid, Uuid)> = HashMap::new();
    let mut bulks: Vec<(usize, Uuid, BulkNote)> = Vec::new();
    for _ in 0..rng.random_range(40..120) {
        let user = users[rng.random_range(0..users.len())];
        let v = vault(&user, rng.random_range(0..2));
        if dead_users.contains(&user) || dead_vaults.contains(&v) {
            continue;
        }
        let note = Uuid::from_u64_pair(
            v.as_u64_pair().0,
            v.as_u64_pair().1 * 10 + rng.random_range(0..3),
        );
        let mut ops = Vec::new();
        let roll = rng.random_range(0..100);
        if roll < 2 {
            dead_users.insert(user);
            truth.retain(|_, t| t.0 != user);
            ops.push((kwfeed::DELETE_USER, user, None, None, None, 0, None));
        } else if roll < 5 {
            dead_vaults.insert(v);
            truth.retain(|_, t| t.1 != v);
            ops.push((kwfeed::DELETE_VAULT, user, Some(v), None, None, 0, None));
        } else {
            let stamp = {
                let s = stamps.entry(note).or_default();
                *s += 1;
                *s
            };
            let have: BTreeSet<Uuid> = note_pts
                .get(&note)
                .cloned()
                .unwrap_or_default()
                .into_iter()
                .filter(|p| truth.contains_key(p))
                .collect();
            if roll < 15 {
                for p in &have {
                    truth.remove(p);
                }
                note_pts.remove(&note);
                ops.push((
                    kwfeed::DELETE_NOTE,
                    user,
                    Some(v),
                    Some(note),
                    None,
                    stamp,
                    None,
                ));
            } else if roll < 25 {
                let gone: Vec<Uuid> = have
                    .iter()
                    .filter(|_| rng.random_bool(0.5))
                    .copied()
                    .collect();
                let keep: Vec<Uuid> = have.iter().filter(|p| !gone.contains(p)).copied().collect();
                ops.push((
                    kwfeed::DELETE_NOTE_EXCEPT,
                    user,
                    Some(v),
                    Some(note),
                    None,
                    stamp,
                    Some(keep),
                ));
                for p in gone {
                    truth.remove(&p);
                    ops.push((
                        kwfeed::DELETE_POINTS,
                        user,
                        Some(v),
                        Some(note),
                        Some(p),
                        stamp,
                        None,
                    ));
                }
            } else {
                // Edit: keep some, drop some, add 1-3 (content-derived ids
                // from a small alphabet, so an old chunk can come back).
                let mut keep: BTreeSet<Uuid> = have
                    .iter()
                    .filter(|_| rng.random_bool(0.6))
                    .copied()
                    .collect();
                let new: Vec<Uuid> = (0..rng.random_range(1..4))
                    .map(|_| Uuid::from_u64_pair(fnv(note.as_bytes()), rng.random_range(0..8)))
                    .filter(|p| !keep.contains(p))
                    .collect();
                keep.extend(new.iter().copied());
                for p in have.difference(&keep) {
                    truth.remove(p);
                }
                ops.push((
                    kwfeed::DELETE_NOTE_EXCEPT,
                    user,
                    Some(v),
                    Some(note),
                    None,
                    stamp,
                    Some(keep.iter().copied().collect()),
                ));
                let mut seen = BTreeSet::new();
                for p in new {
                    if seen.insert(p) {
                        truth.insert(p, (user, v, terms_of(&p)));
                        ops.push((
                            kwfeed::UPSERT,
                            user,
                            Some(v),
                            Some(note),
                            Some(p),
                            stamp,
                            None,
                        ));
                    }
                }
                note_pts.insert(note, keep);
            }
        }
        owner.insert(note, (user, v));
        txns.push(ops);
        if rng.random_bool(0.25) && std::env::var("KW_NOBULK").is_err() {
            let live: Vec<Uuid> = note_pts.keys().copied().collect();
            if !live.is_empty() {
                let n = live[rng.random_range(0..live.len())];
                let (bu, bv) = owner[&n];
                if !dead_users.contains(&bu) && !dead_vaults.contains(&bv) {
                    let stamp = {
                        let s = stamps.entry(n).or_default();
                        *s += 1;
                        *s
                    };
                    let keep: Vec<Uuid> = note_pts[&n]
                        .iter()
                        .filter(|p| truth.contains_key(p))
                        .copied()
                        .collect();
                    let mut b = BulkNote {
                        vault: bv,
                        note: n,
                        stamp,
                        xmax: 0,
                        docs: keep.iter().map(|p| (*p, terms_of(p))).collect(),
                        keep,
                        cont: false,
                    };
                    b.xmax = txns.len() as u64; // fixed up to an xid below
                    bulks.push((txns.len() - 1, bu, b));
                }
            }
        }
    }
    // xids out of commit order (up to ~3 transactions apart); xmax of a row
    // = above every xid committed up to and including its transaction.
    let xids: Vec<u64> = (0..txns.len())
        .map(|i| (i as u64 * 4 + rng.random_range(0..13)) * 1000 + i as u64)
        .collect();
    let mut rows = Vec::new();
    let mut seq = 0;
    let mut max_xid = 0;
    let mut xmax_at = Vec::new();
    for (i, ops) in txns.iter().enumerate() {
        max_xid = max_xid.max(xids[i]);
        xmax_at.push(max_xid + 1);
        for (op, user, vault, note, point, stamp, keep) in ops {
            seq += 1;
            let terms = (*op == kwfeed::UPSERT).then(|| terms_of(&point.unwrap()));
            rows.push(Row {
                seq,
                xid: xids[i],
                xmax: max_xid + 1,
                user: *user,
                gen: 1,
                op: *op,
                vault: *vault,
                note: *note,
                point: *point,
                stamp: *stamp,
                terms,
                keep: keep.clone(),
            });
        }
    }
    rows.sort_by_key(|r| (r.xid, r.seq));
    let trace = std::env::var("KW_TRACE")
        .ok()
        .and_then(|v| v.parse::<u64>().ok())
        == Some(seed);
    if trace {
        for (i, ops) in txns.iter().enumerate() {
            for o in ops {
                eprintln!("commit#{i} xid={} op={} user={} vault={:?} note={:?} point={:?} stamp={} keep={:?}", xids[i], o.0, o.1.as_u64_pair().1,
                    o.2.map(|x| x.as_u64_pair().1), o.3.map(|x| fnv(x.as_bytes()) as u32), o.4.map(|x| (x.as_u64_pair().0 as u32, x.as_u64_pair().1)), o.5,
                    o.6.as_ref().map(|k| k.iter().map(|x| x.as_u64_pair().1).collect::<Vec<_>>()));
            }
        }
    }
    if trace {
        for (i, r) in rows.iter().enumerate() {
            eprintln!(
                "row#{i} xid={} xmax={} op={} note={:?} point={:?} stamp={} keep={:?}",
                r.xid,
                r.xmax,
                r.op,
                r.note.map(|x| fnv(x.as_bytes()) as u16),
                r.point.map(|x| fnv(x.as_bytes()) as u16),
                r.stamp,
                r.keep.as_ref().map(|k| k
                    .iter()
                    .map(|x| fnv(x.as_bytes()) as u16)
                    .collect::<Vec<_>>())
            );
        }
    }
    for b in &mut bulks {
        b.2.xmax = xmax_at[b.0];
    }
    let mut pending: Vec<(Uuid, BulkNote)> = bulks.into_iter().map(|b| (b.1, b.2)).collect();
    let deliver = |s: &Shard, rng: &mut StdRng, pending: &mut Vec<(Uuid, BulkNote)>| {
        if !pending.is_empty() {
            let (user, n) = pending.remove(rng.random_range(0..pending.len()));
            if trace {
                eprintln!(
                    "BULK note={} stamp={}",
                    fnv(n.note.as_bytes()) as u16,
                    n.stamp
                );
            }
            s.bulk(&user, 1, &[n], MB, NOW, || true).unwrap();
            s.commit_here(NOW, TTL).unwrap();
            assert_eq!(s.live_docs(), s.walk_live_docs(), "after a bulk push");
        }
    };
    let dir = tmp();
    let mut s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    // KW_BIG: one batch per round, the way a catch-up applies thousands of rows.
    let big = std::env::var("KW_BIG").is_ok();
    let mut at = 0;
    while at < rows.len() {
        let n = if big {
            rows.len() - at
        } else {
            rng.random_range(1..12).min(rows.len() - at)
        };
        let batch: Vec<&Row> = rows[at..at + n].iter().collect();
        s.apply(&batch, MB, NOW).unwrap();
        // A bulk push mid-round commits the round's applied rows at the
        // shard's old cursor; a crash after it replays them.
        if rng.random_bool(0.3) {
            deliver(&s, &mut rng, &mut pending);
        }
        if trace {
            eprintln!("batch {at}..{}", at + n);
        }
        if rng.random_bool(0.2) && std::env::var("KW_NOCRASH").is_err() {
            if trace {
                eprintln!("CRASH");
            }
            // Crash before this batch commits: reopen, resume from disk.
            s.crash();
            drop(s);
            s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
            if trace {
                let segs: Vec<String> = s
                    .reader
                    .searcher()
                    .segment_readers()
                    .iter()
                    .map(|r| {
                        format!(
                            "{}:{}/{}",
                            &r.segment_id().uuid_string()[..6],
                            r.num_docs(),
                            r.num_deleted_docs()
                        )
                    })
                    .collect();
                eprintln!("  reopened segs {segs:?}");
            }
            let c = s.cursor();
            at = rows
                .iter()
                .position(|r| (r.xid, r.seq) > c)
                .unwrap_or(rows.len());
            continue;
        }
        let last = rows[at + n - 1].clone();
        s.commit((last.xid, last.seq), last.xid, NOW, TTL).unwrap();
        assert_eq!(
            s.live_docs(),
            s.walk_live_docs(),
            "seed {seed}: the maintained live doc count drifted"
        );
        if trace {
            let mut v: Vec<u16> = s
                .dump()
                .iter()
                .map(|d| fnv(d.0.as_bytes()) as u16)
                .collect();
            v.sort();
            eprintln!("committed through row {} index={v:?}", at + n - 1);
            let segs: Vec<String> = s
                .reader
                .searcher()
                .segment_readers()
                .iter()
                .map(|r| {
                    format!(
                        "{}:{}/{}",
                        &r.segment_id().uuid_string()[..6],
                        r.num_docs(),
                        r.num_deleted_docs()
                    )
                })
                .collect();
            eprintln!("  segs {segs:?}");
            let owner: HashMap<Uuid, Uuid> = rows
                .iter()
                .filter_map(|r| r.point.map(|p| (p, r.user)))
                .collect();
            for user in &users {
                let mine: Vec<(Uuid, u64, u64)> = s
                    .dump()
                    .into_iter()
                    .filter(|d| owner.get(&d.0) == Some(user))
                    .collect();
                // A doc with no terms is not in the stats (empty_docs_...).
                let scan = (
                    mine.iter().filter(|d| d.1 > 0).count() as u64,
                    mine.iter().map(|d| d.1).sum::<u64>(),
                );
                if scan != s.user_stats(user) {
                    eprintln!(
                        "STATS DRIFT user {} after row {}: doc={:?} scan={scan:?}",
                        user.as_u64_pair().1,
                        at + n - 1,
                        s.user_stats(user)
                    );
                }
            }
        }
        if rng.random_bool(0.1) && std::env::var("KW_NOPURGE").is_err() {
            s.purge(MB).unwrap();
            s.commit((last.xid, last.seq), last.xid, NOW, TTL).unwrap();
            if trace {
                let mut v: Vec<u16> = s
                    .dump()
                    .iter()
                    .map(|d| fnv(d.0.as_bytes()) as u16)
                    .collect();
                v.sort();
                eprintln!("PURGE index={v:?}");
            }
        }
        at += n;
    }
    while !pending.is_empty() {
        deliver(&s, &mut rng, &mut pending);
    }
    let got: BTreeMap<Uuid, u64> = s.dump().into_iter().map(|(p, _, crc)| (p, crc)).collect();
    if trace {
        let mut c: HashMap<Uuid, usize> = HashMap::new();
        for d in s.dump() {
            *c.entry(d.0).or_default() += 1;
        }
        for (p, n) in c.iter().filter(|x| *x.1 > 1) {
            eprintln!("DUP {} x{n}", fnv(p.as_bytes()) as u16);
        }
    }
    let want: BTreeMap<Uuid, u64> = truth.iter().map(|(p, t)| (*p, s.f.crc_of(&t.2))).collect();
    assert_eq!(got.len(), s.dump().len(), "seed {seed}: duplicate docs");
    if trace {
        for p in got.keys().filter(|p| !want.contains_key(p)) {
            eprintln!("EXTRA {}", fnv(p.as_bytes()) as u16);
        }
        for p in want.keys().filter(|p| !got.contains_key(p)) {
            eprintln!("MISSING {}", fnv(p.as_bytes()) as u16);
        }
    }
    assert_eq!(got, want, "seed {seed}: index differs from truth");
    for user in &users {
        let mine: Vec<&(Uuid, Uuid, Vec<u8>)> = truth.values().filter(|t| t.0 == *user).collect();
        let want = (
            mine.iter().filter(|t| len_of(&t.2) > 0).count() as u64,
            mine.iter().map(|t| len_of(&t.2)).sum(),
        );
        assert_eq!(s.user_stats(user), want, "seed {seed}: stats of {user}");
    }
}

// ---- Bulk batches (backfill, reconcile; roadmap P2 task 5) ----
//
// A bulk batch is read by the app under the note's row lock with a stamp
// from the same per-note sequence as the feed, then pushed later. Each test
// below interleaves one with live feed ops and fails without the check it
// names.

fn bulk_note(vault: Uuid, note: Uuid, stamp: i64, keep: &[Uuid]) -> BulkNote {
    BulkNote {
        vault,
        note,
        stamp,
        xmax: 1,
        keep: keep.to_vec(),
        docs: keep.iter().map(|p| (*p, terms_of(p))).collect(),
        cont: false,
    }
}

fn push_bulk(s: &Shard, user: &Uuid, notes: &[BulkNote], now: u64) -> Applied {
    let a = s.bulk(user, 1, notes, MB, now, || true).unwrap().unwrap();
    s.commit_here(now, TTL).unwrap();
    a
}

/// A whole pass for `note` at `stamp`: delete_note_except(keep), then an
/// upsert per point in `new`.
#[allow(clippy::too_many_arguments)]
fn pass(
    r: &mut Rows,
    xid: u64,
    user: Uuid,
    vault: Uuid,
    note: Uuid,
    stamp: i64,
    keep: &[Uuid],
    new: &[Uuid],
) {
    r.push(
        xid,
        xid + 1,
        user,
        kwfeed::DELETE_NOTE_EXCEPT,
        Some(vault),
        Some(note),
        None,
        stamp,
        Some(keep.to_vec()),
    );
    for p in new {
        r.push(
            xid,
            xid + 1,
            user,
            kwfeed::UPSERT,
            Some(vault),
            Some(note),
            Some(*p),
            stamp,
            None,
        );
    }
}

// Ordering check: the batch was read at stamp 1 (note held A), an edit at
// stamp 2 replaced A with B and was applied first. Without the stamp check
// the batch's keep set deletes B and its doc brings A back.
#[test]
fn a_bulk_batch_older_than_an_applied_edit_is_dropped() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (user, vault, note, a, b) = (u(1), u(2), u(3), u(10), u(11));
    let mut r = Rows::new();
    pass(&mut r, 5, user, vault, note, 2, &[b], &[b]);
    apply_all(&s, &r.out);
    let got = push_bulk(&s, &user, &[bulk_note(vault, note, 1, &[a])], NOW);
    assert_eq!(points(&s), HashSet::from([b]));
    assert_eq!((got.applied, got.skipped_stale), (0, 1));
    assert_eq!(s.user_stats(&user), (1, len_of(&terms_of(&b))));
}

// Ordering check on a delete: the note was trashed (stamp 2) after the
// batch read it (stamp 1). Without it the deleted note comes back.
#[test]
fn a_bulk_batch_older_than_a_note_delete_is_dropped() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (user, vault, note, a) = (u(1), u(2), u(3), u(10));
    let mut r = Rows::new();
    pass(&mut r, 4, user, vault, note, 1, &[a], &[a]);
    r.push(
        6,
        7,
        user,
        kwfeed::DELETE_NOTE,
        Some(vault),
        Some(note),
        None,
        2,
        None,
    );
    apply_all(&s, &r.out);
    assert!(points(&s).is_empty());
    let got = push_bulk(&s, &user, &[bulk_note(vault, note, 1, &[a])], NOW);
    assert!(
        points(&s).is_empty(),
        "a deleted note came back from a bulk batch"
    );
    assert_eq!(got.skipped_stale, 1);
    assert_eq!(s.user_stats(&user), (0, 0));
}

// The marker hold: once the feed's watermark passes a note's op, its
// marker used to expire at once. A batch read before that op and pushed
// later (up to BULK_MAX_AGE_S) then found no marker and resurrected a
// point the op removed. The marker now outlives the watermark by
// MARKER_HOLD_S, then goes.
#[test]
fn note_markers_outlive_the_watermark_for_the_bulk_window() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (user, vault, note, a, b) = (u(1), u(2), u(3), u(10), u(11));
    let mut r = Rows::new();
    pass(&mut r, 4, user, vault, note, 1, &[a, b], &[a, b]);
    // Stamp 3: a pass that only drops A (no upsert carries its stamp).
    pass(&mut r, 6, user, vault, note, 3, &[b], &[]);
    let refs: Vec<&Row> = r.out.iter().collect();
    s.apply(&refs, MB, NOW).unwrap();
    // Watermark past every row's xmax: the feed needs no marker any more.
    s.commit((6, r.seq), 100, NOW, TTL).unwrap();
    let late = NOW + BULK_MAX_AGE_S;
    s.commit_here(late, TTL).unwrap();
    // Read at stamp 2 (A and B), pushed an hour later.
    let got = push_bulk(&s, &user, &[bulk_note(vault, note, 2, &[a, b])], late);
    assert_eq!(points(&s), HashSet::from([b]), "a removed point came back");
    assert_eq!(got.skipped_stale, 1);
    // Past the hold the marker goes (the batch age bound refuses anything
    // read before it).
    let markers = || {
        s.reader
            .searcher()
            .doc_freq(&s.f.id_term(s.f.mnote, &note))
            .unwrap()
    };
    assert_eq!(markers(), 1);
    let mut r2 = Rows {
        seq: 50,
        out: vec![],
    };
    r2.push(
        200,
        201,
        u(9),
        kwfeed::UPSERT,
        Some(u(8)),
        Some(u(7)),
        Some(u(6)),
        1,
        None,
    );
    let refs: Vec<&Row> = r2.out.iter().collect();
    s.apply(&refs, MB, NOW + MARKER_HOLD_S + 1).unwrap();
    s.commit((200, 51), 200, NOW + MARKER_HOLD_S + 1, TTL)
        .unwrap();
    assert!(s.purge(MB).unwrap());
    s.commit_here(NOW + MARKER_HOLD_S + 1, TTL).unwrap();
    assert_eq!(markers(), 0);
}

// Tombstone check: the batch was read before the user (or the vault) was
// deleted. Without it the deleted account's docs come back.
#[test]
fn a_bulk_batch_for_a_tombstoned_user_or_vault_is_dropped() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (gone_user, v1, kept_user, v2, v3) = (u(1), u(2), u(3), u(4), u(5));
    let mut r = Rows::new();
    r.push(
        4,
        5,
        gone_user,
        kwfeed::DELETE_USER,
        None,
        None,
        None,
        0,
        None,
    );
    r.push(
        4,
        5,
        kept_user,
        kwfeed::DELETE_VAULT,
        Some(v2),
        None,
        None,
        0,
        None,
    );
    apply_all(&s, &r.out);
    let a = push_bulk(&s, &gone_user, &[bulk_note(v1, u(20), 1, &[u(30)])], NOW);
    let b = push_bulk(
        &s,
        &kept_user,
        &[
            bulk_note(v2, u(21), 1, &[u(31)]),
            bulk_note(v3, u(22), 1, &[u(32)]),
        ],
        NOW,
    );
    assert_eq!(points(&s), HashSet::from([u(32)]));
    assert_eq!((a.skipped_tomb, b.skipped_tomb, b.applied), (1, 1, 1));
    assert_eq!(s.user_stats(&gone_user), (0, 0));
}

// The other direction: a batch newer than feed rows still in flight. The
// late rows (stamp 1) are stale against the batch (stamp 2) and change
// nothing; a point the batch keeps is not dropped.
#[test]
fn late_feed_rows_older_than_a_bulk_batch_change_nothing() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (user, vault, note, a, b, c) = (u(1), u(2), u(3), u(10), u(11), u(12));
    push_bulk(&s, &user, &[bulk_note(vault, note, 2, &[b, c])], NOW);
    let mut r = Rows::new();
    pass(&mut r, 4, user, vault, note, 1, &[a, b], &[a, b]);
    apply_all(&s, &r.out);
    assert_eq!(points(&s), HashSet::from([b, c]));
    let want: u64 = [b, c].iter().map(|p| len_of(&terms_of(p))).sum();
    assert_eq!(s.user_stats(&user), (2, want));
    // A newer edit after the batch applies as usual.
    let mut r = Rows {
        seq: 10,
        out: vec![],
    };
    pass(&mut r, 8, user, vault, note, 3, &[c], &[]);
    apply_all(&s, &r.out);
    assert_eq!(points(&s), HashSet::from([c]));
}

// A note too big for one request goes in parts at one stamp; the second
// part is a continuation, not stale, and a doc outside the keep set is
// still refused.
#[test]
fn a_bulk_note_split_across_requests_lands_whole() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (user, vault, note, a, b, x) = (u(1), u(2), u(3), u(10), u(11), u(19));
    let mut first = bulk_note(vault, note, 4, &[a, b]);
    first.docs.truncate(1);
    let mut second = bulk_note(vault, note, 4, &[]);
    second.cont = true;
    second.docs = vec![(b, terms_of(&b)), (x, terms_of(&x))];
    // A later part whose first part never landed applies nothing.
    let mut orphan = bulk_note(vault, u(4), 4, &[]);
    orphan.cont = true;
    orphan.docs = vec![(u(20), terms_of(&u(20)))];
    assert_eq!(push_bulk(&s, &user, &[orphan], NOW).skipped_stale, 1);
    push_bulk(&s, &user, &[first], NOW);
    let got = push_bulk(&s, &user, &[second], NOW);
    assert_eq!(got.applied, 1);
    assert_eq!(points(&s), HashSet::from([a, b]));
    assert_eq!(
        s.notes(&user, None, None, 10).unwrap(),
        vec![(note, vault, 2)]
    );
}

#[test]
fn notes_lists_a_users_doc_counts_by_note_id_in_pages() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (user, other, vault) = (u(1), u(2), u(3));
    let (n1, n2) = (Uuid::from_u64_pair(1, 1), Uuid::from_u64_pair(1, 2));
    push_bulk(
        &s,
        &user,
        &[
            bulk_note(vault, n2, 1, &[u(10), u(11)]),
            bulk_note(vault, n1, 1, &[u(12)]),
        ],
        NOW,
    );
    push_bulk(&s, &other, &[bulk_note(u(4), u(5), 1, &[u(13)])], NOW);
    assert_eq!(
        s.notes(&user, None, None, 10).unwrap(),
        vec![(n1, vault, 1), (n2, vault, 2)]
    );
    assert_eq!(
        s.notes(&user, Some(n1), None, 10).unwrap(),
        vec![(n2, vault, 2)]
    );
    assert_eq!(s.notes(&user, None, None, 1).unwrap(), vec![(n1, vault, 1)]);
    assert_eq!(
        s.notes(&user, None, Some(n1), 10).unwrap(),
        vec![(n1, vault, 1)]
    );
}

// Review I2 (#2717): each page of `notes` read every doc of the user, so a
// reconcile walk cost (notes / page) x docs. A page now reads only the
// index entries of its own notes, plus a constant per segment. The walk
// still returns every live note of the user exactly once, in id order, with
// no deleted note and nothing of the other user sharing the shard (their
// note ids interleave with this user's, and their user id sorts on both
// sides of it).
#[test]
fn a_notes_page_reads_only_its_own_notes() {
    use std::sync::atomic::Ordering::Relaxed;
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (user, below, above, vault) = (u(5), u(4), u(6), u(3));
    let note = |i: u64| Uuid::from_u64_pair(7, i);
    let pt = |owner: u64, i: u64, k: u64| Uuid::from_u64_pair(1_000 + owner, i * 4 + k);
    // Three committed segments per user, notes interleaved across users.
    for part in 0..3u64 {
        for (owner, who) in [(0, user), (1, below), (2, above)] {
            let notes: Vec<BulkNote> = (0..300)
                .filter(|i| i % 3 == part && (owner == 0 || i % 2 == owner - 1))
                .map(|i| bulk_note(vault, note(i), 1, &[pt(owner, i, 0), pt(owner, i, 1)]))
                .collect();
            push_bulk(&s, &who, &notes, NOW);
        }
    }
    // Delete every 7th of the user's notes (a newer pass with no points).
    let gone: Vec<BulkNote> = (0..300)
        .filter(|i| i % 7 == 0)
        .map(|i| bulk_note(vault, note(i), 2, &[]))
        .collect();
    push_bulk(&s, &user, &gone, NOW);
    let want: Vec<(Uuid, Uuid, u64)> = (0..300)
        .filter(|i| i % 7 != 0)
        .map(|i| (note(i), vault, 2))
        .collect();

    let limit = 20;
    let mut got = vec![];
    let mut after = None;
    let mut worst = 0;
    loop {
        s.notes_reads.store(0, Relaxed);
        let page = s.notes(&user, after, None, limit).unwrap();
        worst = worst.max(s.notes_reads.load(Relaxed));
        let Some(last) = page.last() else { break };
        after = Some(last.0);
        got.extend(page);
    }
    assert_eq!(got, want, "skipped, repeated or foreign notes");
    // 2 docs per note; deleted notes in range and segment edges are the slack.
    let bound = (limit as u64) * 2 * 2 + 64;
    assert!(
        worst <= bound,
        "a page read {worst} index entries, bound {bound} (the user has ~{} docs)",
        want.len() * 2
    );
    // `until` closes the page inside the user's range.
    let mid = want[100].0;
    assert_eq!(
        s.notes(&user, Some(want[90].0), Some(mid), 50).unwrap(),
        want[91..=100]
    );
}

// Security F5: a re-keyed upsert (same point, other terms: a DEK rotation's
// resparse) leaves the old-key doc in its segment. Once the re-key
// settles, the shard purges, and no segment holds an old-key term.
#[test]
fn a_rekey_purges_old_key_terms_from_disk() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (user, vault, note, p) = (u(1), u(2), u(3), u(10));
    let row = |xid: u64, stamp: i64, terms: Vec<u8>| Row {
        seq: xid as i64,
        xid,
        xmax: xid + 1,
        user,
        gen: 1,
        op: kwfeed::UPSERT,
        vault: Some(vault),
        note: Some(note),
        point: Some(p),
        stamp,
        terms: Some(terms),
        keep: None,
    };
    let old_dim = 0xdead_beef_u32;
    // Twenty other docs in the segment: one deleted doc of 21 is under the
    // 10% merge ratio, so only the purge takes it off the disk.
    let mut first = vec![row(1, 1, kwfeed::pack([(old_dim, 2)]))];
    for i in 0..20u64 {
        let mut r = row(1, 1, kwfeed::pack([(9, 1)]));
        r.seq = 100 + i as i64;
        r.point = Some(Uuid::from_u64_pair(77, i));
        first.push(r);
    }
    let refs: Vec<&Row> = first.iter().collect();
    s.apply(&refs, MB, NOW).unwrap();
    s.commit((1, 200), 0, NOW, TTL).unwrap();
    assert!(s.rekey_at().is_none(), "a first upsert is no re-key");
    s.apply(&[&row(2, 2, kwfeed::pack([(7, 2)]))], MB, NOW)
        .unwrap();
    s.commit((2, 2), 0, NOW, TTL).unwrap();
    assert_eq!(s.rekey_at(), Some(NOW));
    assert_eq!(points(&s).len(), 21);
    let old = s.f.term_text(&user, old_dim).into_bytes();
    let has_old = |d: &Path| {
        segment_terms_and_orphans(d)
            .0
            .iter()
            .any(|t| t.windows(old.len()).any(|w| w == old.as_slice()))
    };
    assert!(
        has_old(dir.path()),
        "precondition: the old doc is still on disk"
    );
    assert!(s.purge(MB).unwrap());
    s.commit((2, 2), 0, NOW, TTL).unwrap();
    assert!(s.rekey_at().is_none());
    s.close_writer();
    drop(s);
    assert!(
        !has_old(dir.path()),
        "an old-key term is still in a segment"
    );
}

// Review H1: `/bulk` runs on HTTP threads against the same shard as the
// feed thread. A bulk call that took the lock between a commit and the
// reader reload read markers from the OLD searcher: a stale batch then
// brought back a point a just-committed pass removed. The reload now
// happens under the lock, so the bulk call waits and sees the new marker.
#[test]
fn a_bulk_call_in_the_commit_to_reload_gap_sees_the_new_marker() {
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::{mpsc, Arc};
    let dir = tmp();
    let s = Arc::new(Shard::open(dir.path(), WriterPool::unbounded()).unwrap());
    let (user, vault, note, a, b) = (u(1), u(2), u(3), u(10), u(11));
    let mut r = Rows::new();
    pass(&mut r, 4, user, vault, note, 5, &[a, b], &[a, b]);
    apply_all(&s, &r.out);
    // A removal-only pass at stamp 10, applied, about to commit.
    let mut r = Rows {
        seq: 10,
        out: vec![],
    };
    pass(&mut r, 6, user, vault, note, 10, &[b], &[]);
    let refs: Vec<&Row> = r.out.iter().collect();
    s.apply(&refs, MB, NOW).unwrap();
    // A batch read at stamp 9 (A and B) is released inside the commit.
    let (tx, rx) = mpsc::channel::<()>();
    let s2 = s.clone();
    let bulk = std::thread::spawn(move || {
        rx.recv().unwrap();
        s2.bulk(
            &user,
            1,
            &[bulk_note(vault, note, 9, &[a, b])],
            MB,
            NOW,
            || true,
        )
        .unwrap()
        .unwrap()
    });
    let fired = AtomicBool::new(false);
    *s.after_commit.lock().unwrap() = Some(Box::new(move || {
        if !fired.swap(true, Ordering::SeqCst) {
            tx.send(()).unwrap();
            std::thread::sleep(std::time::Duration::from_millis(300));
        }
    }));
    s.commit((6, r.seq), 0, NOW, TTL).unwrap();
    let got = bulk.join().unwrap();
    *s.after_commit.lock().unwrap() = None;
    s.commit_here(NOW, TTL).unwrap();
    assert_eq!(points(&s), HashSet::from([b]), "a removed point came back");
    assert_eq!(got.skipped_stale, 1);
}

// Review M6: markers are per (user, note). A bulk body for user B naming
// user A's note id (both in one shard) used to set THE note's marker, so
// A's next fresh pass looked stale and was dropped.
#[test]
fn a_bulk_body_naming_another_users_note_touches_nothing_of_theirs() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (ua, ub, vault, note, a, c) = (u(1), u(2), u(3), u(4), u(10), u(12));
    let mut r = Rows::new();
    pass(&mut r, 4, ua, vault, note, 1, &[a], &[a]);
    apply_all(&s, &r.out);
    // B's token, A's note id, a high stamp and an empty point set.
    push_bulk(&s, &ub, &[bulk_note(vault, note, 100, &[])], NOW);
    let mut r = Rows {
        seq: 10,
        out: vec![],
    };
    pass(&mut r, 6, ua, vault, note, 2, &[a, c], &[c]);
    apply_all(&s, &r.out);
    assert_eq!(
        points(&s),
        HashSet::from([a, c]),
        "A's fresh pass was dropped"
    );
}

// Review M3: the age bound is asked under the shard lock; a batch that
// went stale while it waited applies nothing.
#[test]
fn a_batch_that_aged_out_before_the_lock_applies_nothing() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (user, vault, note, a) = (u(1), u(2), u(3), u(10));
    let got = s
        .bulk(
            &user,
            1,
            &[bulk_note(vault, note, 1, &[a])],
            MB,
            NOW,
            || false,
        )
        .unwrap();
    assert!(got.is_none());
    s.commit_here(NOW, TTL).unwrap();
    assert!(points(&s).is_empty());
}

// Review L1: pending and removed-doc state is per (user, point). A bulk body
// for user B naming one of A's point ids (one shard) used to overwrite A's
// pending entry and make A's stale fill read as already indexed.
#[test]
fn a_bulk_body_naming_another_users_point_does_not_block_their_fill() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (ua, ub, vault, note, k, x) = (u(1), u(2), u(3), u(4), u(10), u(11));
    // A's newer pass (stamp 2) keeps K and X but upserts only X; K arrives
    // later from A's older pass (stamp 1), a stale fill.
    let mut newer = Rows::new();
    pass(&mut newer, 10, ua, vault, note, 2, &[k, x], &[x]);
    let mut older = Rows {
        seq: 10,
        out: vec![],
    };
    pass(&mut older, 12, ua, vault, note, 1, &[k], &[k]);
    let newer: Vec<&Row> = newer.out.iter().collect();
    s.apply(&newer, MB, NOW).unwrap();
    // In the same round, B's body names A's point K under B's own note.
    s.bulk(&ub, 1, &[bulk_note(vault, u(5), 1, &[k])], MB, NOW, || true)
        .unwrap()
        .unwrap();
    let older: Vec<&Row> = older.out.iter().collect();
    s.apply(&older, MB, NOW).unwrap();
    s.commit((12, 20), 0, NOW, TTL).unwrap();
    let a_docs: Vec<Uuid> = s
        .notes(&ua, None, None, 10)
        .unwrap()
        .into_iter()
        .map(|n| n.0)
        .collect();
    assert_eq!(a_docs, vec![note]);
    assert_eq!(
        s.notes(&ua, None, None, 10).unwrap()[0].2,
        2,
        "A's stale fill of K was dropped"
    );
    let want: u64 = [k, x].iter().map(|p| len_of(&terms_of(p))).sum();
    assert_eq!(s.user_stats(&ua), (2, want), "A's stats drifted");
}

// Review L2: a failed marker lookup rejects the batch; it is never read as
// "no marker", which would apply a stale batch as fresh.
#[test]
fn a_failed_marker_lookup_rejects_the_batch() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (user, vault, note, a, b) = (u(1), u(2), u(3), u(10), u(11));
    let mut r = Rows::new();
    pass(&mut r, 4, user, vault, note, 5, &[b], &[b]);
    apply_all(&s, &r.out);
    s.fail_marker_lookup
        .store(true, std::sync::atomic::Ordering::SeqCst);
    assert!(s
        .bulk(
            &user,
            1,
            &[bulk_note(vault, note, 1, &[a])],
            MB,
            NOW,
            || true
        )
        .is_err());
    s.fail_marker_lookup
        .store(false, std::sync::atomic::Ordering::SeqCst);
    s.commit_here(NOW, TTL).unwrap();
    assert_eq!(points(&s), HashSet::from([b]));
}

// A schema change (SCHEMA_VERSION) drops an index built under the old schema
// at open and starts a new, rebuilding epoch; it never fails the open or
// serves the old epoch as loaded. A matching version keeps everything.
#[test]
fn an_index_from_another_schema_version_rebuilds() {
    use crate::feed::Index;
    let dir = tmp();
    let d = dir.path();
    std::fs::create_dir_all(d.join("g1/s000")).unwrap();
    std::fs::write(d.join("g1/s000/stale"), b"old schema").unwrap();
    std::fs::write(d.join("epoch"), r#"{"id":"old","rebuilding":false}"#).unwrap();
    std::fs::write(d.join("round"), "[9,9]").unwrap();
    std::fs::write(d.join("keep.me"), b"not ours").unwrap();
    let a = Index::open(d, &[1], 32).unwrap();
    let e = a.epoch(1);
    assert!(e.rebuilding && e.id != "old");
    assert!(!d.join("g1/s000/stale").exists());
    assert!(d.join("keep.me").exists());
    assert_eq!(a.resume(), (0, 0));
    assert_eq!(
        std::fs::read_to_string(d.join("schema")).unwrap(),
        crate::shard::GEN1_SCHEMA_VERSION.to_string()
    );
    drop(a);
    assert_eq!(Index::open(d, &[1], 32).unwrap().epoch(1), e);
}

/// What a binary from before per-generation versions does at open (its
/// `check_schema`, verbatim from main at 560d8a3b0): a top-level `schema`
/// file other than its own "2" drops every `g<N>` dir, the epoch and the
/// round.
fn old_binary_check_schema(dir: &Path) -> std::io::Result<()> {
    let want = "2".to_string();
    match std::fs::read_to_string(dir.join("schema")) {
        Ok(v) if v.trim() == want => return Ok(()),
        Ok(_) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(e),
    }
    std::fs::create_dir_all(dir)?;
    for entry in std::fs::read_dir(dir)? {
        let entry = entry?;
        let name = entry.file_name();
        let name = name.to_string_lossy();
        let gen_dir = name
            .strip_prefix('g')
            .is_some_and(|g| g.parse::<i16>().is_ok());
        if gen_dir && entry.file_type()?.is_dir() {
            std::fs::remove_dir_all(entry.path())?;
        } else if name == "epoch" || name == "round" {
            std::fs::remove_file(entry.path())?;
        }
    }
    std::fs::write(dir.join("schema"), want)
}

/// One committed upsert of `point` for `user` into `gen`'s shard.
fn put_doc(index: &crate::feed::Index, gen: i16, user: Uuid, vault: Uuid, point: Uuid, xid: u64) {
    let mut rows = Rows::new();
    rows.push(
        xid,
        xid + 1,
        user,
        kwfeed::UPSERT,
        Some(vault),
        Some(u(50)),
        Some(point),
        xid as i64,
        None,
    );
    for r in &mut rows.out {
        to_gen(r, gen);
    }
    apply_all(index.gens[&gen].of(&user), &rows.out);
}

/// Sets the version new generations get for the rest of this test thread.
struct NextFormat;

impl NextFormat {
    fn set(v: u32) -> NextFormat {
        crate::shard::TEST_SCHEMA_VERSION.with(|c| c.set(Some(v)));
        NextFormat
    }
}

impl Drop for NextFormat {
    fn drop(&mut self) {
        crate::shard::TEST_SCHEMA_VERSION.with(|c| c.set(None));
    }
}

// Rollback trap: a new format built as gen 2 must never make an older
// binary (one with a single, top-level schema version) wipe gen 1. The new
// binary keeps gen 1's version and epoch where the old one reads them and
// gen 2's inside `g2`, so the old open (with KW_GENERATIONS=1) finds gen 1
// at its own version, served, with every doc.
#[test]
fn an_old_binary_started_on_a_dir_with_gen2_keeps_gen1() {
    use crate::feed::Index;
    let _next = NextFormat::set(3);
    let dir = tmp();
    let d = dir.path();
    let (user, vault, p) = (u(1), u(2), u(3));
    let a = Index::open(d, &[1, 2], 32).unwrap();
    put_doc(&a, 1, user, vault, p, 5);
    assert!(a.finish_rebuild(1, &a.epoch(1).id).unwrap());
    let served = a.epoch(1);
    assert!(!served.rebuilding);
    put_doc(&a, 2, user, vault, u(4), 6);
    drop(a);
    assert_eq!(std::fs::read_to_string(d.join("schema")).unwrap(), "2");
    assert_eq!(std::fs::read_to_string(d.join("g2/schema")).unwrap(), "3");

    old_binary_check_schema(d).unwrap();
    assert!(d.join("g1").is_dir(), "the old binary wiped gen 1");
    let old_epoch: crate::feed::Epoch =
        serde_json::from_str(&std::fs::read_to_string(d.join("epoch")).unwrap()).unwrap();
    assert_eq!(old_epoch.id, served.id);
    assert!(
        !old_epoch.rebuilding,
        "the old binary would not serve gen 1"
    );
    let b = Index::open(d, &[1], 32).unwrap();
    assert_eq!(points(b.gens[&1].of(&user)), HashSet::from([p]));
    assert_eq!(b.epoch(1), served);
}

// A format change resets only the generation built under it: gen 2 at an
// older version is dropped and reloads as a new epoch, gen 1 keeps its docs,
// its epoch and its served state, and the round cursor stays (dropping it
// would replay into a feed gap and rebuild gen 1 too).
#[test]
fn a_new_format_resets_only_its_own_generation() {
    use crate::feed::Index;
    let dir = tmp();
    let d = dir.path();
    let (user, vault) = (u(1), u(2));
    let a = Index::open(d, &[1, 2], 32).unwrap();
    put_doc(&a, 1, user, vault, u(3), 5);
    put_doc(&a, 2, user, vault, u(4), 5);
    assert!(a.finish_rebuild(1, &a.epoch(1).id).unwrap());
    let served = a.epoch(1);
    assert!(!served.rebuilding);
    let old2 = a.epoch(2);
    a.save_round((5, 1)).unwrap();
    drop(a);
    std::fs::write(d.join("g2/schema"), "999").unwrap();
    let b = Index::open(d, &[1, 2], 32).unwrap();
    assert_eq!(b.epoch(1), served);
    assert_eq!(points(b.gens[&1].of(&user)), HashSet::from([u(3)]));
    assert!(points(b.gens[&2].of(&user)).is_empty());
    let e2 = b.epoch(2);
    assert!(e2.rebuilding && e2.id != old2.id);
    assert_eq!(b.resume(), (5, 1));
}

// A crash in the middle of a gen 2 load: gen 1 comes back served with its
// docs; gen 2 comes back at the SAME epoch, still loading, with what it
// committed (the reconcile's walk, keyed by gen and epoch, resumes where it
// stopped rather than starting over), and nothing it had not committed.
#[test]
fn a_crash_mid_build_leaves_gen1_serving_and_gen2_resuming() {
    use crate::feed::{Index, Stats};
    let dir = tmp();
    let d = dir.path();
    let (user, vault) = (u(1), u(2));
    let a = Index::open(d, &[1, 2], 32).unwrap();
    put_doc(&a, 1, user, vault, u(3), 5);
    assert!(a.finish_rebuild(1, &a.epoch(1).id).unwrap());
    let loading = a.epoch(2);
    put_doc(&a, 2, user, vault, u(4), 6);
    let mut rows = Rows::new();
    rows.push(
        7,
        8,
        user,
        kwfeed::UPSERT,
        Some(vault),
        Some(u(51)),
        Some(u(5)),
        7,
        None,
    );
    for r in &mut rows.out {
        to_gen(r, 2);
    }
    let s2 = a.gens[&2].of(&user);
    s2.apply(&rows.out.iter().collect::<Vec<_>>(), MB, NOW)
        .unwrap();
    s2.crash();
    drop(a);

    let b = Index::open(d, &[1, 2], 32).unwrap();
    let stats = Stats::default();
    stats
        .ready
        .store(true, std::sync::atomic::Ordering::Relaxed);
    assert!(b.serving(1, &stats), "gen 1 went dark after a gen 2 crash");
    assert!(!b.serving(2, &stats));
    assert_eq!(b.epoch(2), loading);
    assert_eq!(points(b.gens[&1].of(&user)), HashSet::from([u(3)]));
    assert_eq!(points(b.gens[&2].of(&user)), HashSet::from([u(4)]));
}

// Rollback trap: a generation reopened after runs that did not hold it
// (KW_GENERATIONS=2 after the switch, then 1,2 to roll back) missed every
// feed row of those runs, deletes included. Under its old finished epoch
// it would serve that stale index; it must reload as a new epoch instead,
// while the generation that was held keeps serving.
#[test]
fn a_generation_reopened_after_runs_without_it_reloads() {
    use crate::feed::Index;
    let dir = tmp();
    let d = dir.path();
    let (user, vault) = (u(1), u(2));
    let a = Index::open(d, &[1, 2], 32).unwrap();
    put_doc(&a, 1, user, vault, u(3), 5);
    put_doc(&a, 2, user, vault, u(4), 5);
    assert!(a.finish_rebuild(1, &a.epoch(1).id).unwrap());
    assert!(a.finish_rebuild(2, &a.epoch(2).id).unwrap());
    a.save_round((5, 1)).unwrap();
    let (old1, served2) = (a.epoch(1), a.epoch(2));
    drop(a);

    // Gen 1 retired: rounds go by without it.
    let b = Index::open(d, &[2], 32).unwrap();
    assert_eq!(b.epoch(2), served2);
    b.save_round((9, 1)).unwrap();
    drop(b);

    let c = Index::open(d, &[1, 2], 32).unwrap();
    let e1 = c.epoch(1);
    assert!(e1.rebuilding && e1.id != old1.id, "gen 1 would serve stale");
    assert_eq!(c.epoch(2), served2, "gen 2 was held: it keeps serving");
    assert_eq!(c.resume(), (9, 1));
}

// A run of an older binary (gen 1 only) advances the round cursor without
// gen 2: gen 2 reloads when the newer binary comes back, gen 1 keeps
// serving. A crash between the `held` and `round` writes leaves `held`
// ahead, which is not a miss.
#[test]
fn rounds_an_older_binary_applied_reload_only_the_generations_it_lacked() {
    use crate::feed::Index;
    let dir = tmp();
    let d = dir.path();
    let (user, vault) = (u(1), u(2));
    let a = Index::open(d, &[1, 2], 32).unwrap();
    put_doc(&a, 1, user, vault, u(3), 5);
    assert!(a.finish_rebuild(1, &a.epoch(1).id).unwrap());
    assert!(a.finish_rebuild(2, &a.epoch(2).id).unwrap());
    a.save_round((5, 1)).unwrap();
    let (served1, served2) = (a.epoch(1), a.epoch(2));
    drop(a);

    // `held` written for (9, 1), then a crash before `round` moved.
    std::fs::write(d.join("held"), r#"{"gens":[1,2],"round":[9,1]}"#).unwrap();
    let b = Index::open(d, &[1, 2], 32).unwrap();
    assert_eq!((b.epoch(1), b.epoch(2)), (served1.clone(), served2.clone()));
    b.save_round((9, 1)).unwrap();
    drop(b);

    // The older binary writes only `round`.
    std::fs::write(d.join("round"), "[12,1]").unwrap();
    let c = Index::open(d, &[1, 2], 32).unwrap();
    assert_eq!(c.epoch(1), served1, "gen 1 was held by the older binary");
    let e2 = c.epoch(2);
    assert!(
        e2.rebuilding && e2.id != served2.id,
        "gen 2 would serve stale"
    );
}

// The first start of this binary over a dir an older binary ran last (no
// `held` file): gen 1 was held throughout and keeps serving, so the deploy
// starts no full reload of the served generation; any other kept
// generation is suspect and reloads.
#[test]
fn the_first_run_after_an_older_binary_reloads_gen2_and_keeps_gen1() {
    use crate::feed::Index;
    let dir = tmp();
    let d = dir.path();
    let (user, vault) = (u(1), u(2));
    let a = Index::open(d, &[1, 2], 32).unwrap();
    put_doc(&a, 1, user, vault, u(3), 5);
    assert!(a.finish_rebuild(1, &a.epoch(1).id).unwrap());
    assert!(a.finish_rebuild(2, &a.epoch(2).id).unwrap());
    a.save_round((5, 1)).unwrap();
    let (served1, served2) = (a.epoch(1), a.epoch(2));
    drop(a);

    // An older binary never wrote `held`, and moved the round on.
    let _ = std::fs::remove_file(d.join("held"));
    std::fs::write(d.join("round"), "[12,1]").unwrap();
    let b = Index::open(d, &[1, 2], 32).unwrap();
    assert_eq!(b.epoch(1), served1, "a deploy must not reload gen 1");
    let e2 = b.epoch(2);
    assert!(
        e2.rebuilding && e2.id != served2.id,
        "gen 2 would serve stale"
    );
    assert_eq!(b.resume(), (12, 1));
    drop(b);

    // Gen 1 alone with no record: nothing to reload.
    let _ = std::fs::remove_file(d.join("held"));
    let c = Index::open(d, &[1], 32).unwrap();
    assert_eq!(c.epoch(1), served1);
}

/// 300 tokens: 150 dims at frequency 2, about 30 KiB once built into a doc.
fn big_terms() -> Vec<u8> {
    kwfeed::pack((0..150).map(|i| (i, 2)))
}

/// Docs the heap budget lets wait in Tantivy's queue (~104 B per token).
fn budget_docs(b: WriterBudget) -> usize {
    b.heap_bytes / 104 / 300
}

// FastRaid bigtenant (#2927): one feed round of ~14k big chunks queued
// ~270 MiB of built docs in Tantivy's 10,000-doc indexing queue (anon 238
// to 513 MiB). A shard commits once the docs queued since its last commit
// reach the writer's heap budget; a crash after such a commit replays the
// round on top of it with stats still exact.
#[test]
fn a_big_feed_round_commits_before_its_queue_passes_the_heap_budget() {
    let dir = tmp();
    let (user, vault) = (u(1), u(2));
    let pts: Vec<Uuid> = (0..2000).map(|i| u(10_000 + i)).collect();
    let mut r = Rows::new();
    for (k, chunk) in pts.chunks(20).enumerate() {
        let xid = 10 + k as u64;
        let note = u(500 + k as u64);
        r.push(
            xid,
            xid + 1,
            user,
            kwfeed::DELETE_NOTE_EXCEPT,
            Some(vault),
            Some(note),
            None,
            1,
            Some(chunk.to_vec()),
        );
        for p in chunk {
            r.push(
                xid,
                xid + 1,
                user,
                kwfeed::UPSERT,
                Some(vault),
                Some(note),
                Some(*p),
                1,
                None,
            );
            r.out.last_mut().unwrap().terms = Some(big_terms());
        }
    }
    let refs: Vec<&Row> = r.out.iter().collect();
    let last = r.out.iter().map(|x| (x.xid, x.seq)).max().unwrap();
    {
        let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
        s.apply(&refs, MB, NOW).unwrap();
        let committed = s.dump().len();
        assert!(
            committed >= pts.len() - budget_docs(MB),
            "{committed} of {} docs committed: the rest waited in the queue",
            pts.len()
        );
        s.crash();
    }
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    s.apply(&refs, MB, NOW).unwrap();
    s.commit(last, 0, NOW, TTL).unwrap();
    assert_eq!(points(&s), pts.iter().copied().collect());
    assert_eq!(s.user_stats(&user), (2000, 2000 * 300));
}

#[test]
fn a_big_bulk_note_commits_before_its_queue_passes_the_heap_budget() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (user, vault) = (u(1), u(2));
    let pts: Vec<Uuid> = (0..2000).map(|i| u(10_000 + i)).collect();
    let mut n = bulk_note(vault, u(3), 5, &pts);
    for d in &mut n.docs {
        d.1 = big_terms();
    }
    s.bulk(&user, 1, &[n], MB, NOW, || true).unwrap().unwrap();
    let committed = s.dump().len();
    assert!(
        committed >= pts.len() - budget_docs(MB),
        "{committed} of {} docs committed: the rest waited in the queue",
        pts.len()
    );
    s.commit_here(NOW, TTL).unwrap();
    assert_eq!(points(&s), pts.iter().copied().collect());
    assert_eq!(s.user_stats(&user), (2000, 2000 * 300));
}

/// A search corpus with skewed (Zipf-like) term use, as real text has:
/// user `u(1)` with `docs` chunks over 3 vaults and docs/10 notes, user
/// `u(2)` (same shard, same dims, its own vault) with docs/4, committed in 3
/// rounds (several segments), then a round deleting every 7th point of
/// `u(1)` (deleted docs left in their segments).
struct SearchCorpus {
    _dir: tempfile::TempDir,
    s: Shard,
    vaults: Vec<Uuid>,
    notes: Vec<Uuid>,
}

fn zipf_terms(rng: &mut StdRng) -> Vec<u8> {
    let n = rng.random_range(3..12);
    let mut dims = BTreeMap::new();
    for _ in 0..n {
        // Inverse-CDF draw of a ~1/rank distribution over 400 dims.
        let x: f64 = rng.random_range(0.0..1.0);
        let dim = (400f64.powf(x) - 1.0) as u32;
        *dims.entry(dim).or_insert(0u32) += rng.random_range(1..4);
    }
    kwfeed::pack(dims)
}

fn search_corpus(docs: u64) -> SearchCorpus {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let mut rng = StdRng::seed_from_u64(11);
    let (a, b) = (u(1), u(2));
    let vaults: Vec<Uuid> = (0..3).map(|i| Uuid::from_u64_pair(20, i)).collect();
    let vb = Uuid::from_u64_pair(21, 0);
    let notes: Vec<Uuid> = (0..docs / 10).map(|i| Uuid::from_u64_pair(30, i)).collect();
    let row = |seq: i64, user: Uuid, op: i16, vault: Uuid, note: Uuid, point: Uuid, terms| Row {
        seq,
        xid: seq as u64,
        xmax: seq as u64 + 1,
        user,
        gen: 1,
        op,
        vault: Some(vault),
        note: Some(note),
        point: Some(point),
        stamp: 1,
        terms,
        keep: None,
    };
    let mut rows = Vec::new();
    let mut seq = 0;
    let mut next = || {
        seq += 1;
        seq
    };
    for i in 0..docs {
        let note = notes[(i / 10) as usize];
        let p = Uuid::from_u64_pair(40, i);
        rows.push(row(
            next(),
            a,
            kwfeed::UPSERT,
            vaults[((i / 10) % 3) as usize],
            note,
            p,
            Some(zipf_terms(&mut rng)),
        ));
        if i % 4 == 0 {
            let (nb, pb) = (Uuid::from_u64_pair(31, i / 40), Uuid::from_u64_pair(41, i));
            rows.push(row(
                next(),
                b,
                kwfeed::UPSERT,
                vb,
                nb,
                pb,
                Some(zipf_terms(&mut rng)),
            ));
        }
    }
    let third = rows.len() / 3 + 1;
    for part in rows.chunks(third) {
        apply_all(&s, part);
    }
    let dels: Vec<Row> = (0..docs)
        .filter(|i| i % 7 == 0)
        .map(|i| {
            let (note, p) = (notes[(i / 10) as usize], Uuid::from_u64_pair(40, i));
            row(
                next(),
                a,
                kwfeed::DELETE_POINTS,
                vaults[((i / 10) % 3) as usize],
                note,
                p,
                None,
            )
        })
        .collect();
    apply_all(&s, &dels);
    SearchCorpus {
        _dir: dir,
        s,
        vaults,
        notes,
    }
}

/// Same hits as the reference (unpruned) query: same length, each hit's
/// score equal to the reference's within float noise, and every hit
/// strictly above the K-th score present in both (ties at the cut may pick
/// different docs).
fn assert_same_hits(got: &[(Uuid, f32)], want: &[(Uuid, f32)], what: &str) {
    assert_eq!(got.len(), want.len(), "{what}: hit count");
    let near = |x: f32, y: f32| (x - y).abs() <= 1e-4 * x.abs().max(1.0);
    for (i, (g, w)) in got.iter().zip(want).enumerate() {
        assert!(
            near(g.1, w.1),
            "{what}: score at rank {i}: {} vs {}",
            g.1,
            w.1
        );
    }
    let Some(cut) = want.last().map(|w| w.1) else {
        return;
    };
    let above = |h: &[(Uuid, f32)]| -> BTreeSet<Uuid> {
        h.iter().filter(|x| !near(x.1, cut)).map(|x| x.0).collect()
    };
    assert_eq!(above(got), above(want), "{what}: hits above the cut");
}

// Bigtenant p95: search answers exactly what the one-BooleanQuery
// reference did, for every vault set, include / exclude filter and limit,
// over several segments with deleted docs and a second user on the same
// dims.
#[test]
fn search_matches_the_reference_query_under_every_filter() {
    let c = search_corpus(3000);
    let (a, v) = (u(1), &c.vaults);
    let other = Uuid::from_u64_pair(21, 0);
    let vault_sets: Vec<Vec<Uuid>> = vec![
        vec![v[0]],
        vec![v[1], v[2]],
        v.clone(),
        vec![other],
        vec![v[0], other],
    ];
    let some: Vec<Uuid> = c.notes.iter().step_by(3).copied().collect();
    let few: Vec<Uuid> = c.notes.iter().take(4).copied().collect();
    let unknown = vec![Uuid::from_u64_pair(99, 1)];
    let includes: Vec<Option<&[Uuid]>> =
        vec![None, Some(&some), Some(&few), Some(&unknown), Some(&[])];
    let excludes: Vec<&[Uuid]> = vec![&[], &few, &some];
    let queries: Vec<Vec<u32>> = vec![
        vec![0],
        vec![1, 0],
        vec![5, 9, 33],
        vec![0, 1, 2, 3, 4, 5, 6, 7],
        vec![250, 399],
        vec![7, 7, 7],
        vec![12345],
    ];
    for q in &queries {
        for vs in &vault_sets {
            for inc in &includes {
                for exc in &excludes {
                    for limit in [1, 10, 100] {
                        let what = format!(
                            "q={q:?} vaults={} inc={:?} exc={} limit={limit}",
                            vs.len(),
                            inc.map(|i| i.len()),
                            exc.len()
                        );
                        let got =
                            c.s.search(&a, vs, SearchTerms::terms(q), *inc, exc, limit)
                                .unwrap();
                        let want =
                            c.s.search_reference(&a, vs, SearchTerms::terms(q), *inc, exc, limit)
                                .unwrap();
                        assert_same_hits(&got, &want, &what);
                    }
                }
            }
        }
    }
    // The other user sees only its own docs, never u(1)'s on shared dims.
    let mine: HashSet<Uuid> =
        c.s.search(
            &u(2),
            &[other],
            SearchTerms::terms(&[0, 1, 2]),
            None,
            &[],
            1000,
        )
        .unwrap()
        .into_iter()
        .map(|h| h.0)
        .collect();
    assert!(!mine.is_empty() && mine.iter().all(|p| p.as_u64_pair().0 == 41));
}

// Bigtenant p95 root cause: top-k search scored every doc matching any
// query term (and rebuilt a bitset of the whole vault per query). With
// Block-WAND it skips blocks that cannot reach the top k: on a 30k-chunk
// tenant a 10-hit search of common terms scores well under half of the
// matching docs.
#[test]
fn top_k_search_skips_docs_that_cannot_reach_the_top() {
    let c = search_corpus(30_000);
    let (a, v) = (u(1), &c.vaults);
    let q = [0, 1, 2, 3];
    let matching =
        c.s.search_reference(&a, v, SearchTerms::terms(&q), None, &[], 100_000)
            .unwrap()
            .len() as u64;
    c.s.scored.store(0, std::sync::atomic::Ordering::Relaxed);
    let got =
        c.s.search(&a, v, SearchTerms::terms(&q), None, &[], 10)
            .unwrap();
    let scored = c.s.scored.load(std::sync::atomic::Ordering::Relaxed);
    assert_eq!(got.len(), 10);
    assert!(
        scored > 0 && scored * 2 < matching,
        "scored {scored} of {matching} matching docs for 10 hits"
    );
}

// Bigtenant p95, narrow scopes: Block-WAND's bar only rises from docs the
// filter keeps, so a 4-note include or a 5-doc vault of a 30k-chunk tenant
// scored every tenant doc holding a query term. The scope now drives the
// search: it scores only the scope's docs, with the reference's answer.
#[test]
fn a_narrow_scope_scores_only_its_own_docs() {
    let c = search_corpus(30_000);
    let a = u(1);
    let q = [0, 1, 2, 3];
    let few: Vec<Uuid> = c.notes.iter().take(4).copied().collect();
    c.s.scored.store(0, std::sync::atomic::Ordering::Relaxed);
    let got =
        c.s.search(&a, &c.vaults, SearchTerms::terms(&q), Some(&few), &[], 100)
            .unwrap();
    let scored = c.s.scored.load(std::sync::atomic::Ordering::Relaxed);
    let want =
        c.s.search_reference(&a, &c.vaults, SearchTerms::terms(&q), Some(&few), &[], 100)
            .unwrap();
    assert_same_hits(&got, &want, "include of 4 notes");
    assert!(scored <= 40, "scored {scored} docs for a 40-chunk include");

    let small = Uuid::from_u64_pair(22, 0);
    let rows: Vec<Row> = (0..5)
        .map(|i| Row {
            seq: 1_000_000 + i,
            xid: 1_000_000 + i as u64,
            xmax: 1_000_001 + i as u64,
            user: a,
            gen: 1,
            op: kwfeed::UPSERT,
            vault: Some(small),
            note: Some(Uuid::from_u64_pair(32, 0)),
            point: Some(Uuid::from_u64_pair(42, i as u64)),
            stamp: 1,
            terms: Some(kwfeed::pack([(0, 1), (1, 1), (2, 1), (3, 1)])),
            keep: None,
        })
        .collect();
    apply_all(&c.s, &rows);
    c.s.scored.store(0, std::sync::atomic::Ordering::Relaxed);
    let got =
        c.s.search(&a, &[small], SearchTerms::terms(&q), None, &[], 10)
            .unwrap();
    let scored = c.s.scored.load(std::sync::atomic::Ordering::Relaxed);
    let want =
        c.s.search_reference(&a, &[small], SearchTerms::terms(&q), None, &[], 10)
            .unwrap();
    assert_same_hits(&got, &want, "5-doc vault");
    assert_eq!(got.len(), 5);
    assert!(scored <= 5, "scored {scored} docs for a 5-doc vault");
}

// Bigtenant A/B: a 10k-note include (5% of the tenant's docs) took the
// narrow path, which turns Block-WAND off and scores every in-scope doc
// holding a query term: p95 159 ms against about 100 ms with the filter
// checked per doc. A 4-note include still drives the search; a 5% include
// keeps Block-WAND, with the reference's answer.
#[test]
fn a_wide_include_keeps_block_wand() {
    let c = search_corpus(30_000);
    let a = u(1);
    let q = [0, 1, 2, 3];
    let few: Vec<Uuid> = c.notes.iter().take(4).copied().collect();
    let wide: Vec<Uuid> = c.notes.iter().step_by(20).copied().collect();
    assert!(
        c.s.scope_drives(&a, &c.vaults, Some(&few)),
        "a 4-note include drives the search"
    );
    assert!(
        !c.s.scope_drives(&a, &c.vaults, Some(&wide)),
        "a {}-note include (5% of the tenant) keeps Block-WAND",
        wide.len()
    );
    let got =
        c.s.search(&a, &c.vaults, SearchTerms::terms(&q), Some(&wide), &[], 10)
            .unwrap();
    let want =
        c.s.search_reference(&a, &c.vaults, SearchTerms::terms(&q), Some(&wide), &[], 10)
            .unwrap();
    assert_same_hits(&got, &want, "include of 5% of the notes");
}

// The reconcile's checksum (Engram#2873 follow-up): per note the wrapping
// sum of `point_digest` over its live docs, per user the same over every
// note plus the doc count. Embedded point ids are content-derived (v5 of the
// chunk fingerprint), so a changed chunk changes the digest at an equal
// count; floor point ids are not (Engram#2933).
#[test]
fn digests_sum_each_live_point_per_note_and_per_user() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (user, other, vault) = (u(1), u(2), u(3));
    let (n1, n2) = (Uuid::from_u64_pair(1, 1), Uuid::from_u64_pair(1, 2));
    let (a, b, c) = (u(10), u(11), u(12));
    push_bulk(
        &s,
        &user,
        &[
            bulk_note(vault, n2, 1, &[a, b]),
            bulk_note(vault, n1, 1, &[c]),
        ],
        NOW,
    );
    push_bulk(&s, &other, &[bulk_note(u(4), u(5), 1, &[u(13)])], NOW);
    let d2 = point_digest(&a).wrapping_add(point_digest(&b));
    assert_eq!(
        s.note_digests(&user, None, None, 10).unwrap(),
        vec![(n1, vault, 1, point_digest(&c)), (n2, vault, 2, d2)]
    );
    assert_eq!(
        s.user_digest(&user).unwrap(),
        (3, d2.wrapping_add(point_digest(&c)))
    );
    assert_eq!(s.user_digest(&u(9)).unwrap(), (0, 0), "no docs: zero");
    // Same count, another point (the chunk's text changed): another digest.
    push_bulk(&s, &user, &[bulk_note(vault, n1, 2, &[u(14)])], NOW);
    assert_eq!(
        s.note_digests(&user, None, None, 1).unwrap(),
        vec![(n1, vault, 1, point_digest(&u(14)))]
    );
    assert_eq!(point_digest(&Uuid::from_u64_pair(6, 3)), 5, "hi XOR lo");
}

// The unedited Welcome note's points are docs with no terms (security F3;
// the reconcile's digest needs the point set). They hold no term, so they
// must not count toward the user's BM25 stats either: N and total length
// equal a user holding only the real doc, on add and on delete.
#[test]
fn empty_docs_do_not_count_toward_user_stats() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (user, vault, welcome, note, real) = (u(1), u(2), u(3), u(4), u(10));
    let empty = [u(20), u(21), u(22)];
    let mut seed = bulk_note(vault, welcome, 1, &empty);
    seed.docs = empty.iter().map(|p| (*p, Vec::new())).collect();
    push_bulk(&s, &user, &[seed, bulk_note(vault, note, 1, &[real])], NOW);
    let one = (1, len_of(&terms_of(&real)));
    assert_eq!(s.user_stats(&user), one, "empty docs counted on add");
    assert_eq!(s.note_digests(&user, None, None, 10).unwrap()[0].2, 3);
    // The Welcome note's empty docs go (gone note: empty keep set).
    let mut gone = bulk_note(vault, welcome, 2, &[]);
    gone.docs = Vec::new();
    push_bulk(&s, &user, &[gone], NOW);
    assert_eq!(s.user_stats(&user), one, "empty docs counted on delete");
}

/// An upsert row of `terms` (dim -> tf) for the exactness tests.
fn up(
    seq: i64,
    user: Uuid,
    vault: Uuid,
    note: Uuid,
    point: Uuid,
    terms: &BTreeMap<u32, u32>,
) -> Row {
    Row {
        seq,
        xid: seq as u64,
        xmax: seq as u64 + 1,
        user,
        gen: 1,
        op: kwfeed::UPSERT,
        vault: Some(vault),
        note: Some(note),
        point: Some(point),
        stamp: 1,
        terms: Some(kwfeed::pack(terms.iter().map(|(d, n)| (*d, *n)))),
        keep: None,
    }
}

// Quality eval 2026-12-16, query x019 in a shard with 200 fillers: top-40
// dropped a doc scoring 3.57845 for one scoring 3.57581. Tantivy keeps per
// block the (length, tf) pair that maximises BM25 under the segment's
// average length; the server scores with the user's. Here the segment's
// average is about 1.1 (a filler tenant's 1-token docs) and the user's
// about 146, so block 1's stored pair is a 1-token doc while its 400-token doc
// with tf 20 scores higher. Block 0's medium doc raised the bar above the
// stored pair and Block-WAND skipped block 1. Docs of the same user in
// another vault, scoring higher still, sit in block 0: the filter rejects
// them and they must not raise the bar either.
#[test]
fn block_wand_finds_a_doc_the_segment_block_max_misses() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (a, b) = (u(1), u(2));
    let (va, vo, vb) = (u(3), u(4), u(5));
    // The user: one note per doc, so a note never spans two vaults. The
    // filler: 100 docs a note, to keep note markers few.
    let note = |user: Uuid, i: u64| {
        let lo = if user == a { i } else { (1 << 40) | (i / 100) };
        Uuid::from_u64_pair(60, lo)
    };
    let point = |i: u64| Uuid::from_u64_pair(61, i);
    let t = |pairs: &[(u32, u32)]| pairs.iter().copied().collect::<BTreeMap<_, _>>();
    let (mut seq, mut i) = (0i64, 0u64);
    let mut row = |user: Uuid, vault: Uuid, terms: BTreeMap<u32, u32>| {
        seq += 1;
        i += 1;
        up(seq, user, vault, note(user, i), point(i), &terms)
    };
    // Segment 1: the user's long docs (no query term) set the user's
    // average length; filler docs of another tenant.
    let mut seg1: Vec<Row> = (0..20).map(|_| row(a, va, t(&[(1, 2000)]))).collect();
    seg1.extend((0..2000).map(|_| row(b, vb, t(&[(0, 1)]))));
    // Segment 2: block 0 (128 docs of term 0): the medium doc first, 3
    // other-vault docs, 1-token docs; block 1: 1-token docs around the best
    // doc; a partial block 2; then 10k 1-token filler docs.
    let short = t(&[(0, 1)]);
    let mut seg2 = vec![row(a, va, t(&[(0, 3), (2, 37)]))];
    seg2.extend((0..3).map(|_| row(a, vo, t(&[(0, 30), (3, 370)]))));
    seg2.extend((0..124).map(|_| row(a, va, short.clone())));
    seg2.extend((0..64).map(|_| row(a, va, short.clone())));
    let top = row(a, va, t(&[(0, 20), (3, 380)]));
    let best = top.point.unwrap();
    seg2.push(top);
    seg2.extend((0..63 + 10).map(|_| row(a, va, short.clone())));
    // A second query term, only in a doc the vault filter rejects: a
    // two-term union (x019 had two terms) runs the multi-term Block-WAND.
    seg2.push(row(a, vo, t(&[(9, 1)])));
    seg2.extend((0..10_000).map(|_| row(b, vb, t(&[(0, 1)]))));
    // One segment per batch: the default budget never flushes these early,
    // and two segments of similar size with no deletes are not merged.
    let apply = |rows: &[Row]| {
        let refs: Vec<&Row> = rows.iter().collect();
        s.apply(&refs, WriterBudget::DEFAULT, NOW).unwrap();
        let last = rows.iter().map(|r| (r.xid, r.seq)).max().unwrap();
        s.commit(last, 0, NOW, TTL).unwrap();
        s.segment_stats().0
    };
    let after1 = apply(&seg1);
    let after2 = apply(&seg2);
    assert!(after2 >= 2, "a multi-segment shard: {after1} then {after2}");
    let want = s
        .search_reference(&a, &[va], SearchTerms::terms(&[0, 9]), None, &[], 5)
        .unwrap();
    assert_eq!(want[0].0, best, "the 400-token doc is the true top hit");
    for limit in 1..=5 {
        let got = s
            .search(&a, &[va], SearchTerms::terms(&[0, 9]), None, &[], limit)
            .unwrap();
        let want = s
            .search_reference(&a, &[va], SearchTerms::terms(&[0, 9]), None, &[], limit)
            .unwrap();
        assert_same_hits(&got, &want, &format!("limit {limit}"));
    }
}

// Pruned top-k equals the unpruned reference over random multi-segment,
// multi-tenant shards with deletes, vault, include and exclude filters,
// and doc lengths that put the user's average length both above and below
// each segment's (the block-max undershoot goes both ways).
#[test]
fn pruned_top_k_matches_exhaustive_on_random_shards() {
    pruned_top_k_property(false);
}

// The same over gen 2 rows: a third of the docs merged (body in `tm`,
// normalized against `m` x the user's average), and a random `m` and
// `m_body` per query. The per-field slack must keep every pruned answer
// exact.
#[test]
fn pruned_top_k_matches_exhaustive_with_merged_fields() {
    pruned_top_k_property(true);
}

fn pruned_top_k_property(fields: bool) {
    // KW_PROP_SEEDS widens the run (FastRaid: 10k seeds, Engram#3028).
    let seeds: u64 = std::env::var("KW_PROP_SEEDS")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(16);
    for seed in 0..seeds {
        let mut rng = StdRng::seed_from_u64(1000 + seed);
        let dir = tmp();
        let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
        // 0: the searched tenant, short docs and 100-800 token docs; 1: a
        // filler of 1-4 token docs; 2: a filler of 500-1500 token docs. Each segment
        // mixes them in random amounts, so its average length lands above
        // or below tenant 0's.
        let users: Vec<Uuid> = (0..3).map(|k| u(100 + k)).collect();
        let vaults: Vec<Uuid> = (0..3).map(|k| Uuid::from_u64_pair(70, k)).collect();
        let notes: Vec<Uuid> = (0..80).map(|k| Uuid::from_u64_pair(71, k)).collect();
        let mut seq = 0i64;
        let mut live: Vec<(Uuid, Uuid, Uuid, Uuid)> = Vec::new();
        let segments = rng.random_range(2..5);
        for _ in 0..segments {
            let counts = [
                rng.random_range(200..700),
                rng.random_range(0..3000),
                rng.random_range(0..300),
            ];
            let mut order: Vec<usize> = (0..3).flat_map(|k| vec![k; counts[k]]).collect();
            for x in (1..order.len()).rev() {
                order.swap(x, rng.random_range(0..=x));
            }
            let mut rows = Vec::new();
            for k in order {
                // Short docs hold a query term once or twice, long docs many
                // times: the user's average length ranks the long ones first,
                // a short segment average the short ones.
                let long = match k {
                    0 => rng.random_bool(0.3),
                    1 => false,
                    _ => true,
                };
                let mut terms = BTreeMap::new();
                for _ in 0..rng.random_range(1..3) {
                    let x: f64 = rng.random_range(0.0..1.0);
                    let dim = (10f64.powf(x) - 1.0) as u32;
                    let tf = if long {
                        rng.random_range(5..60)
                    } else {
                        rng.random_range(1..3)
                    };
                    *terms.entry(dim).or_insert(0) += tf;
                }
                let pad = match (k, long) {
                    (0, true) => rng.random_range(100..800),
                    (_, true) => rng.random_range(500..1500),
                    _ => rng.random_range(0..2),
                };
                if pad > 0 {
                    terms.insert(500, pad);
                }
                seq += 1;
                let (v, n) = (
                    vaults[rng.random_range(0..vaults.len())],
                    notes[rng.random_range(0..notes.len())],
                );
                let p = Uuid::from_u64_pair(72, seq as u64);
                let mut row = up(seq, users[k], v, n, p, &terms);
                if fields {
                    row.gen = 2;
                    row.terms = Some(kwfeed::pack_v2(rng.random_bool(0.3), terms.clone(), []));
                }
                rows.push(row);
                live.push((users[k], v, n, p));
            }
            apply_all(&s, &rows);
            // Delete about a tenth of the live docs so far.
            let mut dels = Vec::new();
            live.retain(|&(user, v, n, p)| {
                if rng.random_bool(0.1) {
                    seq += 1;
                    dels.push(Row {
                        seq,
                        xid: seq as u64,
                        xmax: seq as u64 + 1,
                        user,
                        gen: 1,
                        op: kwfeed::DELETE_POINTS,
                        vault: Some(v),
                        note: Some(n),
                        point: Some(p),
                        stamp: 1,
                        terms: None,
                        keep: None,
                    });
                    false
                } else {
                    true
                }
            });
            if !dels.is_empty() {
                apply_all(&s, &dels);
            }
        }
        for _ in 0..60 {
            let user = users[if rng.random_bool(0.8) {
                0
            } else {
                rng.random_range(1..3)
            }];
            let vs: Vec<Uuid> = vaults
                .iter()
                .filter(|_| rng.random_bool(0.6))
                .copied()
                .collect();
            let pick = |rng: &mut StdRng, p: f64| -> Vec<Uuid> {
                notes
                    .iter()
                    .filter(|_| rng.random_bool(p))
                    .copied()
                    .collect()
            };
            let inc = rng.random_bool(0.2).then(|| pick(&mut rng, 0.5));
            let exc = if rng.random_bool(0.2) {
                pick(&mut rng, 0.2)
            } else {
                Vec::new()
            };
            let q: Vec<u32> = (0..rng.random_range(1..4))
                .map(|_| rng.random_range(0..10))
                .collect();
            let limit = [1, 2, 3, 5, 10, 40][rng.random_range(0..6)];
            let rank = if fields {
                Rank {
                    m: [1.0, 1.3, 2.0, 4.0][rng.random_range(0..4)],
                    m_body: [1.0, 1.5, 3.0][rng.random_range(0..3)],
                }
            } else {
                Rank::default()
            };
            let what = format!(
                "seed={seed} q={q:?} vaults={} inc={:?} exc={} limit={limit} {rank:?}",
                vs.len(),
                inc.as_ref().map(Vec::len),
                exc.len()
            );
            let terms = SearchTerms::terms(&q).with_rank(rank);
            let got = s
                .search(&user, &vs, terms, inc.as_deref(), &exc, limit)
                .unwrap();
            let want = s
                .search_reference(&user, &vs, terms, inc.as_deref(), &exc, limit)
                .unwrap();
            assert_same_hits(&got, &want, &what);
        }
    }
}

// The Block-WAND slack copies Tantivy's private BM25 constants: a Tantivy
// upgrade that changes them fails here instead of silently voiding the
// bound (review of Engram#3028).
#[test]
fn bm25_constants_match_tantivy() {
    use crate::shard::{BM25_B, BM25_K1};
    let (df, n) = (10.0f32, 100.0f32);
    let w = tantivy::query::Bm25Weight::for_one_term(df as u64, n as u64, 20.0);
    let idf = (1.0 + (n - df + 0.5) / (df + 0.5)).ln();
    let near = |x: f32, y: f32| (x - y).abs() <= 1e-5 * y.abs();
    // `max_score` is `score(255, 2_013_265_944)` and fieldnorm id 255 is
    // that same length, so the length term does not vanish: tf factor
    // L / (L + K1 (1 - B + B L / avg)), about 0.957 at avg 20.
    let l = 2_013_265_944u32 as f32;
    let max = idf * (1.0 + BM25_K1) * l / (l + BM25_K1 * (1.0 - BM25_B + BM25_B * l / 20.0));
    assert!(near(w.max_score(), max), "K1 and B at max_score");
    // Fieldnorm id 0 is length 0: tf / (tf + K1 (1 - B)).
    for tf in [1u32, 3, 9] {
        let t = tf as f32;
        let want = idf * (1.0 + BM25_K1) * t / (t + BM25_K1 * (1.0 - BM25_B));
        assert!(near(w.score(0, tf), want), "B at tf {tf}");
    }
}

/// A gen 2 (kwfeed v2) upsert: body terms and word pairs.
fn up_v2(
    seq: i64,
    user: Uuid,
    vault: Uuid,
    point: Uuid,
    body: &[(u32, u32)],
    pairs: &[(u32, u32)],
) -> Row {
    Row {
        gen: 2,
        terms: Some(kwfeed::pack_v2(false, body.to_vec(), pairs.to_vec())),
        ..up(
            seq,
            user,
            vault,
            Uuid::from_u64_pair(70, seq as u64),
            point,
            &BTreeMap::new(),
        )
    }
}

fn quoted(terms: &[u32], w: f32) -> Pairs<'_> {
    Pairs {
        quoted: terms,
        w_quoted: w,
        ..Pairs::default()
    }
}

// Index vnext word pairs: two docs with the same body terms and lengths
// tie on a plain query; the one holding the query's pair ranks first once
// the pair is sent, by a bounded boost, and the other doc's score does not
// move (pairs live in `tp`, so body norms and stats are untouched).
#[test]
fn a_pair_ranks_the_exact_pair_higher_and_moves_no_body_score() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (user, vault) = (u(1), u(2));
    let (hit, other) = (u(10), u(11));
    let body = [(1, 1), (2, 1), (3, 4)];
    let mut rows = vec![
        up_v2(1, user, vault, hit, &body, &[(100, 1), (101, 1)]),
        up_v2(2, user, vault, other, &body, &[(102, 1), (103, 1)]),
    ];
    // Filler docs so the pair and body idfs are realistic.
    for i in 0..50 {
        rows.push(up_v2(
            10 + i,
            user,
            vault,
            u(100 + i as u64),
            &[(3, 2), (9, 1)],
            &[(104, 1)],
        ));
    }
    apply_all(&s, &rows);
    let plain = s
        .search(&user, &[vault], SearchTerms::terms(&[1, 2]), None, &[], 10)
        .unwrap();
    assert_eq!(plain.len(), 2);
    assert_eq!(plain[0].1, plain[1].1, "same body, same score: {plain:?}");
    let boosted = s
        .search(
            &user,
            &[vault],
            SearchTerms::terms(&[1, 2]).with_pairs(quoted(&[100], 2.0)),
            None,
            &[],
            10,
        )
        .unwrap();
    assert_eq!(boosted[0].0, hit);
    let other_score = boosted.iter().find(|h| h.0 == other).unwrap().1;
    assert_eq!(
        other_score, plain[0].1,
        "a doc without the pair keeps its score"
    );
    // Bounded: a pair adds at most w * idf * (K1 + 1), never unbounded tf.
    let n = 52.0f32;
    let idf_max = (1.0 + (n - 1.0 + 0.5) / (1.0 + 0.5)).ln();
    let lift = boosted[0].1 - plain[0].1;
    assert!(
        lift > 0.0 && lift <= 2.0 * idf_max * 2.2 * 1.001,
        "lift {lift}"
    );
    // The low adjacent weight lifts less than the quoted one; 0 sends nothing.
    let adjacent = |w| Pairs {
        adjacent: &[100],
        w_adjacent: w,
        ..Pairs::default()
    };
    let low = s
        .search(
            &user,
            &[vault],
            SearchTerms::terms(&[1, 2]).with_pairs(adjacent(0.3)),
            None,
            &[],
            10,
        )
        .unwrap();
    assert_eq!(low[0].0, hit);
    assert!(low[0].1 - plain[0].1 < lift);
    let off = s
        .search(
            &user,
            &[vault],
            SearchTerms::terms(&[1, 2]).with_pairs(adjacent(0.0)),
            None,
            &[],
            10,
        )
        .unwrap();
    assert_eq!(off, plain);
    // Pruned search equals the unpruned reference with pairs on.
    let want = s
        .search_reference(
            &user,
            &[vault],
            SearchTerms::terms(&[1, 2, 3]).with_pairs(quoted(&[100, 104], 2.0)),
            None,
            &[],
            5,
        )
        .unwrap();
    let got = s
        .search(
            &user,
            &[vault],
            SearchTerms::terms(&[1, 2, 3]).with_pairs(quoted(&[100, 104], 2.0)),
            None,
            &[],
            5,
        )
        .unwrap();
    assert_same_hits(&got, &want, "pairs");
}

// Pair tokens are their own user total: added on upsert, taken off on
// delete, and never counted in the body token total.
#[test]
fn pair_tokens_keep_their_own_user_total() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (user, vault) = (u(1), u(2));
    apply_all(
        &s,
        &[up_v2(
            1,
            user,
            vault,
            u(10),
            &[(1, 2), (2, 1)],
            &[(100, 3), (101, 1)],
        )],
    );
    assert_eq!(s.user_stats(&user), (1, 3));
    assert_eq!(s.user_pair_tokens(&user), 4);
    let mut del = up(
        2,
        user,
        vault,
        Uuid::from_u64_pair(70, 1),
        u(10),
        &BTreeMap::new(),
    );
    del.op = kwfeed::DELETE_POINTS;
    del.note = None;
    del.terms = None;
    apply_all(&s, &[del]);
    assert_eq!(s.user_stats(&user), (0, 0));
    assert_eq!(s.user_pair_tokens(&user), 0);
}

// A gen 1 row is v1 (no pairs, a v2 column there is malformed) and a gen 2
// row is v2: kwsearch picks the codec by the row's generation.
#[test]
fn the_codec_follows_the_row_generation() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (user, vault) = (u(1), u(2));
    let mut bad = up_v2(1, user, vault, u(10), &[(1, 1)], &[(100, 1)]);
    bad.gen = 1;
    let refs = [&bad];
    let a = s.apply(&refs, MB, NOW).unwrap();
    s.commit((1, 1), 0, NOW, TTL).unwrap();
    assert!(
        points(&s).is_empty(),
        "v2 bytes on a gen 1 row are refused: {a:?}"
    );
    apply_all(&s, &[up_v2(2, user, vault, u(11), &[(1, 1)], &[(100, 1)])]);
    assert_eq!(points(&s), HashSet::from([u(11)]));
    assert_eq!(s.user_pair_tokens(&user), 1);
}

// Gen 1 keeps today's schema byte for byte (rollback opens it with the
// pre-pairs binary): no pair field, v1 rows, and pairs in a search change
// nothing. An existing index always opens with the schema it holds.
#[test]
fn gen_1_keeps_its_schema_and_ignores_pairs() {
    let dir = tmp();
    let s = Shard::open_gen(dir.path(), 1, WriterPool::unbounded()).unwrap();
    let body: BTreeMap<u32, u32> = BTreeMap::from([(1, 1), (2, 1)]);
    apply_all(&s, &[up(1, u(1), u(2), u(3), u(10), &body)]);
    let terms = [1, 2];
    let ask = |s: &Shard, pairs| {
        s.search(
            &u(1),
            &[u(2)],
            SearchTerms::terms(&terms).with_pairs(pairs),
            None,
            &[],
            10,
        )
        .unwrap()
    };
    let plain = ask(&s, Pairs::default());
    assert_eq!(plain.len(), 1);
    assert_eq!(ask(&s, quoted(&[100], 2.0)), plain);
    s.close_writer();
    drop(s);
    let names = |schema: &tantivy::schema::Schema| {
        schema
            .fields()
            .map(|(_, e)| e.name().to_string())
            .collect::<Vec<_>>()
    };
    let on_disk = tantivy::Index::open_in_dir(dir.path()).unwrap().schema();
    assert_eq!(
        names(&on_disk),
        [
            "t", "point", "note", "vault", "user", "unote", "ph", "pl", "len", "crc", "vh", "vl",
            "mnote", "muser", "mvault", "stamp", "mhaskeep", "mkeep", "mexp", "mat", "suser",
            "sdocs", "stokens"
        ]
    );
    assert_eq!(on_disk, crate::shard::schema_for(1).0);
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    assert_eq!(ask(&s, quoted(&[100], 2.0)), plain);
    // A new gen 2 index has the pair and merged body fields, last, and no
    // heading field (quality gate 2026-12-18: it hurt at every weight). Its
    // vault is one column (schema v5), so no `vh` / `vl`.
    assert_eq!(
        names(&crate::shard::schema_for(2).0)[21..],
        ["tp", "lenp", "stokens_p", "tm"]
    );
}

/// A gen 2 upsert carrying the merged flag.
fn up_fields(seq: i64, user: Uuid, vault: Uuid, point: Uuid, doc: kwfeed::Doc) -> Row {
    Row {
        terms: Some(kwfeed::pack_v2(doc.merged, doc.body, doc.pairs)),
        ..up_v2(seq, user, vault, point, &[], &[])
    }
}

/// Tantivy's BM25 of one term at an exactly representable length (fieldnorm
/// ids are exact below 40 tokens), from the constants the slack mirrors.
fn bm25(df: u64, n: u64, tf: u32, len: u32, avg: f32) -> f32 {
    use crate::shard::{BM25_B, BM25_K1};
    let idf = (1.0 + ((n - df) as f32 + 0.5) / (df as f32 + 0.5)).ln();
    let tf = tf as f32;
    idf * (1.0 + BM25_K1) * tf / (tf + BM25_K1 * (1.0 - BM25_B + BM25_B * len as f32 / avg))
}

fn score_of(hits: &[(Uuid, f32)], p: Uuid) -> f32 {
    hits.iter().find(|h| h.0 == p).map(|h| h.1).unwrap()
}

fn ranked(s: &Shard, user: &Uuid, vault: &Uuid, terms: &[u32], rank: Rank) -> Vec<(Uuid, f32)> {
    s.search(
        user,
        &[*vault],
        SearchTerms::terms(terms).with_rank(rank),
        None,
        &[],
        10,
    )
    .unwrap()
}

// Index vnext, merged chunks: a merged chunk's body lands in `tm`, shares
// the body IDF with `t` (df counts both fields), and normalizes against the
// user's average length stretched by `m`; an unmerged chunk normalizes
// against `m_body` x the average. Both 1 is today's ranking exactly.
#[test]
fn a_merged_chunk_normalizes_against_m_times_the_average() {
    let dir = tmp();
    let s = Shard::open(dir.path(), WriterPool::unbounded()).unwrap();
    let (a, v) = (u(1), u(2));
    let (plain, merged, filler) = (u(10), u(11), u(12));
    let body = vec![(1, 2), (9, 8)];
    let doc = |merged: bool, body: Vec<(u32, u32)>| kwfeed::Doc {
        body,
        merged,
        ..kwfeed::Doc::default()
    };
    apply_all(
        &s,
        &[
            up_fields(1, a, v, plain, doc(false, body.clone())),
            up_fields(2, a, v, merged, doc(true, body)),
            up_fields(3, a, v, filler, doc(false, vec![(5, 30)])),
        ],
    );
    // N 3, 50 body tokens over both fields, term 1 in two docs (one per field).
    assert_eq!(s.user_stats(&a), (3, 50));
    let near = |x: f32, y: f32| (x - y).abs() <= 1e-5 * y.abs();
    let run = |m: f32, m_body: f32| {
        let rank = Rank { m, m_body };
        ranked(&s, &a, &v, &[1], rank)
    };
    let avg = 50.0 / 3.0;
    let today = run(1.0, 1.0);
    assert!(near(score_of(&today, plain), bm25(2, 3, 2, 10, avg)));
    assert!(
        near(score_of(&today, merged), score_of(&today, plain)),
        "1, 1 is today"
    );
    let m2 = run(2.0, 1.0);
    assert!(
        near(score_of(&m2, plain), bm25(2, 3, 2, 10, avg)),
        "unmerged unchanged"
    );
    assert!(
        near(score_of(&m2, merged), bm25(2, 3, 2, 10, 100.0 / 3.0)),
        "m x avg"
    );
    assert!(
        score_of(&m2, merged) > score_of(&m2, plain),
        "lighter length penalty"
    );
    let both = run(2.0, 3.0);
    assert!(
        near(score_of(&both, plain), bm25(2, 3, 2, 10, 50.0)),
        "m_body x avg"
    );
    assert!(near(
        score_of(&both, merged),
        bm25(2, 3, 2, 10, 100.0 / 3.0)
    ));
}

// The body stretch needs no field, so generation 1 (prod) takes it too.
#[test]
fn gen_1_takes_the_body_stretch() {
    let dir = tmp();
    let s = Shard::open_gen(dir.path(), 1, WriterPool::unbounded()).unwrap();
    let (a, v, plain) = (u(1), u(2), u(10));
    apply_all(
        &s,
        &[
            up(1, a, v, u(20), plain, &BTreeMap::from([(1, 2), (9, 8)])),
            up(2, a, v, u(21), u(11), &BTreeMap::from([(5, 30)])),
        ],
    );
    let near = |x: f32, y: f32| (x - y).abs() <= 1e-5 * y.abs();
    let stretch = Rank {
        m_body: 2.0,
        ..Rank::default()
    };
    // N 2, 40 tokens: average 20, stretched to 40.
    assert!(near(
        score_of(&ranked(&s, &a, &v, &[1], stretch), plain),
        bm25(1, 2, 2, 10, 40.0)
    ));
    assert!(near(
        score_of(&ranked(&s, &a, &v, &[1], Rank::default()), plain),
        bm25(1, 2, 2, 10, 20.0)
    ));
}

/// Every byte a shard's segments hold, as one FNV-1a 64 over its segment
/// files in extension order (`.idx`, `.term`, `.fast`, ...). The JSON
/// files (Tantivy's meta with random segment ids, our commit payload) are
/// left out: they name segments, they do not hold the index.
fn segment_bytes_digest(dir: &Path) -> u64 {
    let mut files: Vec<(String, Vec<u8>)> = std::fs::read_dir(dir)
        .unwrap()
        .map(|e| e.unwrap().path())
        .filter(|p| p.is_file())
        .filter_map(|p| {
            let name = p.file_name()?.to_str()?.to_string();
            let ext = name.split_once('.')?.1.to_string();
            (!ext.ends_with("json") && !ext.ends_with("lock") && name.len() > 32)
                .then(|| (ext, std::fs::read(&p).unwrap()))
        })
        .collect();
    files.sort();
    let mut all = Vec::new();
    for (ext, bytes) in files {
        all.extend_from_slice(ext.as_bytes());
        all.extend_from_slice(&bytes);
    }
    fnv(&all)
}

// Gen 1 stays byte-identical across the gen-2 format changes (schema v5):
// a fixed gen 1 load must write exactly the segment bytes it wrote before
// them (golden taken on main at 07ab4a408), and its schema exactly the
// JSON it had. A rollback binary reads it unchanged.
#[test]
fn gen_1_segment_bytes_are_golden() {
    let dir = tmp();
    let s = Shard::open_gen(dir.path(), 1, WriterPool::unbounded()).unwrap();
    let body = |i: u32| BTreeMap::from([(i, 1), (i + 1, 2), (0xdead_beef, 1)]);
    let rows: Vec<Row> = (1..=6)
        .map(|i| {
            up(
                i,
                u(1),
                u(2),
                u(20 + i as u64 % 2),
                u(100 + i as u64),
                &body(i as u32),
            )
        })
        .collect();
    apply_all(&s, &rows);
    s.close_writer();
    drop(s);
    assert_eq!(
        serde_json::to_string(&crate::shard::schema_for(1).0).unwrap(),
        GEN1_SCHEMA_JSON
    );
    assert_eq!(segment_bytes_digest(dir.path()), GEN1_SEGMENT_DIGEST);
}

const GEN1_SEGMENT_DIGEST: u64 = 0x9591_7034_af57_94a4;
const GEN1_SCHEMA_JSON: &str = concat!(
    "[",
    r#"{"name":"t","type":"text","options":{"indexing":{"record":"freq","fieldnorms":true,"tokenizer":"raw"},"stored":false,"fast":false}}"#,
    ",",
    r#"{"name":"point","type":"text","options":{"indexing":{"record":"basic","fieldnorms":true,"tokenizer":"raw"},"stored":false,"fast":false}}"#,
    ",",
    r#"{"name":"note","type":"text","options":{"indexing":{"record":"basic","fieldnorms":true,"tokenizer":"raw"},"stored":false,"fast":false}}"#,
    ",",
    r#"{"name":"vault","type":"text","options":{"indexing":{"record":"basic","fieldnorms":true,"tokenizer":"raw"},"stored":false,"fast":false}}"#,
    ",",
    r#"{"name":"user","type":"text","options":{"indexing":{"record":"basic","fieldnorms":true,"tokenizer":"raw"},"stored":false,"fast":false}}"#,
    ",",
    r#"{"name":"unote","type":"bytes","options":{"indexed":true,"fieldnorms":true,"fast":false,"stored":false}}"#,
    ",",
    r#"{"name":"ph","type":"u64","options":{"indexed":false,"fieldnorms":false,"fast":true,"stored":false}}"#,
    ",",
    r#"{"name":"pl","type":"u64","options":{"indexed":false,"fieldnorms":false,"fast":true,"stored":false}}"#,
    ",",
    r#"{"name":"len","type":"u64","options":{"indexed":false,"fieldnorms":false,"fast":true,"stored":false}}"#,
    ",",
    r#"{"name":"crc","type":"u64","options":{"indexed":false,"fieldnorms":false,"fast":true,"stored":false}}"#,
    ",",
    r#"{"name":"vh","type":"u64","options":{"indexed":false,"fieldnorms":false,"fast":true,"stored":false}}"#,
    ",",
    r#"{"name":"vl","type":"u64","options":{"indexed":false,"fieldnorms":false,"fast":true,"stored":false}}"#,
    ",",
    r#"{"name":"mnote","type":"text","options":{"indexing":{"record":"basic","fieldnorms":true,"tokenizer":"raw"},"stored":false,"fast":false}}"#,
    ",",
    r#"{"name":"muser","type":"text","options":{"indexing":{"record":"basic","fieldnorms":true,"tokenizer":"raw"},"stored":false,"fast":false}}"#,
    ",",
    r#"{"name":"mvault","type":"text","options":{"indexing":{"record":"basic","fieldnorms":true,"tokenizer":"raw"},"stored":false,"fast":false}}"#,
    ",",
    r#"{"name":"stamp","type":"u64","options":{"indexed":false,"fieldnorms":false,"fast":true,"stored":false}}"#,
    ",",
    r#"{"name":"mhaskeep","type":"u64","options":{"indexed":false,"fieldnorms":false,"fast":true,"stored":false}}"#,
    ",",
    r#"{"name":"mkeep","type":"text","options":{"indexing":{"record":"basic","fieldnorms":true,"tokenizer":"raw"},"stored":false,"fast":false}}"#,
    ",",
    r#"{"name":"mexp","type":"u64","options":{"indexed":true,"fieldnorms":true,"fast":true,"stored":false}}"#,
    ",",
    r#"{"name":"mat","type":"u64","options":{"indexed":true,"fieldnorms":true,"fast":true,"stored":false}}"#,
    ",",
    r#"{"name":"suser","type":"text","options":{"indexing":{"record":"basic","fieldnorms":true,"tokenizer":"raw"},"stored":false,"fast":false}}"#,
    ",",
    r#"{"name":"sdocs","type":"u64","options":{"indexed":false,"fieldnorms":false,"fast":true,"stored":false}}"#,
    ",",
    r#"{"name":"stokens","type":"u64","options":{"indexed":false,"fieldnorms":false,"fast":true,"stored":false}}"#,
    "]"
);

// Gen 2 (schema v5) stores each term machine-shaped: the user id's 16
// bytes then the term id big-endian, in base32 (32 ASCII bytes, hex took
// 40, and pairs make most terms unique). Base32 keeps byte order, so one user's terms stay
// one contiguous range of the term dictionary.
#[test]
fn gen_2_terms_are_packed_base32() {
    use crate::shard::packed_term;
    let user = Uuid::from_u128(0x0123_4567_89ab_cdef_fedc_ba98_7654_3210);
    assert_eq!(
        packed_term(&user, 0xdead_beef),
        "04hkaps9lf6uvvmsnac7cl1i23farfnf"
    );
    assert_eq!(
        crate::shard::b32(user.as_bytes()),
        "04hkaps9lf6uvvmsnac7cl1i20"
    );
    assert_eq!(crate::shard::b32(&[]), "");
    assert_eq!(crate::shard::b32(&[0xff]), "vs");
    assert_eq!(
        b32_decode(packed_term(&user, 7).as_bytes())[..16],
        *user.as_bytes()
    );
    // Order: term ids, then users, compare as their packed forms do.
    assert!(packed_term(&user, 1) < packed_term(&user, 2));
    assert!(packed_term(&user, u32::MAX) < packed_term(&Uuid::from_u128(user.as_u128() + 1), 0));
    let dir = tmp();
    let s = Shard::open_gen(dir.path(), 2, WriterPool::unbounded()).unwrap();
    apply_all(
        &s,
        &[up_v2(
            1,
            user,
            u(2),
            u(10),
            &[(0xdead_beef, 2)],
            &[(0x0102_0304, 1)],
        )],
    );
    let searcher = s.reader.searcher();
    let seg = &searcher.segment_readers()[0];
    for (field, want) in [(s.f.t, 0xdead_beef), (s.f.tp.unwrap(), 0x0002_0304)] {
        let inv = seg.inverted_index(field).unwrap();
        let mut stream = inv.terms().stream().unwrap();
        let mut got = Vec::new();
        while stream.advance() {
            got.push(stream.key().to_vec());
        }
        assert_eq!(got, vec![packed_term(&user, want).into_bytes()]);
    }
    let hits = s
        .search(
            &user,
            &[u(2)],
            SearchTerms::terms(&[0xdead_beef]),
            None,
            &[],
            10,
        )
        .unwrap();
    assert_eq!(hits.len(), 1);
}

// Gen 2 ids are base32 text (the vault raw bytes), and only the scored fields keep
// fieldnorms (one byte per doc per field otherwise, for every doc of the
// segment). The vault is one dictionary-encoded column, not two u64
// halves.
#[test]
fn gen_2_ids_are_base32_and_only_scored_fields_keep_norms() {
    use tantivy::schema::FieldType;
    let (schema, _) = crate::shard::schema_for(2);
    let ids = [
        "point", "note", "user", "mnote", "muser", "mvault", "mkeep", "suser",
    ];
    for (_, e) in schema.fields() {
        let ft = e.field_type();
        assert_eq!(
            ft.has_fieldnorms(),
            ["t", "tm", "tp"].contains(&e.name()),
            "fieldnorms of {}",
            e.name()
        );
        if ids.contains(&e.name()) {
            let FieldType::Str(o) = ft else {
                panic!("{} is text", e.name())
            };
            let ix = o.get_indexing_options().unwrap();
            assert_eq!(
                ix.index_option(),
                tantivy::schema::IndexRecordOption::Basic,
                "{}",
                e.name()
            );
        }
    }
    assert!(schema.get_field("vh").is_err() && schema.get_field("vl").is_err());
    for name in ["vault", "unote"] {
        let ft = schema
            .get_field_entry(schema.get_field(name).unwrap())
            .field_type();
        assert!(matches!(ft, FieldType::Bytes(_)), "{name} is bytes");
    }
    assert!(schema
        .get_field_entry(schema.get_field("vault").unwrap())
        .is_fast());
}

// A segment of markers and stats only has no vault value, in the vault
// column of either layout: a search and a notes page over it find nothing
// and do not fail, both as it was flushed and after a purge merged it.
#[test]
fn a_shard_left_with_markers_only_still_answers() {
    for gen in [1, 2] {
        let dir = tmp();
        let s = Shard::open_gen(dir.path(), gen, WriterPool::unbounded()).unwrap();
        let (user, vault, note) = (u(1), u(2), u(3));
        let empty = |s: &Shard, at: &str| {
            let hits = s
                .search(&user, &[vault], SearchTerms::terms(&[7]), None, &[], 10)
                .unwrap_or_else(|e| panic!("gen {gen} search, {at}: {e}"));
            assert!(hits.is_empty(), "gen {gen}, {at}");
            let page = s
                .note_digests(&user, None, None, 10)
                .unwrap_or_else(|e| panic!("gen {gen} notes, {at}: {e}"));
            assert!(page.is_empty(), "gen {gen}, {at}");
        };
        let mut r = Rows::new();
        let (v, n) = (Some(vault), Some(note));
        r.push(1, 2, user, kwfeed::UPSERT, v, n, Some(u(4)), 1, None);
        r.out.iter_mut().for_each(|r| to_gen(r, gen));
        apply_all(&s, &r.out);
        assert_eq!(points(&s).len(), 1, "gen {gen}: the chunk landed");
        let mut r = Rows {
            seq: 10,
            out: vec![],
        };
        r.push(3, 4, user, kwfeed::DELETE_NOTE, v, n, None, 9, None);
        r.out.iter_mut().for_each(|r| to_gen(r, gen));
        apply_all(&s, &r.out);
        empty(&s, "flushed");
        s.purge(MB).unwrap();
        s.commit((10, 1001), 11, NOW, TTL).unwrap();
        empty(&s, "purged");
    }
}

// A pair keeps only `PAIR_HASH_BITS` of its id on disk (index shrink
// 2026-12-22), on both sides: a query's full id still finds the doc's
// pair, two pairs of one bucket are one term with their counts summed, and
// a query holding both sends one clause, not a doubled boost. Body terms
// keep all 32 bits.
#[test]
fn a_pair_is_stored_and_searched_by_its_bucket() {
    use crate::shard::{pair_bucket, PAIR_HASH_BITS};
    let (a, b) = (0x0102_0304, 0x0102_0304 ^ (1 << PAIR_HASH_BITS));
    assert_eq!(pair_bucket(a), pair_bucket(b));
    assert_ne!(pair_bucket(a), pair_bucket(a ^ (1 << (PAIR_HASH_BITS - 1))));
    let dir = tmp();
    let s = Shard::open_gen(dir.path(), 2, WriterPool::unbounded()).unwrap();
    let (user, vault) = (u(1), u(2));
    let body = [(a, 1), (b, 1)];
    apply_all(
        &s,
        &[
            up_v2(1, user, vault, u(10), &body, &[(a, 1), (b, 2)]),
            up_v2(2, user, vault, u(11), &body, &[(9, 3)]),
        ],
    );
    let searcher = s.reader.searcher();
    let freq = |f, t: u32| {
        let term = tantivy::Term::from_field_text(f, &s.f.term_text(&user, t));
        searcher.doc_freq(&term).unwrap()
    };
    assert_eq!((freq(s.f.t, a), freq(s.f.t, b)), (2, 2));
    assert_eq!(freq(s.f.tp.unwrap(), pair_bucket(a)), 1);
    let ask = |pairs: &[u32]| {
        s.search(
            &user,
            &[vault],
            SearchTerms::terms(&[a]).with_pairs(quoted(pairs, 2.0)),
            None,
            &[],
            10,
        )
        .unwrap()
    };
    assert_eq!(ask(&[a])[0].0, u(10));
    assert!(ask(&[a])[0].1 > ask(&[])[0].1);
    assert_eq!(ask(&[a, b]), ask(&[a]), "one bucket, one clause");
}

// Buckets collide, so a doc can hold a query pair's bucket and none of its
// words: it is no result, even when it would outrank every real one. A doc
// that holds a word keeps its place, in the plain and the merged body.
#[test]
fn a_doc_matching_only_a_pair_bucket_is_no_result() {
    let dir = tmp();
    let s = Shard::open_gen(dir.path(), 2, WriterPool::unbounded()).unwrap();
    let (user, vault) = (u(1), u(2));
    let stray = 77 ^ (1 << crate::shard::PAIR_HASH_BITS);
    let merged = Row {
        terms: Some(kwfeed::pack_v2(true, vec![(6, 1)], vec![(77, 1)])),
        ..up_v2(4, user, vault, u(13), &[], &[])
    };
    apply_all(
        &s,
        &[
            up_v2(1, user, vault, u(10), &[(5, 1)], &[(8, 1)]),
            up_v2(2, user, vault, u(11), &[(900, 1)], &[(stray, 4)]),
            up_v2(3, user, vault, u(12), &[(6, 1)], &[(9, 1)]),
            merged,
        ],
    );
    let q = SearchTerms::terms(&[5, 6]).with_pairs(quoted(&[77], 9.0));
    let mut got: Vec<Uuid> = s
        .search(&user, &[vault], q, None, &[], 10)
        .unwrap()
        .iter()
        .map(|h| h.0)
        .collect();
    assert_eq!(got[0], u(13));
    got.sort();
    assert_eq!(got, [u(10), u(12), u(13)]);
    assert_eq!(
        s.search(&user, &[vault], q, None, &[], 1).unwrap()[0].0,
        u(13)
    );
}

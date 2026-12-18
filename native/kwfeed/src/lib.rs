//! `keyword_feed` row contract: op codes and the packed `terms` column.
//!
//! `terms` = repeated (u32 LE term id, u32 LE count), ascending by term id,
//! one entry per distinct id. Term ids are the per-user HMAC dims the
//! keyword encoder already makes (`engram_native` `dim`), so the reader
//! never needs the key or the text.
//!
//! Generation 1 rows carry that v1 column. Generation 2 and later rows
//! carry the v2 column (`pack_v2`): the body, heading and pair terms of the
//! chunk in their own sections plus a merged-chunk flag, so kwsearch can
//! index them as separate fields. The row's generation says which codec it
//! holds; nothing sniffs the bytes.

pub const UPSERT: i16 = 1;
pub const DELETE_POINTS: i16 = 2;
pub const DELETE_NOTE: i16 = 3;
pub const DELETE_VAULT: i16 = 4;
pub const DELETE_USER: i16 = 5;
/// Note-scoped: the note now has exactly `keep` (point ids). Every index
/// pass and every point delete of a note emits one, FIRST in its
/// transaction: a pass applied out of order (lower xid, later commit) is
/// only resolvable against the newer pass's full point set.
pub const DELETE_NOTE_EXCEPT: i16 = 6;

/// (term id, count) pairs, in any order and with repeats -> packed column.
/// Repeated ids are summed (same-dim HMAC collisions count as one term).
pub fn pack(pairs: impl IntoIterator<Item = (u32, u32)>) -> Vec<u8> {
    let mut v: Vec<(u32, u32)> = pairs.into_iter().collect();
    v.sort_unstable_by_key(|p| p.0);
    let mut out = Vec::with_capacity(v.len() * 8);
    let mut last: Option<u32> = None;
    for (t, n) in v {
        if last == Some(t) {
            let at = out.len() - 4;
            let sum = u32::from_le_bytes(out[at..].try_into().unwrap()).saturating_add(n);
            out[at..].copy_from_slice(&sum.to_le_bytes());
        } else {
            out.extend_from_slice(&t.to_le_bytes());
            out.extend_from_slice(&n.to_le_bytes());
            last = Some(t);
        }
    }
    out
}

/// Packed column -> pairs. None on a ragged column.
pub fn unpack(b: &[u8]) -> Option<Vec<(u32, u32)>> {
    if !b.len().is_multiple_of(8) {
        return None;
    }
    Some(
        b.chunks_exact(8)
            .map(|c| {
                (
                    u32::from_le_bytes(c[..4].try_into().unwrap()),
                    u32::from_le_bytes(c[4..].try_into().unwrap()),
                )
            })
            .collect(),
    )
}

/// First byte of a v2 column.
pub const V2: u8 = 2;
/// v2 flags byte, bit 0: the chunk joins more than one section, or is a
/// capped or floor group (`Engram.Indexing.merged_chunk?/1`).
pub const FLAG_MERGED: u8 = 1;

/// One chunk's terms, by field, as the v2 column carries them.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Doc {
    /// The chunk's keyword text (`context_text`), as in v1.
    pub body: Vec<(u32, u32)>,
    /// Its headings below the title (the title is NameTerms' leg).
    pub heads: Vec<(u32, u32)>,
    /// Word-pair terms (filled by the pairs encoder; empty until then).
    pub pairs: Vec<(u32, u32)>,
    pub merged: bool,
}

/// `Doc` -> v2 column: `V2`, flags, then body, heads and pairs, each a u32
/// LE pair count followed by its pairs (v1 packing: ascending, summed). An
/// empty doc that is not merged packs to no bytes (a seed section, F3).
pub fn pack_v2(d: &Doc) -> Vec<u8> {
    if !d.merged && d.body.is_empty() && d.heads.is_empty() && d.pairs.is_empty() {
        return Vec::new();
    }
    let mut out = vec![V2, if d.merged { FLAG_MERGED } else { 0 }];
    for sec in [&d.body, &d.heads, &d.pairs] {
        let packed = pack(sec.iter().copied());
        out.extend_from_slice(&((packed.len() / 8) as u32).to_le_bytes());
        out.extend_from_slice(&packed);
    }
    out
}

/// v2 column -> `Doc`. None on a wrong version byte, unknown flags or a
/// section that runs past the end or leaves bytes over.
pub fn unpack_v2(b: &[u8]) -> Option<Doc> {
    if b.is_empty() {
        return Some(Doc::default());
    }
    let (&[ver, flags], mut rest) = b.split_first_chunk::<2>()?;
    if ver != V2 || flags & !FLAG_MERGED != 0 {
        return None;
    }
    let mut section = || -> Option<Vec<(u32, u32)>> {
        let (n, tail) = rest.split_first_chunk::<4>()?;
        let len = (u32::from_le_bytes(*n) as usize).checked_mul(8)?;
        if tail.len() < len {
            return None;
        }
        let (sec, tail) = tail.split_at(len);
        rest = tail;
        unpack(sec)
    };
    let (body, heads, pairs) = (section()?, section()?, section()?);
    rest.is_empty().then_some(Doc {
        body,
        heads,
        pairs,
        merged: flags & FLAG_MERGED != 0,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trips_sorted_and_sums_repeats() {
        let b = pack([(9, 1), (3, 2), (9, 4)]);
        assert_eq!(unpack(&b).unwrap(), vec![(3, 2), (9, 5)]);
        assert_eq!(unpack(&pack([])).unwrap(), vec![]);
        assert!(unpack(&b[..7]).is_none());
    }

    #[test]
    fn v2_round_trips_every_section_and_the_merged_flag() {
        let d = Doc {
            body: vec![(3, 2), (9, 5)],
            heads: vec![(4, 1)],
            pairs: vec![(7, 1), (8, 2)],
            merged: true,
        };
        assert_eq!(unpack_v2(&pack_v2(&d)).unwrap(), d);
        let plain = Doc {
            body: vec![(1, 1)],
            ..Doc::default()
        };
        let b = pack_v2(&plain);
        assert_eq!(&b[..2], &[V2, 0]);
        assert_eq!(unpack_v2(&b).unwrap(), plain);
        // Body packing is v1's: sorted, repeats summed.
        let messy = Doc {
            body: vec![(9, 1), (3, 2), (9, 4)],
            ..Doc::default()
        };
        assert_eq!(unpack_v2(&pack_v2(&messy)).unwrap().body, vec![(3, 2), (9, 5)]);
    }

    #[test]
    fn v2_empty_doc_is_no_bytes_but_an_empty_merged_doc_is_not() {
        assert!(pack_v2(&Doc::default()).is_empty());
        assert_eq!(unpack_v2(&[]).unwrap(), Doc::default());
        let m = Doc {
            merged: true,
            ..Doc::default()
        };
        assert_eq!(unpack_v2(&pack_v2(&m)).unwrap(), m);
    }

    #[test]
    fn v2_rejects_bad_versions_flags_and_lengths() {
        let b = pack_v2(&Doc {
            body: vec![(1, 1)],
            heads: vec![(2, 1)],
            ..Doc::default()
        });
        assert!(unpack_v2(&b[..b.len() - 1]).is_none(), "short");
        assert!(unpack_v2(&[b.as_slice(), &[0]].concat()).is_none(), "trailing");
        let mut v = b.clone();
        v[0] = 1;
        assert!(unpack_v2(&v).is_none(), "version");
        let mut f = b.clone();
        f[1] = 2;
        assert!(unpack_v2(&f).is_none(), "flags");
        assert!(unpack_v2(&[V2]).is_none(), "no flags byte");
        // A v1 column is not a v2 one.
        assert!(unpack_v2(&pack([(2, 1)])).is_none());
        // A huge count must not overflow or allocate.
        let mut huge = vec![V2, 0];
        huge.extend_from_slice(&u32::MAX.to_le_bytes());
        assert!(unpack_v2(&huge).is_none());
    }
}

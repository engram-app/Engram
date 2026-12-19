//! `keyword_feed` row contract: op codes and the packed `terms` column.
//!
//! `terms` = repeated (u32 LE term id, u32 LE count), ascending by term id,
//! one entry per distinct id. Term ids are the per-user HMAC dims the
//! keyword encoder already makes (`engram_native` `dim`), so the reader
//! never needs the key or the text.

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

/// Feed and bulk codec v2 (index vnext, gen 2 and up): a version byte
/// (`V2`), a flags byte (`FLAG_MERGED`), then two sections, each a u32 LE
/// entry count and that many `pack` entries: body, pairs. Same
/// per-user HMAC dims; no plaintext, no key. Gen 1 rows stay v1 (`pack`),
/// and kwsearch picks the codec by the row's generation (`decode`), never
/// by sniffing bytes. The body section's entries are byte-identical to the
/// v1 column, so a gen 1 copy is a slice of it (`v1_of`).
pub const V2: u8 = 2;
pub const FLAG_MERGED: u8 = 1;
/// The first generation whose rows are v2.
pub const V2_FROM_GEN: i16 = 2;

/// Pair clauses one search may carry, quoted and adjacent together
/// (kwsearch refuses more). The query's first distinct pairs, quoted
/// phrases first, so a long query costs at most this many extra lists.
pub const MAX_QUERY_PAIRS: usize = 16;

/// One chunk doc as the feed carries it.
#[derive(Debug, Default, Clone, PartialEq)]
pub struct Doc {
    pub merged: bool,
    pub body: Vec<(u32, u32)>,
    pub pairs: Vec<(u32, u32)>,
}

/// A v2 column. Each section is packed (sorted, repeats summed).
pub fn pack_v2(
    merged: bool,
    body: impl IntoIterator<Item = (u32, u32)>,
    pairs: impl IntoIterator<Item = (u32, u32)>,
) -> Vec<u8> {
    let mut out = vec![V2, if merged { FLAG_MERGED } else { 0 }];
    for section in [pack(body), pack(pairs)] {
        out.extend_from_slice(&((section.len() / 8) as u32).to_le_bytes());
        out.extend_from_slice(&section);
    }
    out
}

/// A v2 column -> its doc. None on a wrong version, unknown flags, a
/// section running past the end, or bytes after the last section.
pub fn unpack_v2(b: &[u8]) -> Option<Doc> {
    let (&[version, flags], mut rest) = b.split_first_chunk::<2>()?;
    if version != V2 || flags & !FLAG_MERGED != 0 {
        return None;
    }
    let mut sections = [Vec::new(), Vec::new()];
    for s in &mut sections {
        let (n, tail) = rest.split_first_chunk::<4>()?;
        let len = (u32::from_le_bytes(*n) as usize).checked_mul(8)?;
        if tail.len() < len {
            return None;
        }
        *s = unpack(&tail[..len])?;
        rest = &tail[len..];
    }
    let [body, pairs] = sections;
    rest.is_empty().then_some(Doc {
        merged: flags & FLAG_MERGED != 0,
        body,
        pairs,
    })
}

/// A v2 column with the merged flag set, sections untouched. Reads only the
/// two header bytes. None for a column that is not v2 (a wrong version
/// byte, unknown flags, or too short for a header).
pub fn with_merged(b: &[u8]) -> Option<Vec<u8>> {
    let (&[version, flags], rest) = b.split_first_chunk::<2>()?;
    if version != V2 || flags & !FLAG_MERGED != 0 {
        return None;
    }
    let mut out = Vec::with_capacity(b.len());
    out.extend_from_slice(&[V2, flags | FLAG_MERGED]);
    out.extend_from_slice(rest);
    Some(out)
}

/// A row's column for generation `gen`: v1 (body only) below
/// `V2_FROM_GEN`, v2 from it on.
pub fn decode(gen: i16, b: &[u8]) -> Option<Doc> {
    if gen < V2_FROM_GEN {
        unpack(b).map(|body| Doc {
            body,
            ..Doc::default()
        })
    } else {
        unpack_v2(b)
    }
}

/// The gen 1 (v1) column inside a v2 one: its body section's bytes. None
/// for a column that is not v2 (a wrong version byte) or is cut short.
pub fn v1_of(b: &[u8]) -> Option<&[u8]> {
    if b.first() != Some(&V2) {
        return None;
    }
    let n = u32::from_le_bytes(b.get(2..6)?.try_into().ok()?) as usize;
    b.get(6..6 + n.checked_mul(8)?)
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
    fn v2_round_trips_two_sections_and_the_merged_flag() {
        let b = pack_v2(true, [(9, 1), (3, 2)], [(5, 1), (2, 3), (5, 1)]);
        let want = Doc {
            merged: true,
            body: vec![(3, 2), (9, 1)],
            pairs: vec![(2, 3), (5, 2)],
        };
        assert_eq!(unpack_v2(&b), Some(want.clone()));
        assert_eq!(decode(2, &b), Some(want));
        // The body section is the v1 column, byte for byte.
        assert_eq!(v1_of(&b), Some(pack([(9, 1), (3, 2)]).as_slice()));
        let empty = pack_v2(false, [], []);
        assert_eq!(unpack_v2(&empty), Some(Doc::default()));
        assert_eq!(v1_of(&empty), Some(&[][..]));
    }

    #[test]
    fn with_merged_sets_only_the_flag_and_refuses_non_v2() {
        let body = [(9, 1), (3, 2)];
        let plain = pack_v2(false, body, [(2, 1)]);
        let merged = pack_v2(true, body, [(2, 1)]);
        assert_eq!(with_merged(&plain), Some(merged.clone()));
        assert_eq!(with_merged(&merged), Some(merged), "idempotent");
        assert!(with_merged(&pack(body)).is_none(), "v1");
        assert!(
            with_merged(&[&[2u8, 2][..], &plain[2..]].concat()).is_none(),
            "flags"
        );
        assert!(with_merged(&[2]).is_none(), "short");
    }

    #[test]
    fn gen_1_reads_v1_and_v2_refuses_malformed_columns() {
        let v1 = pack([(9, 1)]);
        assert_eq!(decode(1, &v1).unwrap().body, vec![(9, 1)]);
        assert!(decode(1, &v1).unwrap().pairs.is_empty());
        let b = pack_v2(false, [(1, 1)], [(2, 1)]);
        assert!(unpack_v2(&b[..b.len() - 1]).is_none(), "short section");
        assert!(
            unpack_v2(&[b.as_slice(), &[0]].concat()).is_none(),
            "trailing"
        );
        assert!(
            unpack_v2(&[&[3u8][..], &b[1..]].concat()).is_none(),
            "version"
        );
        assert!(
            unpack_v2(&[&[2u8, 2][..], &b[2..]].concat()).is_none(),
            "flags"
        );
        assert!(unpack_v2(&[]).is_none());
        // A v1 column is not v2 (gen 2 never sniffs).
        assert!(decode(2, &v1).is_none());
        assert!(v1_of(&[2]).is_none());
        assert!(v1_of(&[&[3u8][..], &b[1..]].concat()).is_none(), "version");
    }
}

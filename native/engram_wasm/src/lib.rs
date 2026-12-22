//! engram_core for the web app: attachment formats v2 and v3, and the
//! canonical frontmatter block (`frontmatter_block`), as numbers a wasm32 ABI
//! can carry. Every rule (AAD layout, framing, the part-size rule, the plaintext
//! digest framing, v3's codec choice, ratio cap, index and reader rules) is
//! `engram_core::segment`'s: this crate only converts sizes between `u64`
//! and the `f64` numbers JS holds, refuses anything a JS number cannot
//! represent exactly, and keeps open readers by handle. AES-GCM and the
//! chunk SHA-256s run in WebCrypto; the ABI itself is `abi.rs` (wasm32
//! only).

use engram_core::frontmatter_emit;
pub use engram_core::segment::{
    aad, aad_v3, frame_v3, index_aad, of_chunk_hashes, part_size_for, sealed_len_v3, Index, Layout,
    PlainReader, ReaderV3, AAD_LEN, AAD_V3_LEN, HASH_CHUNK, INDEX_AAD_LEN, MAX_PARTS, OVERHEAD,
    OVERHEAD_V3, PART_SIZE, UPLOAD_ID,
};
use std::borrow::Cow;
use std::collections::HashMap;

/// Bytes of one chunk hash in `of_chunk_hashes` input.
pub const HASH_LEN: usize = 32;

/// 2^53: past it an `f64` skips integers, so a size there cannot round-trip.
const MAX_SAFE_INT: u64 = 1 << 53;
const MAX_SAFE: f64 = MAX_SAFE_INT as f64;

/// A JS number as a byte count: finite, whole, `0..=2^53`.
pub fn size_in(x: f64) -> Option<u64> {
    (x.is_finite() && x >= 0.0 && x.fract() == 0.0 && x <= MAX_SAFE).then_some(x as u64)
}

/// A byte count as a JS number, or -1 when it would not be exact.
pub fn size_out(x: Option<u64>) -> f64 {
    match x {
        Some(v) if v <= MAX_SAFE_INT => v as f64,
        _ => -1.0,
    }
}

/// `Layout::new` from JS numbers.
pub fn layout(size: f64, part_size: f64) -> Option<Layout> {
    Layout::new(size_in(size)?, size_in(part_size)?).ok()
}

/// The digest of the first `n` concatenated 32-byte chunk hashes in `hashes`.
pub fn digest_of(hashes: &[u8], n: usize) -> Option<[u8; HASH_LEN]> {
    // `as_chunks` views the bytes as hashes in place: no allocation, so the
    // module's memory never grows (JS holds views into it).
    let (list, _) = hashes
        .get(..n.checked_mul(HASH_LEN)?)?
        .as_chunks::<HASH_LEN>();
    of_chunk_hashes(list).ok()
}

/// An open file's reader, either format. v2 runs the v2 rules on the
/// plaintext WebCrypto decrypted; v3 also turns each decrypted body into
/// its plaintext (`codec || payload`, inflated to exactly its length).
#[derive(Debug)]
pub enum FileReader {
    V2(PlainReader, Layout),
    V3(Box<ReaderV3>),
}

impl FileReader {
    /// A v2 file of `size` bytes written at `part_size`.
    pub fn v2(size: f64, part_size: f64) -> Option<Self> {
        let l = layout(size, part_size)?;
        Some(Self::V2(PlainReader::new(l), l))
    }

    /// A v3 file of `size` bytes, from its segment index's plaintext (which
    /// WebCrypto decrypted): exact length, count and entries checked.
    pub fn v3(size: f64, index_plain: &[u8]) -> Option<Self> {
        let l = Layout::for_size(size_in(size)?).ok()?;
        let index = Index::decode(&l, index_plain).ok()?;
        Some(Self::V3(Box::new(ReaderV3::new(l, index).ok()?)))
    }

    /// Segment `i`'s `(sealed_offset, sealed_len)` in the object.
    pub fn range(&self, i: u32) -> Option<(u64, u64)> {
        match self {
            Self::V2(_, l) => Some((l.sealed_offset(i)?, l.sealed_len(i)?)),
            Self::V3(r) => r.range(i),
        }
    }

    /// Segment `i`'s plaintext length (for the AAD and range mapping).
    pub fn plain_len(&self, i: u32) -> Option<u64> {
        match self {
            Self::V2(_, l) => l.plain_len(i),
            Self::V3(r) => r.plain_len(i),
        }
    }

    pub fn count(&self) -> u32 {
        match self {
            Self::V2(_, l) => l.count(),
            Self::V3(r) => r.count(),
        }
    }

    /// `Ok` if sealed segment `i` of `sealed_len` bytes may be decrypted next.
    pub fn admit(&mut self, i: u32, sealed_len: u64) -> bool {
        match self {
            Self::V2(r, _) => r.admit(i, sealed_len).is_ok(),
            Self::V3(r) => r.admit(i, sealed_len).is_ok(),
        }
    }

    /// The admitted segment's decrypted bytes as its plaintext.
    pub fn body<'b>(&mut self, i: u32, body: &'b [u8]) -> Option<Cow<'b, [u8]>> {
        match self {
            Self::V2(r, _) => r.accept(i, body).ok().map(|()| Cow::Borrowed(body)),
            Self::V3(r) => r.body(i, body).ok(),
        }
    }

    pub fn finish(&self) -> bool {
        match self {
            Self::V2(r, _) => r.finish().is_ok(),
            Self::V3(r) => r.finish().is_ok(),
        }
    }
}

/// The most bytes one call hands the module: a raw v3 segment's body, its
/// codec byte plus a full segment of plaintext (a plaintext, a v2 segment
/// and an index are all smaller).
pub const DATA_MAX: usize = PART_SIZE as usize + 1;

/// The sealed segment index's length for a v3 file of `size` bytes: the
/// precheck before WebCrypto decrypts it.
pub fn index_sealed_len(size: f64) -> Option<u64> {
    let l = Layout::for_size(size_in(size)?).ok()?;
    Some(Index::sealed_len(l.count()) as u64)
}

/// What a `frontmatter_block` record carries for its key.
pub const FM_VALUE: u8 = 0;
pub const FM_RAW: u8 = 1;
pub const FM_ABSENT: u8 = 2;

/// A `u32` big-endian length, then that many bytes of UTF-8.
fn take_str<'a>(input: &mut &'a [u8]) -> Option<&'a str> {
    let (len, rest) = input.split_first_chunk::<4>()?;
    let (s, rest) = rest.split_at_checked(u32::from_be_bytes(*len) as usize)?;
    *input = rest;
    std::str::from_utf8(s).ok()
}

/// The canonical frontmatter block (`engram_core::frontmatter_emit`) from
/// JS's input: one record per key of the order, `key | kind | payload`, the
/// payload a JSON value (`FM_VALUE`), a verbatim span (`FM_RAW`) or empty
/// (`FM_ABSENT`). `None` if the input is malformed.
pub fn frontmatter_block(mut input: &[u8]) -> Option<String> {
    let mut order = Vec::new();
    let mut entries = HashMap::new();
    while !input.is_empty() {
        let key = take_str(&mut input)?;
        let (&kind, rest) = input.split_first()?;
        input = rest;
        let payload = take_str(&mut input)?;
        if kind > FM_ABSENT {
            return None;
        }
        order.push(key);
        entries.insert(key, (kind, payload));
    }
    let of = |want: u8| {
        let entries = &entries;
        move |key: &str| {
            entries
                .get(key)
                .filter(|(kind, _)| *kind == want)
                .map(|(_, payload)| *payload)
        }
    };
    Some(frontmatter_emit::emit(&order, of(FM_VALUE), of(FM_RAW)))
}

#[cfg(target_arch = "wasm32")]
mod abi;

#[cfg(test)]
mod tests {
    use super::*;

    fn record(out: &mut Vec<u8>, key: &str, kind: u8, payload: &str) {
        out.extend_from_slice(&(key.len() as u32).to_be_bytes());
        out.extend_from_slice(key.as_bytes());
        out.push(kind);
        out.extend_from_slice(&(payload.len() as u32).to_be_bytes());
        out.extend_from_slice(payload.as_bytes());
    }

    #[test]
    fn frontmatter_block_is_engram_cores() {
        let mut input = Vec::new();
        record(&mut input, "b", FM_VALUE, "[\"x\"]");
        record(&mut input, "a", FM_RAW, "a: !!binary abc");
        record(&mut input, "none", FM_ABSENT, "");
        record(&mut input, "b", FM_VALUE, "[\"x\"]");
        assert_eq!(
            frontmatter_block(&input).as_deref(),
            Some("b:\n  - x\na: !!binary abc\n")
        );
        assert_eq!(frontmatter_block(&[]).as_deref(), Some(""));
    }

    #[test]
    fn frontmatter_block_refuses_malformed_input() {
        let mut input = Vec::new();
        record(&mut input, "a", FM_VALUE, "1");
        assert!(frontmatter_block(&input[..input.len() - 1]).is_none());
        assert!(frontmatter_block(&[0, 0]).is_none());
        let mut bad_kind = Vec::new();
        record(&mut bad_kind, "a", 9, "1");
        assert!(frontmatter_block(&bad_kind).is_none());
        assert!(frontmatter_block(&[0, 0, 0, 1, 0xff, FM_ABSENT, 0, 0, 0, 0]).is_none());
    }

    #[test]
    fn sizes_round_trip_only_when_exact() {
        assert_eq!(size_in(0.0), Some(0));
        assert_eq!(size_in(8_388_608.0), Some(8 << 20));
        assert_eq!(size_in(MAX_SAFE), Some(1 << 53));
        for bad in [-1.0, 0.5, f64::NAN, f64::INFINITY, MAX_SAFE * 2.0] {
            assert_eq!(size_in(bad), None, "{bad}");
        }
        assert_eq!(size_out(Some(1 << 53)), MAX_SAFE);
        assert_eq!(size_out(Some((1 << 53) + 1)), -1.0);
        assert_eq!(size_out(None), -1.0);
    }

    #[test]
    fn layout_is_engram_cores() {
        let l = layout(40.0, 16.0).unwrap();
        assert_eq!((l.count(), l.sealed_size()), (3, 40 + 3 * OVERHEAD as u64));
        assert!(layout(1.0, 0.0).is_none());
        assert!(layout(-1.0, 16.0).is_none());
    }

    #[test]
    fn file_reader_v2_runs_the_v2_rules() {
        let mut r = FileReader::v2(40.0, 16.0).unwrap();
        assert_eq!(r.range(2), Some((88, 36)));
        assert!(r.admit(0, 44));
        assert_eq!(r.body(0, &[1; 16]).unwrap().as_ref(), &[1; 16]);
        assert!(!r.admit(0, 44), "once");
        assert!(!r.finish());
    }

    #[test]
    fn file_reader_v3_runs_engram_cores_reader() {
        use engram_core::segment::floor;
        let size = 8.0 * 1024.0 * 1024.0 + 100.0;
        let lens = [floor(PART_SIZE) as u32, 129];
        let mut plain = 2u32.to_be_bytes().to_vec();
        for l in lens {
            plain.extend_from_slice(&l.to_be_bytes());
        }
        let r = FileReader::v3(size, &plain).unwrap();
        assert_eq!(r.count(), 2);
        assert_eq!(r.range(1), Some((u64::from(lens[0]), 129)));
        assert_eq!(r.plain_len(1), Some(100));
        assert_eq!(index_sealed_len(size), Some(4 + 8 + 28));
        // Wrong length, wrong count, an entry under its floor.
        assert!(FileReader::v3(size, &plain[..11]).is_none());
        assert!(FileReader::v3(size + 8.0 * 1024.0 * 1024.0, &plain).is_none());
        plain[4..8].copy_from_slice(&1u32.to_be_bytes());
        assert!(FileReader::v3(size, &plain).is_none());
        // A raw body of the right length opens; codec 2 does not.
        let mut r = FileReader::v3(size, &{
            let mut p = 2u32.to_be_bytes().to_vec();
            p.extend_from_slice(&lens[0].to_be_bytes());
            p.extend_from_slice(&129u32.to_be_bytes());
            p
        })
        .unwrap();
        assert!(r.admit(1, 129));
        let body = [&[0u8][..], &[9u8; 100][..]].concat();
        assert_eq!(r.body(1, &body).unwrap().as_ref(), &[9u8; 100][..]);
        assert!(!r.admit(0, u64::from(lens[0])), "nothing after the final");
    }

    #[test]
    fn data_max_holds_a_full_raw_v3_body() {
        // A full incompressible segment is sealed raw: codec byte + 8 MiB.
        let plain = vec![0u8; PART_SIZE as usize];
        let (codec, payload) = frame_v3(&plain).unwrap();
        assert_eq!(codec, 0, "zeros past 32x are sealed raw");
        assert_eq!(1 + payload.len(), DATA_MAX);
        assert!(Index::sealed_len(MAX_PARTS) <= DATA_MAX);
    }

    #[test]
    fn digest_of_matches_engram_core() {
        assert_eq!(digest_of(&[], 0).unwrap(), of_chunk_hashes(&[]).unwrap());
        let two = [[1u8; 32], [2u8; 32]];
        assert_eq!(
            digest_of(&two.concat(), 2).unwrap(),
            of_chunk_hashes(&two).unwrap()
        );
        // More hashes asked for than given.
        assert!(digest_of(&[0; 32], 2).is_none());
    }
}

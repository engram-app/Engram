//! Attachment format v2 for the web app, as numbers a wasm32 ABI can carry.
//! Every rule (AAD layout, framing, the part-size rule, the plaintext digest
//! framing) is `engram_core::segment`'s: this crate only converts sizes
//! between `u64` and the `f64` numbers JS holds, and refuses anything a JS
//! number cannot represent exactly. AES-GCM and the chunk SHA-256s run in
//! WebCrypto; the ABI itself is `abi.rs` (wasm32 only).

pub use engram_core::segment::{
    aad, of_chunk_hashes, part_size_for, Layout, AAD_LEN, HASH_CHUNK, MAX_PARTS, OVERHEAD,
    UPLOAD_ID,
};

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

#[cfg(target_arch = "wasm32")]
mod abi;

#[cfg(test)]
mod tests {
    use super::*;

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

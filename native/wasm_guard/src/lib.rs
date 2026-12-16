//! Exports engram_core's envelope and segment seal and open over caller
//! memory, so a wasm32 link keeps every code path a client reaches (and
//! drops nothing CI should see). Not an API: the CI wasm step builds it and fails if the
//! module imports anything from its host.

use engram_core::envelope::{open, seal, Mode, Opened, NONCE};

/// Seals `len` bytes at `ptr` under a fixed key, opens the result, and
/// returns the opened length (or `usize::MAX` on error).
///
/// # Safety
/// `ptr` must point at `len` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn guard_roundtrip(ptr: *const u8, len: usize, zstd: bool) -> usize {
    let plain = std::slice::from_raw_parts(ptr, len);
    let key = [7u8; 32];
    let mode = if zstd { Mode::Auto } else { Mode::None };
    let alloc = |n| Some(vec![0u8; n]);
    let Ok((ct, nonce)) = seal(plain, &key, b"aad", mode, [1; NONCE], alloc) else {
        return usize::MAX;
    };
    match open(&ct, &nonce, &key, b"aad", len, alloc) {
        Ok(Opened::InPlace(buf, skip)) => buf.len() - skip,
        Ok(Opened::Inflated(v)) => v.len(),
        Ok(Opened::OverBudget) | Err(_) => usize::MAX,
    }
}

/// Seals `len` bytes at `ptr` as one-segment format v2 files' segments,
/// reads them back through `segment::Reader`, and digests the plaintext, so
/// a wasm32 link keeps the segment code a client reaches. Returns the
/// opened length plus the digest's first byte (or `usize::MAX` on error).
///
/// # Safety
/// `ptr` must point at `len` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn guard_segment_roundtrip(ptr: *const u8, len: usize) -> usize {
    use engram_core::segment::{open as open_segment, plaintext_digest, seal as seal_segment};
    use engram_core::segment::{Layout, Reader};

    let plain = std::slice::from_raw_parts(ptr, len);
    let (key, upload) = ([7u8; 32], [3u8; 16]);
    let alloc = |n| Some(vec![0u8; n]);
    let Ok(layout) = Layout::for_size(len as u64) else {
        return usize::MAX;
    };
    let count = layout.count();
    let Ok(sealed) = seal_segment(plain, &key, &upload, count - 1, count, [1; NONCE], alloc) else {
        return usize::MAX;
    };
    let Ok(one) = open_segment(&sealed, &key, &upload, count - 1, count, alloc) else {
        return usize::MAX;
    };
    let Ok(mut reader) = Reader::new(&key, upload, layout) else {
        return usize::MAX;
    };
    let opened = reader.open(count - 1, &sealed, alloc).map(|b| b.len());
    let Ok(digest) = plaintext_digest(&one) else {
        return usize::MAX;
    };
    match (opened, reader.finish()) {
        (Ok(n), Ok(())) => n + usize::from(digest[0]),
        _ => usize::MAX,
    }
}

/// Seals `len` bytes at `ptr` (at most 8 MiB) as a one-segment format v3
/// file, seals and opens its index, and reads it back through
/// `segment::ReaderV3`, so a wasm32 link keeps v3's zstd encode and decode,
/// index and reader code. Returns the opened length plus the index count
/// (or `usize::MAX` on error).
///
/// # Safety
/// `ptr` must point at `len` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn guard_segment_v3_roundtrip(ptr: *const u8, len: usize) -> usize {
    use engram_core::envelope::OpenKey;
    use engram_core::segment::{seal_v3, Index, Layout, ReaderV3};
    let plain = std::slice::from_raw_parts(ptr, len);
    let (key, upload) = ([7u8; 32], [3u8; 16]);
    let alloc = |n| Some(vec![0u8; n]);
    let Ok(layout) = Layout::for_size(len as u64) else {
        return usize::MAX;
    };
    if layout.count() != 1 {
        return usize::MAX;
    }
    let Ok(sealed) = seal_v3(plain, &key, &upload, 0, 1, [1; NONCE], alloc) else {
        return usize::MAX;
    };
    let index = Index::new(&layout, vec![sealed.len() as u32])
        .and_then(|i| i.seal(&key, &upload, [2; NONCE]))
        .and_then(|s| Index::open(&layout, &s, &key, &upload));
    let Ok(index) = index else {
        return usize::MAX;
    };
    let count = index.count() as usize;
    let (Ok(mut reader), Ok(k)) = (ReaderV3::new(layout, index), OpenKey::new(&key)) else {
        return usize::MAX;
    };
    match reader.open(&k, &upload, 0, &sealed, alloc) {
        Ok(out) if reader.finish().is_ok() => out.len() + count,
        _ => usize::MAX,
    }
}

//! The wasm32 ABI over `lib.rs`: fixed windows in linear memory, numbers in
//! and out, no allocation (so memory never grows under the views JS holds).
//! Sizes cross as `f64` (exact to 2^53), so JS never needs BigInt; -1 is the
//! refusal of every size function. Read by frontend/src/lib/engram-core.ts.

use crate::{HASH_LEN, MAX_PARTS, OVERHEAD, UPLOAD_ID};

/// Input window: the 16-byte upload id for `seg_aad`.
static mut IN: [u8; UPLOAD_ID] = [0; UPLOAD_ID];
/// Output window: an AAD or a digest.
static mut OUT: [u8; 64] = [0; 64];
/// Chunk hashes for `seg_digest`: one per 8 MiB of plaintext, so 10,000 of
/// them cover the largest file the part-size rule accepts.
const HASHES_LEN: usize = HASH_LEN * MAX_PARTS as usize;
static mut HASHES: [u8; HASHES_LEN] = [0; HASHES_LEN];

fn output() -> &'static mut [u8] {
    // SAFETY: single-threaded wasm; JS touches the windows only between
    // calls, and OUT is borrowed by one export at a time.
    unsafe { core::slice::from_raw_parts_mut((&raw mut OUT).cast(), 64) }
}

#[no_mangle]
pub extern "C" fn in_ptr() -> *mut u8 {
    (&raw mut IN).cast()
}

#[no_mangle]
pub extern "C" fn out_ptr() -> *const u8 {
    (&raw const OUT).cast()
}

#[no_mangle]
pub extern "C" fn hashes_ptr() -> *mut u8 {
    (&raw mut HASHES).cast()
}

/// The format's constants, so JS holds no copy of them.
#[no_mangle]
pub extern "C" fn seg_overhead() -> u32 {
    OVERHEAD as u32
}

#[no_mangle]
pub extern "C" fn seg_hash_chunk() -> u32 {
    crate::HASH_CHUNK as u32
}

#[no_mangle]
pub extern "C" fn seg_max_parts() -> u32 {
    MAX_PARTS
}

/// The part size a new upload of `size` bytes uses (the part-size rule).
#[no_mangle]
pub extern "C" fn seg_part_size_for(size: f64) -> f64 {
    crate::size_out(crate::size_in(size).map(crate::part_size_for))
}

/// Segment count of a `size`-byte file at `part_size`; -1 if refused.
#[no_mangle]
pub extern "C" fn seg_count(size: f64, part_size: f64) -> f64 {
    crate::size_out(crate::layout(size, part_size).map(|l| u64::from(l.count())))
}

#[no_mangle]
pub extern "C" fn seg_sealed_size(size: f64, part_size: f64) -> f64 {
    crate::size_out(crate::layout(size, part_size).map(|l| l.sealed_size()))
}

#[no_mangle]
pub extern "C" fn seg_plain_len(size: f64, part_size: f64, index: u32) -> f64 {
    crate::size_out(crate::layout(size, part_size).and_then(|l| l.plain_len(index)))
}

#[no_mangle]
pub extern "C" fn seg_sealed_len(size: f64, part_size: f64, index: u32) -> f64 {
    crate::size_out(crate::layout(size, part_size).and_then(|l| l.sealed_len(index)))
}

#[no_mangle]
pub extern "C" fn seg_sealed_offset(size: f64, part_size: f64, index: u32) -> f64 {
    crate::size_out(crate::layout(size, part_size).and_then(|l| l.sealed_offset(index)))
}

/// Segment `index` of `count`'s AAD into the output window, for the upload
/// id in the input window. Returns its length, or -1.
#[no_mangle]
pub extern "C" fn seg_aad(index: u32, count: u32) -> i32 {
    // SAFETY: as in `output`.
    let id = unsafe { IN };
    match crate::aad(&id, index, count) {
        Ok(a) => {
            output()[..crate::AAD_LEN].copy_from_slice(&a);
            crate::AAD_LEN as i32
        }
        Err(_) => -1,
    }
}

/// The v2 plaintext digest of the first `n` chunk hashes in the hash window,
/// into the output window. Returns 32, or -1 past the window.
#[no_mangle]
pub extern "C" fn seg_digest(n: u32) -> i32 {
    // SAFETY: as in `output`.
    let hashes = unsafe { core::slice::from_raw_parts((&raw const HASHES).cast(), HASHES_LEN) };
    match crate::digest_of(hashes, n as usize) {
        Some(d) => {
            output()[..HASH_LEN].copy_from_slice(&d);
            HASH_LEN as i32
        }
        None => -1,
    }
}

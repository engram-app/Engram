//! The wasm32 ABI over `lib.rs`: fixed windows in linear memory, numbers in
//! and out. Sizes cross as `f64` (exact to 2^53), so JS never needs BigInt;
//! -1 is the refusal of every size function. Read by the web app's
//! direct-transfer core.
//!
//! Format v2's exports allocate nothing. Format v3's do (a segment's
//! plaintext and its zstd frame, up to 8 MiB each, in the `DATA` and `BODY`
//! buffers), so linear memory may grow during any `v3_`, `rd_` or
//! `data_ptr` call: JS rebuilds its views after each call (a grown memory
//! detaches the old buffer).

use crate::{FileReader, HASH_LEN, MAX_PARTS, OVERHEAD, UPLOAD_ID};
use std::cell::RefCell;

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

// ---- Format v3, and the reader both formats use ----

thread_local! {
    /// Input: a segment's plaintext (`v3_sealed_len`, `v3_frame`), a
    /// decrypted index (`rd_open3`) or a decrypted segment (`rd_body`).
    static DATA: RefCell<Vec<u8>> = const { RefCell::new(Vec::new()) };
    /// Output: a v3 body to encrypt (`v3_frame`) or a plaintext (`rd_body`).
    static BODY: RefCell<Vec<u8>> = const { RefCell::new(Vec::new()) };
    /// Open readers by handle; a freed slot is reused.
    static READERS: RefCell<Vec<Option<FileReader>>> = const { RefCell::new(Vec::new()) };
}

/// A `len`-byte input buffer (contents unspecified) for JS to fill before
/// the next call that reads it; null past `DATA_MAX` (8 MiB + 1).
#[no_mangle]
pub extern "C" fn data_ptr(len: u32) -> *mut u8 {
    let len = len as usize;
    if len > crate::DATA_MAX {
        return core::ptr::null_mut();
    }
    DATA.with(|d| {
        let mut d = d.borrow_mut();
        d.resize(len, 0);
        d.as_mut_ptr()
    })
}

/// Where the last `v3_frame`, `rd_body` or `fm_emit` output starts.
#[no_mangle]
pub extern "C" fn body_ptr() -> *const u8 {
    BODY.with(|b| b.borrow().as_ptr())
}

fn with_data<T>(len: u32, f: impl FnOnce(&[u8]) -> T) -> Option<T> {
    DATA.with(|d| d.borrow().get(..len as usize).map(f))
}

fn set_body(bytes: &[u8]) -> f64 {
    BODY.with(|b| {
        let mut b = b.borrow_mut();
        b.clear();
        b.extend_from_slice(bytes);
    });
    bytes.len() as f64
}

#[no_mangle]
pub extern "C" fn v3_overhead() -> u32 {
    crate::OVERHEAD_V3 as u32
}

/// The sealed length of the segment whose `len` plaintext bytes are in
/// `DATA` (a client's first pass), or -1.
#[no_mangle]
pub extern "C" fn v3_sealed_len(len: u32) -> f64 {
    crate::size_out(with_data(len, |p| crate::sealed_len_v3(p).ok()).flatten())
}

/// The v3 body (`codec || payload`) of the segment whose `len` plaintext
/// bytes are in `DATA`, into `BODY`: what WebCrypto encrypts. Returns its
/// length, or -1. Codec choice and ratio cap are engram_core's.
#[no_mangle]
pub extern "C" fn v3_frame(len: u32) -> f64 {
    let framed = with_data(len, |p| {
        crate::frame_v3(p).ok().map(|(codec, payload)| {
            BODY.with(|b| {
                let mut b = b.borrow_mut();
                b.clear();
                b.reserve_exact(1 + payload.len());
                b.push(codec);
                b.extend_from_slice(&payload);
                b.len() as f64
            })
        })
    });
    framed.flatten().unwrap_or(-1.0)
}

/// Segment `index` of `count`'s v3 AAD (it binds `plain_len`) into the
/// output window, for the upload id in the input window. Returns its
/// length, or -1.
#[no_mangle]
pub extern "C" fn v3_aad(index: u32, count: u32, plain_len: f64) -> i32 {
    // SAFETY: as in `output`.
    let id = unsafe { IN };
    let Some(plain_len) = crate::size_in(plain_len) else {
        return -1;
    };
    match crate::aad_v3(&id, index, count, plain_len) {
        Ok(a) => {
            output()[..crate::AAD_V3_LEN].copy_from_slice(&a);
            crate::AAD_V3_LEN as i32
        }
        Err(_) => -1,
    }
}

/// The segment index's AAD for a file of `count` segments into the output
/// window, for the upload id in the input window. Returns its length.
#[no_mangle]
pub extern "C" fn v3_index_aad(count: u32) -> i32 {
    // SAFETY: as in `output`.
    let id = unsafe { IN };
    output()[..crate::INDEX_AAD_LEN].copy_from_slice(&crate::index_aad(&id, count));
    crate::INDEX_AAD_LEN as i32
}

/// The exact sealed index length of a v3 file of `size` bytes, or -1.
#[no_mangle]
pub extern "C" fn v3_index_sealed_len(size: f64) -> f64 {
    crate::size_out(crate::index_sealed_len(size))
}

fn store(reader: Option<FileReader>) -> i32 {
    let Some(reader) = reader else {
        return -1;
    };
    READERS.with(|rs| {
        let mut rs = rs.borrow_mut();
        let slot = match rs.iter().position(Option::is_none) {
            Some(free) => free,
            None => {
                rs.push(None);
                rs.len() - 1
            }
        };
        rs[slot] = Some(reader);
        slot as i32
    })
}

fn with_reader<T>(h: u32, f: impl FnOnce(&mut FileReader) -> T) -> Option<T> {
    READERS.with(|rs| rs.borrow_mut().get_mut(h as usize)?.as_mut().map(f))
}

/// A reader for a v2 file of `size` bytes at `part_size`: a handle, or -1.
#[no_mangle]
pub extern "C" fn rd_open2(size: f64, part_size: f64) -> i32 {
    store(FileReader::v2(size, part_size))
}

/// A reader for a v3 file of `size` bytes whose decrypted segment index
/// (`len` bytes) is in `DATA`: a handle, or -1.
#[no_mangle]
pub extern "C" fn rd_open3(size: f64, len: u32) -> i32 {
    store(with_data(len, |p| FileReader::v3(size, p)).flatten())
}

#[no_mangle]
pub extern "C" fn rd_count(h: u32) -> f64 {
    with_reader(h, |r| f64::from(r.count())).unwrap_or(-1.0)
}

/// Segment `i`'s sealed offset in the object, or -1.
#[no_mangle]
pub extern "C" fn rd_offset(h: u32, i: u32) -> f64 {
    crate::size_out(with_reader(h, |r| r.range(i).map(|x| x.0)).flatten())
}

/// Segment `i`'s sealed length, or -1.
#[no_mangle]
pub extern "C" fn rd_sealed_len(h: u32, i: u32) -> f64 {
    crate::size_out(with_reader(h, |r| r.range(i).map(|x| x.1)).flatten())
}

/// Segment `i`'s plaintext length, or -1.
#[no_mangle]
pub extern "C" fn rd_plain_len(h: u32, i: u32) -> f64 {
    crate::size_out(with_reader(h, |r| r.plain_len(i)).flatten())
}

/// 0 if sealed segment `i` of `sealed_len` bytes may be decrypted next, -1
/// if not (and the reader is failed for good).
#[no_mangle]
pub extern "C" fn rd_admit(h: u32, i: u32, sealed_len: f64) -> i32 {
    let ok = crate::size_in(sealed_len)
        .and_then(|len| with_reader(h, |r| r.admit(i, len)))
        .unwrap_or(false);
    if ok {
        0
    } else {
        -1
    }
}

/// The canonical frontmatter block of the `len` bytes of records in `DATA`
/// (`frontmatter_block`), into `BODY`. Returns its length, or -1.
#[no_mangle]
pub extern "C" fn fm_emit(len: u32) -> f64 {
    with_data(len, crate::frontmatter_block)
        .flatten()
        .map_or(-1.0, |block| set_body(block.as_bytes()))
}

/// The admitted segment `i`, decrypted by WebCrypto (`len` bytes in
/// `DATA`), as its plaintext in `BODY`. Returns the plaintext length, or -1.
#[no_mangle]
pub extern "C" fn rd_body(h: u32, i: u32, len: u32) -> f64 {
    DATA.with(|d| {
        let d = d.borrow();
        let Some(body) = d.get(..len as usize) else {
            return -1.0;
        };
        with_reader(h, |r| r.body(i, body).map(|plain| set_body(&plain)))
            .flatten()
            .unwrap_or(-1.0)
    })
}

/// 0 once every segment opened and nothing failed, else -1.
#[no_mangle]
pub extern "C" fn rd_finish(h: u32) -> i32 {
    if with_reader(h, |r| r.finish()).unwrap_or(false) {
        0
    } else {
        -1
    }
}

/// Frees handle `h` (a no-op if it is not open).
#[no_mangle]
pub extern "C" fn rd_free(h: u32) {
    READERS.with(|rs| {
        if let Some(slot) = rs.borrow_mut().get_mut(h as usize) {
            *slot = None;
        }
    });
}

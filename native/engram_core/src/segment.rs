//! Attachment content format v2: a file sealed as independent AES-256-GCM
//! segments under a per-file key, one segment per upload part. The one
//! definition of the format, shared by the NIF (`Engram.Attachments.
//! SegmentedCipher`) and, as wasm32, by clients that seal or open segments
//! themselves (spec: docs/superpowers/specs/2026-12-09-direct-s3-attachments.md).
//!
//! - Sealed segment: `nonce(12) || ciphertext || tag(16)`, exactly `OVERHEAD`
//!   bytes longer than its plaintext (envelope format 0, never compressed).
//! - Segment AAD, fixed width, big-endian: `"attachments\0segment\0" ||
//!   upload_id(16 raw bytes) || index:u32 || count:u32 || final:u8`, with
//!   `final = index == count - 1`.
//! - Object: segments back to back; segment `i` starts at
//!   `i * (part_size + OVERHEAD)`. Every segment but the last holds exactly
//!   `part_size` plaintext bytes; a 0-byte file is one empty final segment.
//! - Reader rules (`Reader`): index in range, each index once, exactly one
//!   final segment and it comes last, nothing after it. AAD alone does not
//!   enforce these: it binds a segment to its index, not to the set.
//! - Plaintext digest (content_hash v2 input): `SHA-256(chunk_count:u32 ||
//!   SHA-256(chunk_1) || ...)` over fixed `HASH_CHUNK` plaintext chunks,
//!   independent of the part size, so a later part-size change keeps hashes.
//!
//! The nonce comes from the caller, as in `envelope`: the core has no RNG.
use crate::envelope::{self, Error, OpenKey, Opened, NONCE, TAG};
use ring::digest::{Context, SHA256, SHA256_OUTPUT_LEN};
use std::ops::DerefMut;

mod v3;
pub use v3::*;

/// Bytes a sealed segment adds to its plaintext.
pub const OVERHEAD: usize = NONCE + TAG;
/// The upload part size the part-size rule picks today (8 MiB: above S3's
/// 5 MiB non-final-part minimum, small enough to retry cheaply).
pub const PART_SIZE: u64 = 8 << 20;
/// S3's part-number ceiling, and so the most segments a file may have.
pub const MAX_PARTS: u32 = 10_000;
/// The plaintext digest's chunk size. Fixed for good: changing it changes
/// every v2 content hash. Not tied to `PART_SIZE`.
pub const HASH_CHUNK: usize = 8 << 20;
pub const UPLOAD_ID: usize = 16;
const AAD_PREFIX: &[u8] = b"attachments\0segment\0";
pub const AAD_LEN: usize = AAD_PREFIX.len() + UPLOAD_ID + 4 + 4 + 1;

/// Segment `index` of `count`'s AAD. `Error` unless `index < count`.
pub fn aad(upload_id: &[u8; UPLOAD_ID], index: u32, count: u32) -> Result<[u8; AAD_LEN], Error> {
    if index >= count {
        return Err(Error);
    }
    let p = AAD_PREFIX.len();
    let mut a = [0u8; AAD_LEN];
    a[..p].copy_from_slice(AAD_PREFIX);
    a[p..p + UPLOAD_ID].copy_from_slice(upload_id);
    a[p + 16..p + 20].copy_from_slice(&index.to_be_bytes());
    a[p + 20..p + 24].copy_from_slice(&count.to_be_bytes());
    a[p + 24] = u8::from(index == count - 1);
    Ok(a)
}

/// The part-size rule: the part size a new upload of `size` bytes uses.
/// One function so a later change (say, larger parts for huge files) is one
/// edit. Stored rows keep the part size they were written with
/// (`Layout::new`).
pub fn part_size_for(_size: u64) -> u64 {
    PART_SIZE
}

/// Where each segment of a `size`-byte file lies, plain and sealed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Layout {
    size: u64,
    part_size: u64,
    count: u32,
}

impl Layout {
    /// A new upload's layout under the part-size rule. `Error`: more than
    /// `MAX_PARTS` parts (`Layout::max_size`).
    pub fn for_size(size: u64) -> Result<Self, Error> {
        Self::new(size, part_size_for(size))
    }

    /// A stored file's layout at the part size it was written with. `Error`:
    /// a zero part size, more than `MAX_PARTS` parts, or a sealed size past
    /// u64 (hostile input; never a real file).
    pub fn new(size: u64, part_size: u64) -> Result<Self, Error> {
        if part_size == 0 {
            return Err(Error);
        }
        let count = size.div_ceil(part_size).max(1);
        let count = u32::try_from(count).map_err(|_| Error)?;
        if count > MAX_PARTS {
            return Err(Error);
        }
        // Every sealed offset and length is at most `sealed_size`, and the
        // stride is `part_size + OVERHEAD`: if both fit u64, all of them do.
        let overhead = OVERHEAD as u64;
        part_size.checked_add(overhead).ok_or(Error)?;
        size.checked_add(u64::from(count) * overhead).ok_or(Error)?;
        Ok(Self {
            size,
            part_size,
            count,
        })
    }

    /// The largest file the part-size rule accepts.
    pub fn max_size() -> u64 {
        u64::from(MAX_PARTS) * PART_SIZE
    }

    pub fn size(&self) -> u64 {
        self.size
    }

    pub fn part_size(&self) -> u64 {
        self.part_size
    }

    pub fn count(&self) -> u32 {
        self.count
    }

    /// Plaintext bytes in segment `index`; None past the last one.
    pub fn plain_len(&self, index: u32) -> Option<u64> {
        match index {
            i if i >= self.count => None,
            i if i == self.count - 1 => Some(self.size - u64::from(i) * self.part_size),
            _ => Some(self.part_size),
        }
    }

    /// Sealed bytes in segment `index`.
    pub fn sealed_len(&self, index: u32) -> Option<u64> {
        Some(self.plain_len(index)? + OVERHEAD as u64)
    }

    /// Where segment `index` starts in the sealed object.
    pub fn sealed_offset(&self, index: u32) -> Option<u64> {
        (index < self.count).then(|| u64::from(index) * (self.part_size + OVERHEAD as u64))
    }

    /// The whole sealed object's length.
    pub fn sealed_size(&self) -> u64 {
        self.size + u64::from(self.count) * OVERHEAD as u64
    }

    /// The segment holding plaintext byte `offset`; None past the end.
    pub fn index_of(&self, offset: u64) -> Option<u32> {
        (offset < self.size).then(|| (offset / self.part_size) as u32)
    }

    /// The segments a plaintext byte range `first..=last` (an HTTP Range)
    /// touches, as `(index, lo, hi)`: bytes `lo..=hi` of segment `index`'s
    /// plaintext. `Error` unless `first <= last < size`.
    pub fn slices(
        &self,
        first: u64,
        last: u64,
    ) -> Result<impl Iterator<Item = (u32, u64, u64)>, Error> {
        let (Some(a), Some(b)) = (self.index_of(first), self.index_of(last)) else {
            return Err(Error);
        };
        if first > last {
            return Err(Error);
        }
        let layout = *self;
        Ok((a..=b).map(move |i| {
            let start = u64::from(i) * layout.part_size;
            let end = layout.plain_len(i).unwrap_or(0).saturating_sub(1);
            (i, first.saturating_sub(start), (last - start).min(end))
        }))
    }

    /// The object's segments in order, `(index, sealed)`. `Error` if the
    /// object is not exactly `sealed_size` long (truncated, or trailing
    /// bytes).
    pub fn split<'o>(
        &self,
        object: &'o [u8],
    ) -> Result<impl Iterator<Item = (u32, &'o [u8])>, Error> {
        if object.len() as u64 != self.sealed_size() {
            return Err(Error);
        }
        let layout = *self;
        Ok((0..self.count).map(move |i| {
            let at = layout.sealed_offset(i).unwrap_or(0) as usize;
            let len = layout.sealed_len(i).unwrap_or(0) as usize;
            (i, &object[at..at + len])
        }))
    }
}

/// Segment `index` of `count`, sealed into one buffer from `alloc`.
/// `nonce` must be fresh random bytes from the caller.
pub fn seal<B: DerefMut<Target = [u8]>>(
    plain: &[u8],
    key: &[u8],
    upload_id: &[u8; UPLOAD_ID],
    index: u32,
    count: u32,
    nonce: [u8; NONCE],
    alloc: impl FnOnce(usize) -> Option<B>,
) -> Result<B, Error> {
    let aad = aad(upload_id, index, count)?;
    envelope::seal_parts(
        &envelope::cipher(key)?,
        nonce,
        &aad,
        &nonce,
        &[],
        plain,
        alloc,
    )
}

/// Opens one segment by index (random access, e.g. a ranged read). Checks
/// only that this segment is segment `index` of `count` of this upload; a
/// whole-file read goes through `Reader`.
pub fn open<B: DerefMut<Target = [u8]>>(
    sealed: &[u8],
    key: &[u8],
    upload_id: &[u8; UPLOAD_ID],
    index: u32,
    count: u32,
    alloc: impl FnOnce(usize) -> Option<B>,
) -> Result<B, Error> {
    open_with(&OpenKey::new(key)?, sealed, upload_id, index, count, alloc)
}

fn open_with<B: DerefMut<Target = [u8]>>(
    key: &OpenKey,
    sealed: &[u8],
    upload_id: &[u8; UPLOAD_ID],
    index: u32,
    count: u32,
    alloc: impl FnOnce(usize) -> Option<B>,
) -> Result<B, Error> {
    let aad = aad(upload_id, index, count)?;
    if sealed.len() < OVERHEAD {
        return Err(Error);
    }
    let (nonce, ct) = sealed.split_at(NONCE);
    // A 12-byte nonce field is format 0: no codec byte, nothing inflated.
    match key.open(ct, nonce, &aad, usize::MAX, alloc)? {
        Opened::InPlace(buf, 0) => Ok(buf),
        _ => Err(Error),
    }
}

/// The reader rules both formats share, as a sticky state machine: each
/// index in range and opened once, the final segment last and nothing after
/// it, and (`finish`) none missing. AAD alone does not enforce these: it
/// binds a segment to its index, not to the set. Used by `Reader` (v2, with
/// the key), `PlainReader` (v2, AES-GCM done by the caller) and `ReaderV3`.
#[derive(Debug)]
pub(crate) struct Order {
    count: u32,
    seen: Vec<u64>,
    opened: u32,
    ended: bool,
    failed: bool,
}

impl Order {
    pub(crate) fn new(count: u32) -> Self {
        Self {
            count,
            seen: vec![0; (count as usize).div_ceil(64)],
            opened: 0,
            ended: false,
            failed: false,
        }
    }

    fn bit(index: u32) -> (usize, u64) {
        (index as usize / 64, 1u64 << (index % 64))
    }

    /// `Ok` if segment `index` may be opened next. Does not mark it.
    pub(crate) fn check(&self, index: u32) -> Result<(), Error> {
        if self.failed || self.ended || index >= self.count {
            return Err(Error);
        }
        let (word, bit) = Self::bit(index);
        if self.seen[word] & bit != 0 {
            return Err(Error);
        }
        Ok(())
    }

    /// Segment `index` opened (after `check`).
    pub(crate) fn mark(&mut self, index: u32) {
        let (word, bit) = Self::bit(index);
        self.seen[word] |= bit;
        self.opened += 1;
        self.ended = index == self.count - 1;
    }

    /// Records `out`'s failure, if any: every later call fails too.
    pub(crate) fn sticky<T>(&mut self, out: Result<T, Error>) -> Result<T, Error> {
        self.failed |= out.is_err();
        out
    }

    pub(crate) fn finish(&self) -> Result<(), Error> {
        if self.failed || self.opened != self.count {
            return Err(Error);
        }
        Ok(())
    }
}

/// Opens a whole file's segments and enforces the reader rules (`Order`),
/// each segment exactly its layout length. The first failure is sticky.
pub struct Reader {
    key: OpenKey,
    upload_id: [u8; UPLOAD_ID],
    layout: Layout,
    order: Order,
}

impl Reader {
    pub fn new(key: &[u8], upload_id: [u8; UPLOAD_ID], layout: Layout) -> Result<Self, Error> {
        Ok(Self {
            key: OpenKey::new(key)?,
            upload_id,
            layout,
            order: Order::new(layout.count),
        })
    }

    /// Segment `index`'s plaintext, in a buffer from `alloc`.
    pub fn open<B: DerefMut<Target = [u8]>>(
        &mut self,
        index: u32,
        sealed: &[u8],
        alloc: impl FnOnce(usize) -> Option<B>,
    ) -> Result<B, Error> {
        let out = self.try_open(index, sealed, alloc);
        self.order.sticky(out)
    }

    fn try_open<B: DerefMut<Target = [u8]>>(
        &mut self,
        index: u32,
        sealed: &[u8],
        alloc: impl FnOnce(usize) -> Option<B>,
    ) -> Result<B, Error> {
        self.order.check(index)?;
        if self.layout.sealed_len(index) != Some(sealed.len() as u64) {
            return Err(Error);
        }
        let count = self.layout.count;
        let plain = open_with(&self.key, sealed, &self.upload_id, index, count, alloc)?;
        self.order.mark(index);
        Ok(plain)
    }

    /// `Ok` once every segment opened and nothing failed.
    pub fn finish(self) -> Result<(), Error> {
        self.order.finish()
    }
}

/// `Reader` for a caller that runs AES-GCM itself (the web app, in
/// WebCrypto): `admit` a sealed segment's index and length before
/// decrypting it, then hand over its plaintext with `accept`. Same rules,
/// same stickiness; no key here.
#[derive(Debug)]
pub struct PlainReader {
    layout: Layout,
    order: Order,
    pending: Option<u32>,
}

impl PlainReader {
    pub fn new(layout: Layout) -> Self {
        Self {
            layout,
            order: Order::new(layout.count),
            pending: None,
        }
    }

    /// `Ok` if sealed segment `index` of `sealed_len` bytes may be decrypted
    /// next.
    pub fn admit(&mut self, index: u32, sealed_len: u64) -> Result<(), Error> {
        let out = self.order.check(index).and_then(|()| {
            (self.layout.sealed_len(index) == Some(sealed_len))
                .then_some(())
                .ok_or(Error)
        });
        self.pending = out.is_ok().then_some(index);
        self.order.sticky(out)
    }

    /// Segment `index`'s decrypted plaintext, which must be the admitted
    /// segment's and exactly its layout length.
    pub fn accept(&mut self, index: u32, plain: &[u8]) -> Result<(), Error> {
        let ok = self.pending.take() == Some(index)
            && self.layout.plain_len(index) == Some(plain.len() as u64);
        let out = ok.then_some(()).ok_or(Error);
        if out.is_ok() {
            self.order.mark(index);
        }
        self.order.sticky(out)
    }

    pub fn finish(&self) -> Result<(), Error> {
        self.order.finish()
    }
}

/// The v2 plaintext digest, fed the file's bytes in order in any split.
pub struct Digest {
    chunk: Context,
    filled: usize,
    hashes: Vec<[u8; SHA256_OUTPUT_LEN]>,
}

impl Default for Digest {
    fn default() -> Self {
        Self::new()
    }
}

impl Digest {
    pub fn new() -> Self {
        Self {
            chunk: Context::new(&SHA256),
            filled: 0,
            hashes: Vec::new(),
        }
    }

    pub fn update(&mut self, mut bytes: &[u8]) {
        while !bytes.is_empty() {
            let take = bytes.len().min(HASH_CHUNK - self.filled);
            self.chunk.update(&bytes[..take]);
            self.filled += take;
            bytes = &bytes[take..];
            if self.filled == HASH_CHUNK {
                self.end_chunk();
            }
        }
    }

    fn end_chunk(&mut self) {
        let done = std::mem::replace(&mut self.chunk, Context::new(&SHA256));
        let mut h = [0u8; SHA256_OUTPUT_LEN];
        h.copy_from_slice(done.finish().as_ref());
        self.hashes.push(h);
        self.filled = 0;
    }

    /// `Error` only past `u32::MAX` chunks (32 PiB).
    pub fn finish(mut self) -> Result<[u8; SHA256_OUTPUT_LEN], Error> {
        if self.filled > 0 {
            self.end_chunk();
        }
        of_chunk_hashes(&self.hashes)
    }
}

/// The digest from its chunks' SHA-256s, for a client that hashed the
/// `HASH_CHUNK` chunks itself (in parallel, say). An empty file has none.
pub fn of_chunk_hashes(
    hashes: &[[u8; SHA256_OUTPUT_LEN]],
) -> Result<[u8; SHA256_OUTPUT_LEN], Error> {
    let n = u32::try_from(hashes.len()).map_err(|_| Error)?;
    let mut c = Context::new(&SHA256);
    c.update(&n.to_be_bytes());
    for h in hashes {
        c.update(h);
    }
    let mut out = [0u8; SHA256_OUTPUT_LEN];
    out.copy_from_slice(c.finish().as_ref());
    Ok(out)
}

/// The digest of a whole plaintext in memory.
pub fn plaintext_digest(plain: &[u8]) -> Result<[u8; SHA256_OUTPUT_LEN], Error> {
    let mut d = Digest::new();
    d.update(plain);
    d.finish()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    fn vec(n: usize) -> Option<Vec<u8>> {
        Some(vec![0; n])
    }

    fn fixture() -> Value {
        serde_json::from_str(include_str!("../fixtures/segment_v2.json")).unwrap()
    }

    fn hex(v: &Value) -> Vec<u8> {
        let s = v.as_str().unwrap();
        (0..s.len())
            .step_by(2)
            .map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap())
            .collect()
    }

    fn num(v: &Value) -> u64 {
        v.as_u64().unwrap()
    }

    fn uuid(v: &Value) -> [u8; UPLOAD_ID] {
        let s: String = v.as_str().unwrap().chars().filter(|c| *c != '-').collect();
        hex(&Value::String(s)).try_into().unwrap()
    }

    /// Plaintext byte `i` of the fixture's objects and digests.
    fn pattern(size: usize) -> Vec<u8> {
        (0..size).map(|i| (i % 251) as u8).collect()
    }

    #[test]
    fn constants_match_the_fixture() {
        let f = fixture();
        assert_eq!(hex(&f["aad_prefix"]), AAD_PREFIX);
        assert_eq!(num(&f["overhead"]), OVERHEAD as u64);
        assert_eq!(num(&f["part_size"]), PART_SIZE);
        assert_eq!(num(&f["max_parts"]), u64::from(MAX_PARTS));
        assert_eq!(num(&f["hash_chunk"]), HASH_CHUNK as u64);
        assert_eq!(AAD_LEN, 45);
    }

    #[test]
    fn segments_match_the_elixir_vectors() {
        for s in fixture()["segments"].as_array().unwrap() {
            let name = s["name"].as_str().unwrap();
            let (key, up) = (hex(&s["key"]), uuid(&s["upload_id"]));
            let (i, n) = (num(&s["index"]) as u32, num(&s["count"]) as u32);
            let (plain, sealed) = (hex(&s["plain"]), hex(&s["sealed"]));

            assert_eq!(aad(&up, i, n).unwrap().to_vec(), hex(&s["aad"]), "{name}");
            assert_eq!(
                open(&sealed, &key, &up, i, n, vec).unwrap(),
                plain,
                "{name}"
            );
            // AES-GCM is deterministic given the nonce: the same bytes.
            let nonce: [u8; NONCE] = sealed[..NONCE].try_into().unwrap();
            assert_eq!(
                seal(&plain, &key, &up, i, n, nonce, vec).unwrap(),
                sealed,
                "{name}"
            );
            // Bound to index, count and upload id.
            assert!(open(&sealed, &key, &up, i, n + 1, vec).is_err(), "{name}");
            if i > 0 {
                assert!(open(&sealed, &key, &up, i - 1, n, vec).is_err(), "{name}");
            }
            let mut other = up;
            other[15] ^= 1;
            assert!(open(&sealed, &key, &other, i, n, vec).is_err(), "{name}");
        }
    }

    #[test]
    fn objects_follow_the_reader_rules() {
        for o in fixture()["objects"].as_array().unwrap() {
            let name = o["name"].as_str().unwrap();
            let layout = Layout::new(num(&o["size"]), num(&o["part_size"])).unwrap();
            let object = hex(&o["object"]);
            let read = || -> Result<Vec<u8>, Error> {
                let mut r = Reader::new(&hex(&o["key"]), uuid(&o["upload_id"]), layout)?;
                let mut out = Vec::new();
                for (i, seg) in layout.split(&object)? {
                    out.extend(r.open(i, seg, vec)?);
                }
                r.finish()?;
                Ok(out)
            };
            if o["ok"].as_bool().unwrap() {
                assert_eq!(read().unwrap(), hex(&o["plain"]), "{name}");
                assert_eq!(read().unwrap(), pattern(num(&o["size"]) as usize), "{name}");
            } else {
                assert!(read().is_err(), "{name}");
            }
        }
    }

    fn short_final() -> (Reader, Vec<Vec<u8>>) {
        let f = fixture();
        let o = f["objects"]
            .as_array()
            .unwrap()
            .iter()
            .find(|o| o["name"] == "short_final")
            .unwrap();
        let layout = Layout::new(num(&o["size"]), num(&o["part_size"])).unwrap();
        let object = hex(&o["object"]);
        let segs = layout
            .split(&object)
            .unwrap()
            .map(|(_, s)| s.to_vec())
            .collect();
        (
            Reader::new(&hex(&o["key"]), uuid(&o["upload_id"]), layout).unwrap(),
            segs,
        )
    }

    #[test]
    fn reader_accepts_any_order_ending_in_the_final_segment() {
        let (mut r, s) = short_final();
        r.open(1, &s[1], vec).unwrap();
        r.open(0, &s[0], vec).unwrap();
        r.open(2, &s[2], vec).unwrap();
        r.finish().unwrap();
    }

    #[test]
    fn reader_refuses_a_repeated_index() {
        let (mut r, s) = short_final();
        r.open(0, &s[0], vec).unwrap();
        assert!(r.open(0, &s[0], vec).is_err());
        assert!(r.open(1, &s[1], vec).is_err(), "failure is sticky");
        assert!(r.finish().is_err());
    }

    #[test]
    fn reader_refuses_an_index_out_of_range() {
        let (mut r, s) = short_final();
        assert!(r.open(3, &s[2], vec).is_err());
    }

    #[test]
    fn reader_refuses_anything_after_the_final_segment() {
        let (mut r, s) = short_final();
        r.open(0, &s[0], vec).unwrap();
        r.open(2, &s[2], vec).unwrap();
        assert!(r.open(1, &s[1], vec).is_err());
        assert!(r.finish().is_err());
    }

    #[test]
    fn reader_refuses_a_missing_segment() {
        let (mut r, s) = short_final();
        r.open(0, &s[0], vec).unwrap();
        r.open(1, &s[1], vec).unwrap();
        assert!(r.finish().is_err());
    }

    #[test]
    fn reader_refuses_a_segment_at_the_wrong_index_or_length() {
        let (mut r, s) = short_final();
        // Same length, wrong index: the AAD fails.
        assert!(r.open(0, &s[1], vec).is_err());
        let (mut r, s) = short_final();
        // The final segment offered as a full one: the length check fails.
        assert!(r.open(1, &s[2], vec).is_err());
        let (mut r, s) = short_final();
        let mut long = s[2].clone();
        long.push(0);
        assert!(r.open(2, &long, vec).is_err());
    }

    #[test]
    fn layouts_match_the_upload_rule() {
        for l in fixture()["layouts"].as_array().unwrap() {
            let size = num(&l["size"]);
            if l["error"] == "too_large" {
                assert!(Layout::for_size(size).is_err(), "{size}");
                continue;
            }
            let layout = Layout::for_size(size).unwrap();
            let n = num(&l["count"]) as u32;
            assert_eq!(layout.part_size(), num(&l["part_size"]), "{size}");
            assert_eq!(layout.count(), n, "{size}");
            assert_eq!(
                layout.plain_len(n - 1),
                Some(num(&l["last_plain"])),
                "{size}"
            );
            assert_eq!(layout.sealed_size(), num(&l["sealed_size"]), "{size}");
            assert_eq!(layout.plain_len(n), None);
            assert_eq!(
                layout.sealed_offset(n - 1).unwrap() + layout.sealed_len(n - 1).unwrap(),
                layout.sealed_size()
            );
        }
        assert_eq!(Layout::max_size(), 10_000 * PART_SIZE);
        assert!(Layout::new(1, 0).is_err());
    }

    #[test]
    fn layout_refuses_sizes_whose_sealed_math_overflows() {
        // A hostile stored row (or server reply, for a wasm client): every
        // sealed offset and length must fit u64, or Layout must refuse it.
        // Without the check these panic in debug and wrap in release.
        assert!(Layout::new(u64::MAX, u64::MAX).is_err());
        assert!(Layout::new(1, u64::MAX - 1).is_err());
        assert!(Layout::new(u64::MAX, u64::MAX / 2).is_err());
        let ok = Layout::new(u64::MAX - 2 * OVERHEAD as u64, 1 << 63).unwrap();
        assert_eq!(ok.sealed_size(), u64::MAX);
        let last = ok.count() - 1;
        assert_eq!(
            ok.sealed_offset(last).unwrap() + ok.sealed_len(last).unwrap(),
            ok.sealed_size()
        );
    }

    #[test]
    fn slices_map_a_byte_range_onto_segments() {
        let l = Layout::new(40, 16).unwrap();
        let all = |a, b| l.slices(a, b).unwrap().collect::<Vec<_>>();
        assert_eq!(all(0, 39), [(0, 0, 15), (1, 0, 15), (2, 0, 7)]);
        assert_eq!(all(5, 5), [(0, 5, 5)]);
        assert_eq!(all(15, 16), [(0, 15, 15), (1, 0, 0)]);
        assert_eq!(all(20, 35), [(1, 4, 15), (2, 0, 3)]);
        assert_eq!(all(39, 39), [(2, 7, 7)]);
        assert!(l.slices(0, 40).is_err());
        assert!(l.slices(6, 5).is_err());
        assert!(Layout::new(0, 16).unwrap().slices(0, 0).is_err());
    }

    #[test]
    fn index_of_maps_plaintext_offsets_to_segments() {
        let l = Layout::new(40, 16).unwrap();
        assert_eq!(
            [0, 15, 16, 31, 32, 39].map(|o| l.index_of(o)),
            [0, 0, 1, 1, 2, 2].map(Some)
        );
        assert_eq!(l.index_of(40), None);
        assert_eq!(Layout::new(0, 16).unwrap().index_of(0), None);
    }

    #[test]
    fn aad_refuses_index_at_or_past_count() {
        assert!(aad(&[0; 16], 1, 1).is_err());
        assert!(aad(&[0; 16], 0, 0).is_err());
        assert!(seal(b"x", &[1; 32], &[0; 16], 2, 2, [0; NONCE], vec).is_err());
        assert!(open(&[0; 40], &[1; 32], &[0; 16], 2, 2, vec).is_err());
        assert!(open(&[0; OVERHEAD - 1], &[1; 32], &[0; 16], 0, 1, vec).is_err());
    }

    #[test]
    fn digests_match_the_fixture_in_any_split() {
        for d in fixture()["digests"].as_array().unwrap() {
            let size = num(&d["size"]) as usize;
            let want = hex(&d["digest"]);
            let plain = pattern(size);
            assert_eq!(plaintext_digest(&plain).unwrap().to_vec(), want, "{size}");
            // Fed in odd pieces that straddle chunk boundaries.
            let mut dg = Digest::new();
            for piece in plain.chunks(3_000_017) {
                dg.update(piece);
            }
            assert_eq!(dg.finish().unwrap().to_vec(), want, "{size}");
            let hashes: Vec<[u8; 32]> = plain
                .chunks(HASH_CHUNK)
                .map(|c| {
                    ring::digest::digest(&SHA256, c)
                        .as_ref()
                        .try_into()
                        .unwrap()
                })
                .collect();
            assert_eq!(hashes.len() as u64, num(&d["chunk_count"]));
            assert_eq!(of_chunk_hashes(&hashes).unwrap().to_vec(), want, "{size}");
        }
    }

    #[test]
    fn empty_file_digest_is_sha256_of_a_zero_count() {
        let want = ring::digest::digest(&SHA256, &[0, 0, 0, 0]);
        assert_eq!(plaintext_digest(b"").unwrap(), want.as_ref());
    }
}

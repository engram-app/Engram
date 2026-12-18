//! Attachment content format v3: format v2's segments, each compressed
//! before it is sealed (spec: docs/superpowers/specs/
//! 2026-12-16-attachments-v3-compression.md, sections 4 and 5).
//!
//! - Plaintext segmentation is v2's: `Layout::for_size(size)`, every segment
//!   exactly `PART_SIZE` bytes but the last; a 0-byte file is one empty
//!   final segment.
//! - Sealed segment: `nonce(12) || GCM(codec(1) || payload) || tag(16)`,
//!   `OVERHEAD_V3 = 29`. Codec 0 = raw (payload is exactly `plain_len`
//!   bytes), 1 = one zstd frame with content size and checksum. The codec
//!   choice is the envelope's (`envelope::pick_codec`, `Mode::Auto`), plus
//!   the ratio cap: zstd is kept only if `payload * R_MAX >= plain_len`, so
//!   every segment is at least `floor(plain_len)` bytes sealed.
//! - AAD, fixed width, big-endian: `"attachments\0segment\0v3\0" ||
//!   upload_id(16) || index:u32 || count:u32 || final:u8 || plain_len:u32`.
//!   The prefix keeps v2 and v3 segments from opening as each other;
//!   `plain_len` is bound because the sealed length no longer implies it.
//! - Segment index: plaintext `count:u32 || sealed_len_0:u32 || ...`,
//!   sealed by the server with `envelope::seal` format 0 under the file key
//!   and the index AAD, stored as `nonce || ct || tag`. Offsets are prefix
//!   sums.
//! - Parts: the server alone runs `Packer::plan`; clients follow the plan.
use super::{Layout, Order, MAX_PARTS, OVERHEAD, PART_SIZE, UPLOAD_ID};
use crate::envelope::{self, Error, Mode, OpenKey, Opened, CODEC_RAW, CODEC_ZSTD, NONCE};
use std::borrow::Cow;
use std::ops::DerefMut;

/// Bytes a sealed v3 segment adds to its payload: nonce, codec byte, tag.
pub const OVERHEAD_V3: usize = OVERHEAD + 1;
/// The ratio cap: a segment that would compress past this is sealed raw.
pub const R_MAX: u64 = 32;
/// S3's minimum size of a non-final part; the packer closes a part once it
/// holds at least this much.
pub const PART_MIN: u64 = 5 << 20;
/// The largest non-final part the packer builds: just under `PART_MIN`,
/// plus the largest sealed segment.
pub const PART_MAX: u64 = PART_MIN - 1 + PART_SIZE + OVERHEAD_V3 as u64;
const AAD_V3_PREFIX: &[u8] = b"attachments\0segment\0v3\0";
pub const AAD_V3_LEN: usize = AAD_V3_PREFIX.len() + UPLOAD_ID + 4 + 4 + 1 + 4;
const INDEX_AAD_PREFIX: &[u8] = b"attachments\0segment-index\0v3\0";
pub const INDEX_AAD_LEN: usize = INDEX_AAD_PREFIX.len() + UPLOAD_ID + 4;

/// The fewest sealed bytes a segment of `plain_len` plaintext bytes may
/// have (the ratio cap). Every reader refuses a shorter one before
/// decrypting it.
pub fn floor(plain_len: u64) -> u64 {
    OVERHEAD_V3 as u64 + plain_len.div_ceil(R_MAX)
}

/// The most sealed bytes such a segment may have (stored raw).
pub fn ceiling(plain_len: u64) -> u64 {
    plain_len + OVERHEAD_V3 as u64
}

/// Segment `index` of `count`'s v3 AAD. `Error` unless `index < count` and
/// `plain_len <= PART_SIZE`.
pub fn aad_v3(
    upload_id: &[u8; UPLOAD_ID],
    index: u32,
    count: u32,
    plain_len: u64,
) -> Result<[u8; AAD_V3_LEN], Error> {
    if index >= count || plain_len > PART_SIZE {
        return Err(Error);
    }
    let p = AAD_V3_PREFIX.len();
    let mut a = [0u8; AAD_V3_LEN];
    a[..p].copy_from_slice(AAD_V3_PREFIX);
    a[p..p + UPLOAD_ID].copy_from_slice(upload_id);
    a[p + 16..p + 20].copy_from_slice(&index.to_be_bytes());
    a[p + 20..p + 24].copy_from_slice(&count.to_be_bytes());
    a[p + 24] = u8::from(index == count - 1);
    a[p + 25..p + 29].copy_from_slice(&(plain_len as u32).to_be_bytes());
    Ok(a)
}

/// The segment index's AAD for a file of `count` segments.
pub fn index_aad(upload_id: &[u8; UPLOAD_ID], count: u32) -> [u8; INDEX_AAD_LEN] {
    let p = INDEX_AAD_PREFIX.len();
    let mut a = [0u8; INDEX_AAD_LEN];
    a[..p].copy_from_slice(INDEX_AAD_PREFIX);
    a[p..p + UPLOAD_ID].copy_from_slice(upload_id);
    a[p + 16..].copy_from_slice(&count.to_be_bytes());
    a
}

/// A segment's codec and payload: the envelope's choice under `Mode::Auto`,
/// then the ratio cap. `Error` past `PART_SIZE` bytes.
pub fn frame_v3(plain: &[u8]) -> Result<(u8, Cow<'_, [u8]>), Error> {
    if plain.len() as u64 > PART_SIZE {
        return Err(Error);
    }
    Ok(match envelope::pick_codec(plain, Mode::Auto) {
        Some(z) if z.len() as u64 * R_MAX >= plain.len() as u64 => (CODEC_ZSTD, Cow::Owned(z)),
        _ => (CODEC_RAW, Cow::Borrowed(plain)),
    })
}

/// The sealed length `seal_v3` will give `plain` (a client's first pass).
/// Deterministic for the same input and build.
pub fn sealed_len_v3(plain: &[u8]) -> Result<u64, Error> {
    let (_, payload) = frame_v3(plain)?;
    Ok((OVERHEAD + 1 + payload.len()) as u64)
}

/// Segment `index` of `count`, compressed and sealed into one buffer from
/// `alloc`. `nonce` must be fresh random bytes from the caller.
pub fn seal_v3<B: DerefMut<Target = [u8]>>(
    plain: &[u8],
    key: &[u8],
    upload_id: &[u8; UPLOAD_ID],
    index: u32,
    count: u32,
    nonce: [u8; NONCE],
    alloc: impl FnOnce(usize) -> Option<B>,
) -> Result<B, Error> {
    let aad = aad_v3(upload_id, index, count, plain.len() as u64)?;
    let (codec, payload) = frame_v3(plain)?;
    envelope::seal_parts(
        &envelope::cipher(key)?,
        nonce,
        &aad,
        &nonce,
        &[codec],
        &payload,
        alloc,
    )
}

/// A v3 segment around ANY body (`codec || payload`, not checked): for
/// hostile-segment tests only (bombs, swapped codecs), in this crate, the
/// NIF's test hooks and the wasm tests. Never call it to write real data:
/// `seal_v3` is the sealer.
#[doc(hidden)]
#[allow(clippy::too_many_arguments)]
pub fn seal_body_v3_unchecked<B: DerefMut<Target = [u8]>>(
    body: &[u8],
    key: &[u8],
    upload_id: &[u8; UPLOAD_ID],
    index: u32,
    count: u32,
    plain_len: u64,
    nonce: [u8; NONCE],
    alloc: impl FnOnce(usize) -> Option<B>,
) -> Result<B, Error> {
    let aad = aad_v3(upload_id, index, count, plain_len)?;
    envelope::seal_parts(
        &envelope::cipher(key)?,
        nonce,
        &aad,
        &nonce,
        &[],
        body,
        alloc,
    )
}

/// A decrypted segment body (`codec || payload`) as exactly `plain_len`
/// plaintext bytes, or `Error`: empty body, unknown codec, a raw payload of
/// any other length, or a zstd frame that does not decode to exactly
/// `plain_len` within the window cap (`envelope::inflate_exact`). `plain_len`
/// comes from the reader's own layout, never from the segment.
pub fn open_body_v3(body: &[u8], plain_len: u64) -> Result<Cow<'_, [u8]>, Error> {
    let len = usize::try_from(plain_len).map_err(|_| Error)?;
    if plain_len > PART_SIZE {
        return Err(Error);
    }
    match body.split_first() {
        Some((&CODEC_RAW, payload)) if payload.len() == len => Ok(Cow::Borrowed(payload)),
        Some((&CODEC_ZSTD, frame)) => envelope::inflate_exact(frame, len)
            .map(Cow::Owned)
            .ok_or(Error),
        _ => Err(Error),
    }
}

/// `Ok` if a sealed segment of `sealed_len` bytes may hold `plain_len`
/// plaintext bytes under v3 (between the floor and the raw ceiling).
pub fn sealed_len_fits(plain_len: u64, sealed_len: u64) -> bool {
    plain_len <= PART_SIZE && (floor(plain_len)..=ceiling(plain_len)).contains(&sealed_len)
}

/// Opens one v3 segment by index (random access: a ranged read, or a server
/// stream that walks the index in order). `expected_len` is the index's
/// entry for it: a segment of any other length, or one under its floor, is
/// refused before decrypting. The plaintext is `buf[skip..]` of the buffer
/// from `alloc` (raw) or the inflated output.
#[allow(clippy::too_many_arguments)]
pub fn open_v3<B: DerefMut<Target = [u8]>>(
    sealed: &[u8],
    key: &[u8],
    upload_id: &[u8; UPLOAD_ID],
    index: u32,
    count: u32,
    plain_len: u64,
    expected_len: u64,
    alloc: impl FnOnce(usize) -> Option<B>,
) -> Result<Opened<B>, Error> {
    open_v3_with(
        &OpenKey::new(key)?,
        sealed,
        upload_id,
        index,
        count,
        plain_len,
        expected_len,
        alloc,
    )
}

#[allow(clippy::too_many_arguments)]
fn open_v3_with<B: DerefMut<Target = [u8]>>(
    key: &OpenKey,
    sealed: &[u8],
    upload_id: &[u8; UPLOAD_ID],
    index: u32,
    count: u32,
    plain_len: u64,
    expected_len: u64,
    alloc: impl FnOnce(usize) -> Option<B>,
) -> Result<Opened<B>, Error> {
    if sealed.len() as u64 != expected_len || !sealed_len_fits(plain_len, expected_len) {
        return Err(Error);
    }
    let aad = aad_v3(upload_id, index, count, plain_len)?;
    let (nonce, ct) = sealed.split_at(NONCE);
    // A 12-byte nonce field is envelope format 0: the body comes back as is.
    let buf = match key.open(ct, nonce, &aad, usize::MAX, alloc)? {
        Opened::InPlace(buf, 0) => buf,
        _ => return Err(Error),
    };
    match open_body_v3(&buf, plain_len)? {
        Cow::Borrowed(_) => Ok(Opened::InPlace(buf, 1)),
        Cow::Owned(v) => Ok(Opened::Inflated(v)),
    }
}

/// The segment index: each segment's sealed length, checked against the
/// file's layout (count, and each entry between its floor and its raw
/// ceiling), with prefix-sum offsets.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Index {
    lens: Vec<u32>,
    ends: Vec<u64>,
}

impl Index {
    /// `Error` unless there is one entry per segment of `layout` and each
    /// fits its segment (`sealed_len_fits`).
    pub fn new(layout: &Layout, lens: Vec<u32>) -> Result<Self, Error> {
        if layout.part_size() != PART_SIZE || lens.len() != layout.count() as usize {
            return Err(Error);
        }
        let mut ends = Vec::with_capacity(lens.len());
        let mut total = 0u64;
        for (i, &len) in lens.iter().enumerate() {
            let plain = layout.plain_len(i as u32).ok_or(Error)?;
            if !sealed_len_fits(plain, u64::from(len)) {
                return Err(Error);
            }
            total += u64::from(len);
            ends.push(total);
        }
        Ok(Self { lens, ends })
    }

    pub fn count(&self) -> u32 {
        self.lens.len() as u32
    }

    pub fn lens(&self) -> &[u32] {
        &self.lens
    }

    /// Segment `i`'s `(sealed_offset, sealed_len)` in the object.
    pub fn range(&self, i: u32) -> Option<(u64, u64)> {
        let i = i as usize;
        let len = u64::from(*self.lens.get(i)?);
        Some((self.ends[i] - len, len))
    }

    /// The whole sealed object's length.
    pub fn total(&self) -> u64 {
        self.ends.last().copied().unwrap_or(0)
    }

    /// The index plaintext, `count:u32 || len_0:u32 || ...`.
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(4 + 4 * self.lens.len());
        out.extend_from_slice(&self.count().to_be_bytes());
        for len in &self.lens {
            out.extend_from_slice(&len.to_be_bytes());
        }
        out
    }

    /// The index plaintext of a file with `layout`: exactly `4 + 4 * count`
    /// bytes, its count field the layout's, every entry fitting.
    pub fn decode(layout: &Layout, plain: &[u8]) -> Result<Self, Error> {
        let count = layout.count() as usize;
        if plain.len() != Self::plain_len(layout.count()) {
            return Err(Error);
        }
        let mut words = plain
            .chunks_exact(4)
            .map(|w| u32::from_be_bytes([w[0], w[1], w[2], w[3]]));
        if words.next() != Some(layout.count()) {
            return Err(Error);
        }
        let lens: Vec<u32> = words.collect();
        debug_assert_eq!(lens.len(), count);
        Self::new(layout, lens)
    }

    /// Plaintext bytes of an index of `count` entries.
    pub fn plain_len(count: u32) -> usize {
        4 + 4 * count as usize
    }

    /// Sealed bytes of an index of `count` entries: `nonce || ct || tag`.
    pub fn sealed_len(count: u32) -> usize {
        Self::plain_len(count) + OVERHEAD
    }

    /// `nonce || ct || tag` under the file key: envelope format 0 (no new
    /// sealer), AAD `index_aad`. `nonce` must be fresh random bytes.
    pub fn seal(
        &self,
        key: &[u8],
        upload_id: &[u8; UPLOAD_ID],
        nonce: [u8; NONCE],
    ) -> Result<Vec<u8>, Error> {
        let aad = index_aad(upload_id, self.count());
        let vec = |n| Some(vec![0u8; n]);
        let (ct, field) = envelope::seal(&self.encode(), key, &aad, Mode::None, nonce, vec)?;
        let mut out = Vec::with_capacity(field.len() + ct.len());
        out.extend_from_slice(&field);
        out.extend_from_slice(&ct);
        Ok(out)
    }

    /// Opens a sealed index for a file with `layout`. Its length is checked
    /// before decrypting; its entries are checked against the layout.
    pub fn open(
        layout: &Layout,
        sealed: &[u8],
        key: &[u8],
        upload_id: &[u8; UPLOAD_ID],
    ) -> Result<Self, Error> {
        if sealed.len() != Self::sealed_len(layout.count()) {
            return Err(Error);
        }
        let (nonce, ct) = sealed.split_at(NONCE);
        let aad = index_aad(upload_id, layout.count());
        let vec = |n| Some(vec![0u8; n]);
        match envelope::open(ct, nonce, key, &aad, usize::MAX, vec)? {
            Opened::InPlace(buf, 0) => Self::decode(layout, &buf),
            _ => Err(Error),
        }
    }
}

/// One upload part of a v3 object: segments `first..=last`, `len` bytes.
/// `n` is the S3 part number (1-based).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Part {
    pub n: u32,
    pub first: u32,
    pub last: u32,
    pub len: u64,
}

/// The server's part plan. Not a wire contract: clients follow the plan
/// start returns, so this may change in any release.
pub struct Packer;

impl Packer {
    /// Segments in order; a part closes once it holds at least `PART_MIN`
    /// bytes; the last part takes the rest. Parts never split a segment, so
    /// every non-last part is `PART_MIN..=PART_MAX` bytes and there are at
    /// most as many parts as segments (so at most `MAX_PARTS`).
    pub fn plan(index: &Index) -> Vec<Part> {
        let mut parts = Vec::new();
        let (mut first, mut len) = (0u32, 0u64);
        for (i, &seg) in index.lens().iter().enumerate() {
            len += u64::from(seg);
            let i = i as u32;
            if Self::closes(len, i + 1 == index.count()) {
                parts.push(Part {
                    n: parts.len() as u32 + 1,
                    first,
                    last: i,
                    len,
                });
                (first, len) = (i + 1, 0);
            }
        }
        debug_assert!(parts.len() <= MAX_PARTS as usize);
        parts
    }

    /// The packing rule, streamed: whether a part holding `len` sealed
    /// bytes (its segments so far, the latest included) closes after that
    /// segment. `plan` is built on it, so a sealer that sees one segment
    /// at a time (the server's staged-upload seal) packs exactly as `plan`
    /// would over the same lengths.
    pub fn closes(len: u64, is_last: bool) -> bool {
        len >= PART_MIN || is_last
    }
}

/// A whole v3 file's reader for a caller that runs AES-GCM itself (the web
/// app, in WebCrypto): `admit` each sealed segment's index and length
/// before decrypting it (the length must be its index entry, which is at
/// least its floor), then hand its decrypted body to `body`, which returns
/// exactly its plaintext. The reader rules (`Order`) apply, and the first
/// failure is sticky. TS never reads a codec byte or checks a length.
#[derive(Debug)]
pub struct ReaderV3 {
    layout: Layout,
    index: Index,
    order: Order,
    pending: Option<u32>,
}

impl ReaderV3 {
    /// `Error` unless `index` is `layout`'s.
    pub fn new(layout: Layout, index: Index) -> Result<Self, Error> {
        if index.count() != layout.count() || layout.part_size() != PART_SIZE {
            return Err(Error);
        }
        Ok(Self {
            order: Order::new(layout.count()),
            layout,
            index,
            pending: None,
        })
    }

    /// Segment `i`'s `(sealed_offset, sealed_len)` in the object.
    pub fn range(&self, i: u32) -> Option<(u64, u64)> {
        self.index.range(i)
    }

    /// Segment `i`'s plaintext length, from the layout.
    pub fn plain_len(&self, i: u32) -> Option<u64> {
        self.layout.plain_len(i)
    }

    pub fn count(&self) -> u32 {
        self.layout.count()
    }

    /// `Ok` if sealed segment `i` of `sealed_len` bytes may be decrypted
    /// next.
    pub fn admit(&mut self, i: u32, sealed_len: u64) -> Result<(), Error> {
        let out = self.order.check(i).and_then(|()| {
            let plain = self.layout.plain_len(i).ok_or(Error)?;
            let entry = self.index.range(i).ok_or(Error)?.1;
            (entry == sealed_len && sealed_len_fits(plain, sealed_len))
                .then_some(())
                .ok_or(Error)
        });
        self.pending = out.is_ok().then_some(i);
        self.order.sticky(out)
    }

    /// The admitted segment `i`'s decrypted body (`codec || payload`) as
    /// its plaintext.
    pub fn body<'b>(&mut self, i: u32, body: &'b [u8]) -> Result<Cow<'b, [u8]>, Error> {
        let out = self.try_body(i, body);
        if out.is_ok() {
            self.order.mark(i);
        }
        self.order.sticky(out)
    }

    fn try_body<'b>(&mut self, i: u32, body: &'b [u8]) -> Result<Cow<'b, [u8]>, Error> {
        if self.pending.take() != Some(i) {
            return Err(Error);
        }
        let entry = self.index.range(i).ok_or(Error)?.1;
        if (body.len() + OVERHEAD) as u64 != entry {
            return Err(Error);
        }
        open_body_v3(body, self.layout.plain_len(i).ok_or(Error)?)
    }

    /// Segment `i`, sealed, with the key: `admit`, decrypt and `body` in one
    /// call (native callers and tests).
    pub fn open<B: DerefMut<Target = [u8]>>(
        &mut self,
        key: &OpenKey,
        upload_id: &[u8; UPLOAD_ID],
        i: u32,
        sealed: &[u8],
        alloc: impl FnOnce(usize) -> Option<B>,
    ) -> Result<Vec<u8>, Error> {
        self.admit(i, sealed.len() as u64)?;
        let plain = self.layout.plain_len(i).ok_or(Error)?;
        let opened = open_v3_with(
            key,
            sealed,
            upload_id,
            i,
            self.layout.count(),
            plain,
            sealed.len() as u64,
            alloc,
        );
        self.pending = None;
        let out = match opened {
            Ok(Opened::InPlace(buf, skip)) => Ok(buf[skip..].to_vec()),
            Ok(Opened::Inflated(v)) => Ok(v),
            Ok(Opened::OverBudget) | Err(_) => Err(Error),
        };
        if out.is_ok() {
            self.order.mark(i);
        }
        self.order.sticky(out)
    }

    /// `Ok` once every segment opened and nothing failed.
    pub fn finish(&self) -> Result<(), Error> {
        self.order.finish()
    }
}

#[cfg(test)]
mod tests;

use super::super::{aad as aad_v2, open as open_v2, seal as seal_v2, PlainReader};
use super::*;
use serde_json::{json, Value};

const KEY: [u8; 32] = [7; 32];
const UP: [u8; UPLOAD_ID] = [0xab; UPLOAD_ID];
const NONCE_A: [u8; NONCE] = [3; NONCE];

fn vec(n: usize) -> Option<Vec<u8>> {
    Some(vec![0; n])
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

fn unhex(v: &Value) -> Vec<u8> {
    let s = v.as_str().unwrap();
    (0..s.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap())
        .collect()
}

fn sha(b: &[u8]) -> String {
    hex(ring::digest::digest(&ring::digest::SHA256, b).as_ref())
}

fn num(v: &Value) -> u64 {
    v.as_u64().unwrap()
}

/// Incompressible bytes without an RNG dependency (xorshift64), as in the
/// envelope tests.
fn noise(len: usize, seed: u64) -> Vec<u8> {
    let mut x = seed;
    (0..len)
        .map(|_| {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            (x >> 24) as u8
        })
        .collect()
}

/// Markdown-like text that compresses about as real notes do (a few x,
/// well under the ratio cap): words drawn from a small vocabulary by
/// xorshift, so it is not periodic.
fn text(len: usize) -> Vec<u8> {
    const WORDS: [&str; 32] = [
        "the",
        "note",
        "links",
        "[[Engram]]",
        "#tag",
        "and",
        "of",
        "vault",
        "sync",
        "a",
        "plugin",
        "markdown",
        "- item",
        "to",
        "with",
        "search",
        "attachment",
        "is",
        "in",
        "for",
        "canvas",
        "\n",
        "\n## Heading\n",
        "data",
        "on",
        "file",
        "that",
        "user",
        "server",
        "it",
        "S3",
        "key",
    ];
    let mut x = 0x2545_f491_4f6c_dd1du64;
    let mut out = Vec::with_capacity(len + 32);
    while out.len() < len {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        out.extend_from_slice(WORDS[(x >> 59) as usize].as_bytes());
        out.push(b' ');
    }
    out.truncate(len);
    out
}

fn opened(o: Opened<Vec<u8>>) -> Vec<u8> {
    match o {
        Opened::InPlace(buf, skip) => buf[skip..].to_vec(),
        Opened::Inflated(v) => v,
        Opened::OverBudget => panic!("no budget in v3"),
    }
}

fn seal(plain: &[u8], index: u32, count: u32) -> Vec<u8> {
    seal_v3(plain, &KEY, &UP, index, count, NONCE_A, vec).unwrap()
}

fn open(sealed: &[u8], index: u32, count: u32, plain_len: u64) -> Result<Vec<u8>, Error> {
    let len = sealed.len() as u64;
    open_v3(sealed, &KEY, &UP, index, count, plain_len, len, vec).map(opened)
}

/// A v3 segment around any body (codec byte included), authenticated under
/// the right key and AAD: what only a key holder could write.
fn seal_body(body: &[u8], index: u32, count: u32, plain_len: u64) -> Vec<u8> {
    seal_body_v3_unchecked(body, &KEY, &UP, index, count, plain_len, NONCE_A, vec).unwrap()
}

/// Opens `sealed` with no length precheck beyond the floor, so a hostile
/// body reaches the decoder.
fn open_any(sealed: &[u8], plain_len: u64) -> Result<Vec<u8>, Error> {
    open(sealed, 0, 1, plain_len)
}

/// A hand-built zstd frame with window descriptor byte `window` and an
/// 8-byte declared size `claimed`: `rle` 1 KiB RLE blocks of `b'x'`, then
/// `raw` 1 KiB raw blocks of `b'y'`.
fn hand_frame(window: u8, claimed: u64, rle: usize, raw: usize) -> Vec<u8> {
    let mut f = vec![0x28, 0xb5, 0x2f, 0xfd, 0b1100_0000, window];
    f.extend_from_slice(&claimed.to_le_bytes());
    for i in 0..rle + raw {
        let last = u32::from(i + 1 == rle + raw);
        let kind = if i < rle { 1 << 1 } else { 0 };
        let header = 1024u32 << 3 | kind | last;
        f.extend_from_slice(&header.to_le_bytes()[..3]);
        if i < rle {
            f.push(b'x');
        } else {
            f.extend_from_slice(&[b'y'; 1024]);
        }
    }
    f
}

#[test]
fn constants() {
    assert_eq!(OVERHEAD_V3, 29);
    assert_eq!(R_MAX, 32);
    assert_eq!(AAD_V3_LEN, 23 + 16 + 4 + 4 + 1 + 4);
    assert_eq!(PART_MAX, (5 << 20) - 1 + (8 << 20) + 29);
    assert_eq!(floor(0), 29);
    assert_eq!(floor(1), 30);
    assert_eq!(floor(PART_SIZE), 29 + (PART_SIZE / 32));
}

#[test]
fn round_trips_raw_and_zstd_and_picks_the_codec() {
    let t = text(PART_SIZE as usize);
    let n = noise(PART_SIZE as usize, 1);
    for (plain, zstd) in [(&t[..], true), (&n[..], false), (&b"hi"[..], false)] {
        let s = seal(plain, 0, 1);
        assert_eq!(s.len() as u64, sealed_len_v3(plain).unwrap());
        assert_eq!(s.len() < plain.len() + OVERHEAD_V3, zstd);
        assert_eq!(open(&s, 0, 1, plain.len() as u64).unwrap(), plain);
    }
}

#[test]
fn zero_byte_exactly_8_mib_and_one_more() {
    // 0 B: one empty final segment of 29 bytes.
    let l = Layout::for_size(0).unwrap();
    assert_eq!((l.count(), l.plain_len(0)), (1, Some(0)));
    let s = seal(b"", 0, 1);
    assert_eq!(s.len(), 29);
    assert_eq!(open(&s, 0, 1, 0).unwrap(), b"");
    // Exactly 8 MiB: one segment; 8 MiB + 1: two, the last one byte.
    assert_eq!(Layout::for_size(PART_SIZE).unwrap().count(), 1);
    let l = Layout::for_size(PART_SIZE + 1).unwrap();
    assert_eq!((l.count(), l.plain_len(1)), (2, Some(1)));
    let file = text(PART_SIZE as usize + 1);
    let segs = [
        seal(&file[..PART_SIZE as usize], 0, 2),
        seal(&file[PART_SIZE as usize..], 1, 2),
    ];
    let lens = segs.iter().map(|s| s.len() as u32).collect();
    let mut r = ReaderV3::new(l, Index::new(&l, lens).unwrap()).unwrap();
    let k = OpenKey::new(&KEY).unwrap();
    let mut out = r.open(&k, &UP, 0, &segs[0], vec).unwrap();
    out.extend(r.open(&k, &UP, 1, &segs[1], vec).unwrap());
    r.finish().unwrap();
    assert_eq!(out, file);
    // Past 8 MiB in one segment: refused by sealer and opener.
    let big = vec![0u8; PART_SIZE as usize + 1];
    assert!(seal_v3(&big, &KEY, &UP, 0, 1, NONCE_A, vec).is_err());
    assert!(aad_v3(&UP, 0, 1, PART_SIZE + 1).is_err());
}

#[test]
fn ratio_cap_raw_seals_a_zero_segment() {
    let zeros = vec![0u8; PART_SIZE as usize];
    let s = seal(&zeros, 0, 1);
    assert_eq!(s.len() as u64, PART_SIZE + 29, "raw: 32x exceeded");
    assert_eq!(open(&s, 0, 1, PART_SIZE).unwrap(), zeros);
    // Text at 3-10x keeps zstd, and every sealed segment meets its floor.
    let t = text(PART_SIZE as usize);
    let s = seal(&t, 0, 1);
    assert!((s.len() as u64) < PART_SIZE / 2);
    assert!(s.len() as u64 >= floor(PART_SIZE));
    // At the edge: payload * 32 >= plain keeps zstd; under it, raw.
    for len in [64usize, 1000, 4096, 1 << 20] {
        let z = vec![0u8; len];
        let s = sealed_len_v3(&z).unwrap();
        assert!(s >= floor(len as u64), "{len}");
    }
}

#[test]
fn v2_and_v3_never_open_as_each_other() {
    let plain = noise(1000, 2);
    let v2 = seal_v2(&plain, &KEY, &UP, 0, 1, NONCE_A, vec).unwrap();
    // A raw v3 segment of the same plaintext is one byte longer.
    let v3 = seal(&plain, 0, 1);
    assert_eq!(v3.len(), v2.len() + 1);
    assert!(open(&v2, 0, 1, plain.len() as u64).is_err());
    // Even a v2-length segment with a v3 length expectation: AAD differs.
    let len = v2.len() as u64;
    assert!(open_v3(&v2, &KEY, &UP, 0, 1, plain.len() as u64 - 1, len, vec).is_err());
    assert!(open_v2(&v3, &KEY, &UP, 0, 1, vec).is_err());
    // The prefixes differ, so no v3 AAD equals a v2 AAD.
    assert_ne!(
        aad_v2(&UP, 0, 1).unwrap()[..],
        aad_v3(&UP, 0, 1, 1000).unwrap()[..aad_v2(&UP, 0, 1).unwrap().len()]
    );
}

#[test]
fn hostile_segments_fail() {
    let t = text(64 << 10);
    let pl = t.len() as u64;
    let good = seal(&t, 0, 1);
    assert_eq!(open(&good, 0, 1, pl).unwrap(), t);
    // Wrong plain_len (AAD binds it), wrong index, count, upload id, key.
    assert!(open(&good, 0, 1, pl - 1).is_err());
    assert!(open(&good, 0, 2, pl).is_err());
    let mut other = UP;
    other[0] ^= 1;
    let len = good.len() as u64;
    assert!(open_v3(&good, &KEY, &other, 0, 1, pl, len, vec).is_err());
    assert!(open_v3(&good, &[8; 32], &UP, 0, 1, pl, len, vec).is_err());
    // A length other than the index entry: refused before decrypt.
    assert!(open_v3(&good, &KEY, &UP, 0, 1, pl, len + 1, vec).is_err());

    let frame = envelope::pick_codec(&t, Mode::Auto).unwrap();
    let body = |codec: u8, payload: &[u8]| [&[codec][..], payload].concat();
    // Swapped codec byte: a raw body read as zstd, a zstd body read as raw.
    assert!(open_any(&seal_body(&body(1, &t), 0, 1, pl), pl).is_err());
    assert!(open_any(&seal_body(&body(0, &frame), 0, 1, pl), pl).is_err());
    // Unknown codec, empty body.
    assert!(open_any(&seal_body(&body(2, &frame), 0, 1, pl), pl).is_err());
    assert!(open_any(&seal_body(&[], 0, 1, 0), 0).is_err());
    // Truncated frame, trailing bytes.
    let cut = &frame[..frame.len() - 1];
    assert!(open_any(&seal_body(&body(1, cut), 0, 1, pl), pl).is_err());
    let long = [&frame[..], &[0u8][..]].concat();
    assert!(open_any(&seal_body(&body(1, &long), 0, 1, pl), pl).is_err());
    // A frame declaring plain_len + 1 (a real frame of one byte more).
    let more = envelope::pick_codec(&text(t.len() + 1), Mode::Auto).unwrap();
    assert!(open_any(&seal_body(&body(1, &more), 0, 1, pl), pl).is_err());
    // Declares plain_len but decodes past it (1 MiB of RLE).
    let over = hand_frame(10 << 3, pl, 1024, 0);
    assert!(open_any(&seal_body(&body(1, &over), 0, 1, pl), pl).is_err());
    // A window of 2^24 (exponent 14) at an 8 MiB plain_len: refused. The
    // frame is mostly RLE (so zstd buffers and the window cap applies) plus
    // 512 KiB raw, to stay over the floor.
    let p8 = PART_SIZE;
    let (rle, raw) = (7 * 1024 + 512, 512);
    let big_window = hand_frame(14 << 3, p8, rle, raw);
    assert!(big_window.len() as u64 + 29 >= floor(p8));
    assert!(open_any(&seal_body(&body(1, &big_window), 0, 1, p8), p8).is_err());
    // The same frame at a 2^23 window opens: only the window differs.
    let ok_window = hand_frame(13 << 3, p8, rle, raw);
    assert_eq!(
        open_any(&seal_body(&body(1, &ok_window), 0, 1, p8), p8)
            .unwrap()
            .len() as u64,
        p8
    );
    // Under the floor: 8 MiB of 'x' as RLE blocks is a 32 KiB frame that
    // decodes fine, but past 32x its segment is refused before decrypting.
    let bomb = hand_frame(13 << 3, p8, 8 * 1024, 0);
    assert_eq!(
        envelope::inflate_exact(&bomb, p8 as usize).unwrap().len() as u64,
        p8
    );
    let sealed = seal_body(&body(1, &bomb), 0, 1, p8);
    assert!((sealed.len() as u64) < floor(p8));
    assert!(open_any(&sealed, p8).is_err());
}

#[test]
fn under_floor_and_over_ceiling_are_refused_before_decrypt() {
    let s = seal(&noise(100, 3), 0, 1);
    for (plain_len, sealed_len) in [(100, 28), (100, 129 + 1), (1 << 20, 29 + 100)] {
        assert!(!sealed_len_fits(plain_len, sealed_len));
        let r = open_v3(&s, &KEY, &UP, 0, 1, plain_len, sealed_len, vec);
        assert!(r.is_err());
    }
    assert!(sealed_len_fits(100, 129));
    assert!(sealed_len_fits(1 << 20, floor(1 << 20)));
    assert!(!sealed_len_fits(1 << 20, floor(1 << 20) - 1));
}

fn index_for(size: u64, lens: Vec<u32>) -> Result<Index, Error> {
    Index::new(&Layout::for_size(size).unwrap(), lens)
}

#[test]
fn index_checks_count_and_bounds() {
    let p = PART_SIZE;
    let ok = index_for(2 * p + 5, vec![floor(p) as u32, (p + 29) as u32, 34]).unwrap();
    assert_eq!(ok.range(0), Some((0, floor(p))));
    assert_eq!(ok.range(1), Some((floor(p), p + 29)));
    assert_eq!(ok.range(2), Some((floor(p) + p + 29, 34)));
    assert_eq!(ok.range(3), None);
    assert_eq!(ok.total(), floor(p) + p + 29 + 34);
    // Wrong count, an entry under its floor, over its raw ceiling.
    assert!(index_for(2 * p + 5, vec![floor(p) as u32, 34]).is_err());
    assert!(index_for(p, vec![floor(p) as u32 - 1]).is_err());
    assert!(index_for(p, vec![(p + 30) as u32]).is_err());
    assert!(index_for(5, vec![28]).is_err());
    assert!(index_for(0, vec![29]).is_ok());
}

#[test]
fn index_seals_and_opens_with_an_exact_length() {
    let size = 2 * PART_SIZE + 5;
    let layout = Layout::for_size(size).unwrap();
    let idx = Index::new(&layout, vec![floor(PART_SIZE) as u32, 300_000, 34]).unwrap();
    let sealed = idx.seal(&KEY, &UP, NONCE_A).unwrap();
    assert_eq!(sealed.len(), Index::sealed_len(3));
    assert_eq!(sealed.len(), 4 + 4 * 3 + 28);
    assert_eq!(Index::open(&layout, &sealed, &KEY, &UP).unwrap(), idx);
    // Wrong length (either way), wrong layout, upload id, key, tamper.
    assert!(Index::open(&layout, &sealed[..sealed.len() - 1], &KEY, &UP).is_err());
    let longer = [&sealed[..], &[0][..]].concat();
    assert!(Index::open(&layout, &longer, &KEY, &UP).is_err());
    let other_layout = Layout::for_size(3 * PART_SIZE).unwrap();
    assert!(Index::open(&other_layout, &sealed, &KEY, &UP).is_err());
    let mut other = UP;
    other[3] ^= 1;
    assert!(Index::open(&layout, &sealed, &KEY, &other).is_err());
    assert!(Index::open(&layout, &sealed, &[1; 32], &UP).is_err());
    let mut flipped = sealed.clone();
    flipped[20] ^= 1;
    assert!(Index::open(&layout, &flipped, &KEY, &UP).is_err());
    // A well-sealed index whose entries do not fit the layout is refused
    // after decrypting (a server bug, not an attacker: still fail closed).
    let bad = Index {
        lens: vec![1, 1, 1],
        ends: vec![1, 2, 3],
    };
    let sealed_bad = bad.seal(&KEY, &UP, NONCE_A).unwrap();
    assert!(Index::open(&layout, &sealed_bad, &KEY, &UP).is_err());
}

fn assert_plan_shape(idx: &Index, parts: &[Part]) {
    let mut next = 0u32;
    for (k, p) in parts.iter().enumerate() {
        assert_eq!(p.n as usize, k + 1);
        assert_eq!(p.first, next, "no segment skipped or split");
        assert!(p.last >= p.first);
        let sum: u64 = (p.first..=p.last).map(|i| idx.range(i).unwrap().1).sum();
        assert_eq!(p.len, sum);
        if k + 1 < parts.len() {
            assert!(
                (PART_MIN..=PART_MAX).contains(&p.len),
                "part {k}: {}",
                p.len
            );
        }
        next = p.last + 1;
    }
    assert_eq!(next, idx.count());
    assert!(parts.len() <= idx.count() as usize);
}

#[test]
fn packer_parts_are_whole_segments_within_bounds() {
    let p = PART_SIZE;
    let lo = floor(p) as u32;
    let hi = (p + 29) as u32;
    let mut seed = 7u64;
    for count in [1u32, 2, 3, 19, 20, 21, 64, 500] {
        let size = (u64::from(count) - 1) * p + 12345;
        let layout = Layout::for_size(size).unwrap();
        for _ in 0..20 {
            let lens: Vec<u32> = (0..count)
                .map(|i| {
                    seed ^= seed << 13;
                    seed ^= seed >> 7;
                    seed ^= seed << 17;
                    let plain = layout.plain_len(i).unwrap();
                    let (a, b) = (floor(plain), ceiling(plain));
                    (a + seed % (b - a + 1)) as u32
                })
                .collect();
            let idx = Index::new(&layout, lens).unwrap();
            assert_plan_shape(&idx, &Packer::plan(&idx));
        }
        if count > 1 {
            let mut all = vec![lo; count as usize - 1];
            all.push(floor(12345) as u32);
            let idx = Index::new(&layout, all).unwrap();
            assert_plan_shape(&idx, &Packer::plan(&idx));
            let mut all = vec![hi; count as usize - 1];
            all.push(ceiling(12345) as u32);
            let idx = Index::new(&layout, all).unwrap();
            let parts = Packer::plan(&idx);
            assert_eq!(parts.len(), count as usize, "raw: one segment a part");
            assert_plan_shape(&idx, &parts);
        }
    }
}

/// Streaming `Packer::closes` over the same sealed lengths yields `plan`'s
/// parts, so the server's one-segment-at-a-time sealer packs as `plan`.
#[test]
fn packer_closes_streamed_equals_plan() {
    let p = PART_SIZE;
    let mut seed = 0x9E37_79B9_7F4A_7C15u64;
    for count in [1u32, 2, 3, 19, 20, 21, 64, 500] {
        let size = (u64::from(count) - 1) * p + 12345;
        let layout = Layout::for_size(size).unwrap();
        for _ in 0..20 {
            let lens: Vec<u32> = (0..count)
                .map(|i| {
                    seed ^= seed << 13;
                    seed ^= seed >> 7;
                    seed ^= seed << 17;
                    let plain = layout.plain_len(i).unwrap();
                    let (a, b) = (floor(plain), ceiling(plain));
                    (a + seed % (b - a + 1)) as u32
                })
                .collect();
            let idx = Index::new(&layout, lens.clone()).unwrap();
            let mut streamed = Vec::new();
            let (mut first, mut len) = (0u32, 0u64);
            for (i, &seg) in lens.iter().enumerate() {
                let i = i as u32;
                len += u64::from(seg);
                if Packer::closes(len, i + 1 == count) {
                    streamed.push(Part {
                        n: streamed.len() as u32 + 1,
                        first,
                        last: i,
                        len,
                    });
                    (first, len) = (i + 1, 0);
                }
            }
            assert_eq!(streamed, Packer::plan(&idx), "count {count}");
        }
    }
    assert!(!Packer::closes(PART_MIN - 1, false));
    assert!(Packer::closes(PART_MIN, false));
    assert!(Packer::closes(0, true));
}

#[test]
fn reader_v3_enforces_order_lengths_and_stickiness() {
    let size = 2 * PART_SIZE + 10;
    let layout = Layout::for_size(size).unwrap();
    let file = text(size as usize);
    let segs: Vec<Vec<u8>> = (0..3u32)
        .map(|i| {
            let a = (i as u64 * PART_SIZE) as usize;
            let b = (a + PART_SIZE as usize).min(file.len());
            seal(&file[a..b], i, 3)
        })
        .collect();
    let idx = Index::new(&layout, segs.iter().map(|s| s.len() as u32).collect()).unwrap();
    let k = OpenKey::new(&KEY).unwrap();
    let fresh = || ReaderV3::new(layout, idx.clone()).unwrap();

    // Any order ending in the final segment.
    let mut r = fresh();
    r.open(&k, &UP, 1, &segs[1], vec).unwrap();
    r.open(&k, &UP, 0, &segs[0], vec).unwrap();
    r.open(&k, &UP, 2, &segs[2], vec).unwrap();
    r.finish().unwrap();
    // Repeated index; anything after the final; missing; out of range.
    let mut r = fresh();
    r.open(&k, &UP, 0, &segs[0], vec).unwrap();
    assert!(r.open(&k, &UP, 0, &segs[0], vec).is_err());
    assert!(r.open(&k, &UP, 1, &segs[1], vec).is_err(), "sticky");
    let mut r = fresh();
    r.open(&k, &UP, 2, &segs[2], vec).unwrap();
    assert!(r.open(&k, &UP, 0, &segs[0], vec).is_err());
    let mut r = fresh();
    r.open(&k, &UP, 0, &segs[0], vec).unwrap();
    assert!(r.finish().is_err());
    assert!(fresh().admit(3, 29).is_err());
    // Admit refuses a length other than the entry.
    assert!(fresh().admit(0, segs[0].len() as u64 + 1).is_err());

    // Keyless path (the web app): admit, decrypt elsewhere, body.
    let mut r = fresh();
    for (i, s) in segs.iter().enumerate() {
        let i = i as u32;
        r.admit(i, s.len() as u64).unwrap();
        let aad = aad_v3(&UP, i, 3, layout.plain_len(i).unwrap()).unwrap();
        let body = match k
            .open(&s[NONCE..], &s[..NONCE], &aad, usize::MAX, vec)
            .unwrap()
        {
            Opened::InPlace(b, 0) => b,
            _ => unreachable!(),
        };
        let a = (u64::from(i) * PART_SIZE) as usize;
        assert_eq!(&*r.body(i, &body).unwrap(), &file[a..a + r_len(&layout, i)]);
    }
    r.finish().unwrap();
    // Body without admit, or for another index, or of the wrong length.
    let mut r = fresh();
    assert!(r.body(0, &[0]).is_err());
    let mut r = fresh();
    r.admit(0, segs[0].len() as u64).unwrap();
    assert!(r.body(1, &[0]).is_err());
    let mut r = fresh();
    r.admit(0, segs[0].len() as u64).unwrap();
    assert!(r.body(0, &[0, 1, 2]).is_err());
    // A reader for another layout's index is refused.
    let other = Layout::for_size(size + PART_SIZE).unwrap();
    assert!(ReaderV3::new(other, idx.clone()).is_err());
}

fn r_len(l: &Layout, i: u32) -> usize {
    l.plain_len(i).unwrap() as usize
}

#[test]
fn plain_reader_is_the_v2_rules_without_a_key() {
    let layout = Layout::new(40, 16).unwrap();
    let mut r = PlainReader::new(layout);
    assert!(r.accept(0, &[0; 16]).is_err(), "accept needs admit");
    let mut r = PlainReader::new(layout);
    r.admit(1, 16 + 28).unwrap();
    r.accept(1, &[0; 16]).unwrap();
    r.admit(0, 44).unwrap();
    r.accept(0, &[0; 16]).unwrap();
    r.admit(2, 8 + 28).unwrap();
    assert!(r.accept(2, &[0; 9]).is_err(), "wrong plaintext length");
    assert!(r.finish().is_err());
    let mut r = PlainReader::new(layout);
    assert!(r.admit(0, 45).is_err());
    assert!(r.admit(0, 44).is_err(), "sticky");
}

// ---- Golden vectors shared with the NIF (Elixir) and the wasm build (TS).

const FIXTURE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/fixtures/segment_v3.json");

fn fixture_key() -> Vec<u8> {
    (0u8..32).collect()
}

fn fixture_upload() -> [u8; UPLOAD_ID] {
    core::array::from_fn(|i| 0x10 + i as u8)
}

/// The cases' plaintexts: hex in the fixture, or a fill for big ones.
fn case_plain(c: &Value) -> Vec<u8> {
    match c.get("plain") {
        Some(p) => unhex(p),
        None => vec![num(&c["fill"]) as u8; num(&c["plain_len"]) as usize],
    }
}

fn build_fixture() -> Value {
    let key = fixture_key();
    let up = fixture_upload();
    let cases: Vec<(&str, u32, u32, Vec<u8>, bool)> = vec![
        ("empty_final", 0, 1, vec![], true),
        ("tiny_raw", 0, 1, b"hello".to_vec(), true),
        ("text_zstd", 0, 1, text(4096), true),
        ("text_zstd_final_of_three", 2, 3, text(3000), true),
        ("noise_raw", 1, 3, noise(1024, 99), true),
        ("zeros_ratio_capped", 0, 1, vec![0; 65536], false),
    ];
    let segments: Vec<Value> = cases
        .into_iter()
        .enumerate()
        .map(|(k, (name, index, count, plain, inline))| {
            let nonce: [u8; NONCE] = core::array::from_fn(|i| (0x40 + k * 16 + i) as u8);
            let sealed = seal_v3(&plain, &key, &up, index, count, nonce, vec).unwrap();
            let (codec, _) = frame_v3(&plain).unwrap();
            let aad = aad_v3(&up, index, count, plain.len() as u64).unwrap();
            let mut v = json!({
                "name": name, "index": index, "count": count,
                "plain_len": plain.len(), "nonce": hex(&nonce), "aad": hex(&aad),
                "codec": codec, "sealed_len": sealed.len(), "sealed_sha256": sha(&sealed),
            });
            if inline {
                v["plain"] = json!(hex(&plain));
                v["sealed"] = json!(hex(&sealed));
            } else {
                v["fill"] = json!(0);
            }
            v
        })
        .collect();
    let size = 2 * PART_SIZE + 3000;
    let layout = Layout::for_size(size).unwrap();
    let lens = vec![floor(PART_SIZE) as u32, (PART_SIZE + 29) as u32, 1000];
    let idx = Index::new(&layout, lens.clone()).unwrap();
    let nonce = [0x77; NONCE];
    let index = json!({
        "size": size, "lens": lens, "nonce": hex(&nonce),
        "aad": hex(&index_aad(&up, 3)),
        "sealed": hex(&idx.seal(&key, &up, nonce).unwrap()),
        "ranges": (0..3).map(|i| idx.range(i).unwrap()).collect::<Vec<_>>(),
    });
    let plans: Vec<Value> = [
        ("all_raw", 3 * PART_SIZE, vec![PART_SIZE + 29; 3]),
        ("all_floor", 25 * PART_SIZE, vec![floor(PART_SIZE); 25]),
        (
            "mixed",
            4 * PART_SIZE + 100,
            vec![
                3 << 20,
                floor(PART_SIZE) + 1_000_000,
                PART_SIZE + 29,
                1 << 20,
                129,
            ],
        ),
        ("single_small", 10, vec![39]),
    ]
    .into_iter()
    .map(|(name, size, lens)| {
        let lens: Vec<u32> = lens.into_iter().map(|l| l as u32).collect();
        let idx = Index::new(&Layout::for_size(size).unwrap(), lens.clone()).unwrap();
        let parts: Vec<Value> = Packer::plan(&idx)
            .iter()
            .map(|p| json!([p.n, p.first, p.last, p.len]))
            .collect();
        json!({"name": name, "size": size, "sealed_lens": lens, "parts": parts})
    })
    .collect();
    json!({
        "_comment": "Golden vectors for attachment format v3, generated by \
            `cargo test -p engram_core regenerate_v3_fixture -- --ignored` \
            (engram_core is the reference). Hex bytes. Plans are [n, first_seg, last_seg, len].",
        "aad_prefix": hex(AAD_V3_PREFIX),
        "index_aad_prefix": hex(INDEX_AAD_PREFIX),
        "overhead_v3": OVERHEAD_V3, "r_max": R_MAX, "part_min": PART_MIN,
        "part_max": PART_MAX, "part_size": PART_SIZE,
        "key": hex(&key), "upload_id": hex(&up),
        "segments": segments, "index": index, "plans": plans,
    })
}

#[test]
#[ignore]
fn regenerate_v3_fixture() {
    let text = serde_json::to_string_pretty(&build_fixture()).unwrap();
    std::fs::write(FIXTURE, text + "\n").unwrap();
}

#[test]
fn matches_the_golden_fixture() {
    let f: Value = serde_json::from_str(&std::fs::read_to_string(FIXTURE).unwrap()).unwrap();
    // Byte for byte what this build seals: a change to the format, the codec
    // choice, zstd's output or the packer shows here (and in the NIF and
    // wasm tests reading the same file).
    assert_eq!(f, build_fixture());
    let (key, up) = (fixture_key(), fixture_upload());
    for c in f["segments"].as_array().unwrap() {
        let plain = case_plain(c);
        let (i, n) = (num(&c["index"]) as u32, num(&c["count"]) as u32);
        let sealed = match c.get("sealed") {
            Some(s) => unhex(s),
            None => {
                let nonce: [u8; NONCE] = unhex(&c["nonce"]).try_into().unwrap();
                seal_v3(&plain, &key, &up, i, n, nonce, vec).unwrap()
            }
        };
        assert_eq!(sha(&sealed), c["sealed_sha256"].as_str().unwrap());
        let len = sealed.len() as u64;
        let out = open_v3(&sealed, &key, &up, i, n, plain.len() as u64, len, vec);
        assert_eq!(opened(out.unwrap()), plain);
    }
}

/// Per 8 MiB segment, native: `cargo test --release -p engram_core
/// bench_v3 -- --ignored --nocapture`. The wasm figure comes from the web
/// app's bench (frontend). Text compresses; noise stands in for JPEG.
#[test]
#[ignore]
fn bench_v3_per_segment() {
    use std::time::Instant;
    let k = OpenKey::new(&KEY).unwrap();
    for (label, plain) in [
        ("text", text(PART_SIZE as usize)),
        ("jpeg-like", noise(PART_SIZE as usize, 5)),
    ] {
        let t = Instant::now();
        let len = sealed_len_v3(&plain).unwrap();
        let pass1 = t.elapsed();
        let t = Instant::now();
        let s = seal(&plain, 0, 1);
        let pass2 = t.elapsed();
        let t = Instant::now();
        let out = open_v3_with(&k, &s, &UP, 0, 1, PART_SIZE, len, vec).unwrap();
        let open_t = t.elapsed();
        assert_eq!(opened(out), plain);
        println!(
            "{label:10} sealed {len:>8} B ({:.1}x) | pass1 {pass1:?} | seal {pass2:?} | open {open_t:?}",
            PART_SIZE as f64 / len as f64
        );
    }
}

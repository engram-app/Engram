//! Bounds check for Yjs bytes a client sent, run before any of them reach a
//! yrs decoder (y_ex's NIF or ours).
//!
//! yrs sizes some buffers from counts read off the wire before it reads the
//! elements, and its `Any` decoder recurses once per nesting level with no
//! depth limit. A few crafted bytes can therefore ask for gigabytes, or
//! nest deep enough to overflow the scheduler thread's stack. Neither is a
//! panic `catch_unwind` could stop: both end the whole BEAM.
//!
//! This walks the same v1 grammar yrs 0.28 decodes (`Update::decode`,
//! `ItemContent::decode`, `Any::decode`, `IdSet::decode`, the y-protocols
//! sync and awareness envelopes) without allocating, and refuses:
//!
//! - any count the remaining input cannot back (count x the smallest
//!   encoding of one element > bytes left), so an accepted input's counts
//!   are real and yrs allocates at most a constant multiple of its size;
//! - `Any` nested deeper than [`MAX_ANY_DEPTH`];
//! - a varint longer than 10 bytes or wider than the field yrs reads.
//!
//! It accepts what yrs accepts for every real client update (golden test
//! below, bytes written by the JS library). Where it is stricter (depth,
//! over-wide varints) no Yjs client writes such bytes. Bytes after a
//! complete update are ignored, as yrs ignores them.

/// Most arrays and maps one `Any` value may nest. serde_json, which yrs uses for JSON
/// content, stops at 128; real note data nests a handful of levels.
pub const MAX_ANY_DEPTH: u32 = 64;

// y-protocols message and sync step tags.
const MSG_SYNC: u64 = 0;
const MSG_AWARENESS: u64 = 1;
const SYNC_STEP1: u64 = 0;
const SYNC_STEP2: u64 = 1;
const SYNC_UPDATE: u64 = 2;

// Struct info byte (yrs block.rs).
const BLOCK_GC: u8 = 0;
const BLOCK_SKIP: u8 = 10;
const HAS_ORIGIN: u8 = 0b1000_0000;
const HAS_RIGHT_ORIGIN: u8 = 0b0100_0000;
const HAS_PARENT_SUB: u8 = 0b0010_0000;

// Weak link flags (yrs types/mod.rs).
const WEAK_QUOTE: u8 = 0b0000_0001;
const WEAK_START_UNBOUNDED: u8 = 0b0000_1000;
const WEAK_END_UNBOUNDED: u8 = 0b0001_0000;
const WEAK_PARENT_ROOT: u8 = 0b0010_0000;

/// Whether a y-protocols v1 message is safe to hand to y_ex. A sync step 1
/// must hold a plausible state vector, a step 2 or update a whole update,
/// an awareness message a bounded entry list. Other message types carry
/// nothing yrs sizes from, so they pass. A frame without a one-byte tag
/// fails (see [`Reader::tag`]).
pub fn frame_ok(frame: &[u8]) -> bool {
    let mut r = Reader::new(frame);
    match r.tag() {
        Some(MSG_SYNC) => match (r.tag(), r.bytes()) {
            (Some(SYNC_STEP1), Some(sv)) => sv_ok(sv),
            (Some(SYNC_STEP2 | SYNC_UPDATE), Some(update)) => update_ok(update),
            _ => false,
        },
        Some(MSG_AWARENESS) => r.bytes().is_some_and(awareness_ok),
        Some(_) => true,
        None => false,
    }
}

/// Whether a v1 update walks cleanly (see the module doc).
pub fn update_ok(update: &[u8]) -> bool {
    walk_update(&mut Reader::new(update)).is_some()
}

/// Whether a v1 state vector's client count is backed by its bytes (each
/// client is a varint id and a varint clock, 2 bytes at least).
pub fn sv_ok(sv: &[u8]) -> bool {
    Reader::new(sv).count(32, 2).is_some()
}

/// `len, (client u64, clock u32, json string)*`, as y_ex reads it.
fn awareness_ok(update: &[u8]) -> bool {
    walk_awareness(&mut Reader::new(update)).is_some()
}

fn walk_awareness(r: &mut Reader) -> Option<()> {
    for _ in 0..r.count(64, 3)? {
        r.var(64)?;
        r.var(32)?;
        r.string()?;
    }
    Some(())
}

/// yrs `Update::decode`: per client `(struct count, client, clock,
/// structs)`, then the delete set `(client, range count, (clock, len)*)*`.
fn walk_update(r: &mut Reader) -> Option<()> {
    for _ in 0..r.count(32, 3)? {
        let structs = r.count(32, 2)?;
        r.var(64)?;
        r.var(32)?;
        for _ in 0..structs {
            walk_struct(r)?;
        }
    }
    for _ in 0..r.count(32, 2)? {
        r.var(64)?;
        for _ in 0..r.count(32, 2)? {
            r.var(32)?;
            r.var(32)?;
        }
    }
    Some(())
}

/// yrs `Update::decode_block`.
fn walk_struct(r: &mut Reader) -> Option<()> {
    let info = r.u8()?;
    if info == BLOCK_GC || info == BLOCK_SKIP {
        // yrs refuses an empty GC or skip.
        return (r.var(32)? > 0).then_some(());
    }
    if info & HAS_ORIGIN != 0 {
        r.id()?;
    }
    if info & HAS_RIGHT_ORIGIN != 0 {
        r.id()?;
    }
    if info & (HAS_ORIGIN | HAS_RIGHT_ORIGIN) == 0 {
        if r.var(32)? == 1 {
            r.string()?;
        } else {
            r.id()?;
        }
        if info & HAS_PARENT_SUB != 0 {
            r.string()?;
        }
    }
    walk_content(r, info & 0b1111)
}

/// yrs `ItemContent::decode`, by content ref.
fn walk_content(r: &mut Reader, content: u8) -> Option<()> {
    match content {
        // Deleted: a length.
        1 => r.var(32).map(drop),
        // JSON: yrs reads len + 1 strings and refuses a len past i32::MAX.
        2 => {
            let len = r.var(32)?;
            if len > i32::MAX as u64 || len + 1 > r.left() as u64 {
                return None;
            }
            for _ in 0..=len {
                r.string()?;
            }
            Some(())
        }
        // Binary.
        3 => r.bytes().map(drop),
        // String, Embed (JSON text yrs parses with serde_json, depth 128).
        4 | 5 => r.string(),
        // Format: key, JSON value.
        6 => {
            r.string()?;
            r.string()
        }
        7 => walk_type_ref(r),
        // Any: a count, then values.
        8 => {
            for _ in 0..r.count(32, 1)? {
                walk_any(r, 0)?;
            }
            Some(())
        }
        // Doc: guid, then an options Any.
        9 => {
            r.string()?;
            walk_any(r, 0)
        }
        _ => None,
    }
}

/// yrs `TypeRef::decode`.
fn walk_type_ref(r: &mut Reader) -> Option<()> {
    match r.u8()? {
        // Array, Map, Text, XmlFragment, XmlHook, XmlText, SubDoc, Undefined.
        0 | 1 | 2 | 4 | 5 | 6 | 9 | 15 => Some(()),
        // XmlElement: its tag name.
        3 => r.string(),
        // WeakLink (y_ex builds yrs with `weak`).
        7 => {
            let flags = r.u8()?;
            let scope = |r: &mut Reader| {
                if flags & WEAK_PARENT_ROOT != 0 {
                    r.string()
                } else {
                    r.id()
                }
            };
            if flags & WEAK_START_UNBOUNDED != 0 {
                scope(r)?;
            } else {
                r.id()?;
            }
            if flags & WEAK_END_UNBOUNDED != 0 {
                scope(r)?;
            } else if flags & WEAK_QUOTE != 0 {
                r.id()?;
            }
            Some(())
        }
        _ => None,
    }
}

/// yrs `Any::decode`, inside `depth` arrays or maps.
fn walk_any(r: &mut Reader, depth: u32) -> Option<()> {
    let tag = r.u8()?;
    if (tag == 117 || tag == 118) && depth >= MAX_ANY_DEPTH {
        return None;
    }
    match tag {
        // undefined, null, false, true.
        127 | 126 | 121 | 120 => Some(()),
        // Signed varint integer.
        125 => r.signed(),
        124 => r.skip(4),
        123 | 122 => r.skip(8),
        119 => r.string(),
        116 => r.bytes().map(drop),
        // Map: key string and value per entry, 2 bytes at least.
        118 => {
            for _ in 0..r.count(64, 2)? {
                r.string()?;
                walk_any(r, depth + 1)?;
            }
            Some(())
        }
        117 => {
            for _ in 0..r.count(64, 1)? {
                walk_any(r, depth + 1)?;
            }
            Some(())
        }
        _ => None,
    }
}

/// lib0 v1 reads over a byte slice. Every read is bounded by the input.
struct Reader<'a> {
    buf: &'a [u8],
    pos: usize,
}

impl<'a> Reader<'a> {
    fn new(buf: &'a [u8]) -> Self {
        Reader { buf, pos: 0 }
    }

    fn left(&self) -> usize {
        self.buf.len() - self.pos
    }

    fn u8(&mut self) -> Option<u8> {
        let b = *self.buf.get(self.pos)?;
        self.pos += 1;
        Some(b)
    }

    fn skip(&mut self, n: usize) -> Option<()> {
        self.take(n).map(drop)
    }

    fn take(&mut self, n: usize) -> Option<&'a [u8]> {
        if n > self.left() {
            return None;
        }
        let out = &self.buf[self.pos..self.pos + n];
        self.pos += n;
        Some(out)
    }

    /// An unsigned varint of at most 10 bytes whose value fits `bits`.
    fn var(&mut self, bits: u32) -> Option<u64> {
        let mut num: u128 = 0;
        for i in 0..10 {
            let b = self.u8()?;
            num |= ((b & 0x7f) as u128) << (7 * i);
            if b < 0x80 {
                return (num >> bits == 0).then_some(num as u64);
            }
        }
        None
    }

    /// A y-protocols message or sync step tag. yrs reads a tag as a varint
    /// that wraps at 32 bits, while y_ex and the channel match it as one raw
    /// byte, so a longer form could mean a different message to each. Every
    /// Yjs client writes one byte below 0x80; anything else is refused.
    fn tag(&mut self) -> Option<u64> {
        let b = self.u8()?;
        (b < 0x80).then_some(b as u64)
    }

    /// A signed varint (6 bits and a sign in the first byte), 10 bytes at most.
    fn signed(&mut self) -> Option<()> {
        for _ in 0..10 {
            if self.u8()? < 0x80 {
                return Some(());
            }
        }
        None
    }

    /// A count of elements that take `min` bytes each, refused when the
    /// bytes left cannot hold that many.
    fn count(&mut self, bits: u32, min: u64) -> Option<u64> {
        let n = self.var(bits)?;
        (n.checked_mul(min)? <= self.left() as u64).then_some(n)
    }

    /// A u32-length-prefixed byte string (yrs `read_buf`).
    fn bytes(&mut self) -> Option<&'a [u8]> {
        let n = self.var(32)? as usize;
        self.take(n)
    }

    /// A u32-length-prefixed UTF-8 string (yrs `read_string`).
    fn string(&mut self) -> Option<()> {
        std::str::from_utf8(self.bytes()?).ok().map(drop)
    }

    /// An ID: client u64, clock u32.
    fn id(&mut self) -> Option<()> {
        self.var(64)?;
        self.var(32).map(drop)
    }
}

#[cfg(test)]
mod tests {
    use super::{frame_ok, sv_ok, update_ok, MAX_ANY_DEPTH};
    use yrs::encoding::read::Error;
    use yrs::updates::decoder::Decode;
    use yrs::updates::encoder::Encode;
    use yrs::{Doc, Map, ReadTxn, StateVector, Text, Transact, Update};

    /// yrs reads it too, or refuses it only for JSON text it parses after
    /// the walk (an embed or format value), never for structure.
    fn yrs_agrees(bytes: &[u8]) -> bool {
        matches!(Update::decode_v1(bytes), Ok(_) | Err(Error::InvalidJSON(_)))
    }

    fn golden() -> Vec<(String, Vec<u8>)> {
        include_str!("testdata/yjs_updates_golden.txt")
            .lines()
            .map(|line| {
                let (name, hex) = line.split_once(' ').unwrap();
                let bytes = (0..hex.len())
                    .step_by(2)
                    .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap())
                    .collect();
                (name.to_string(), bytes)
            })
            .collect()
    }

    /// lib0's own varint writer, so the tests never restate the encoding.
    fn varuint(n: u64, out: &mut Vec<u8>) {
        yrs::encoding::write::Write::write_var(out, n);
    }

    /// `<<0, kind, varUint8Array(payload)>>`.
    fn sync_frame(kind: u8, payload: &[u8]) -> Vec<u8> {
        let mut f = vec![0, kind];
        varuint(payload.len() as u64, &mut f);
        f.extend_from_slice(payload);
        f
    }

    /// One client, one item at the root "m" (parent sub "k") holding
    /// ContentAny with a single value `any`, then an empty delete set.
    fn update_with_any(any: &[u8]) -> Vec<u8> {
        let mut u = vec![1, 1, 1, 0]; // 1 client, 1 struct, client 1, clock 0
        u.push(0x20 | 8); // parent sub, ContentAny
        u.extend_from_slice(&[1, 1, b'm', 1, b'k']); // root "m", key "k"
        u.push(1); // one value
        u.extend_from_slice(any);
        u.push(0); // delete set: no clients
        u
    }

    fn yrs_state(doc: &Doc) -> Vec<u8> {
        doc.transact()
            .encode_state_as_update_v1(&StateVector::default())
    }

    #[test]
    fn golden_js_updates_pass_and_yrs_agrees() {
        let all = golden();
        assert!(all.len() > 15);
        for (name, bytes) in all {
            assert!(Update::decode_v1(&bytes).is_ok(), "{name}: yrs rejects it");
            assert!(update_ok(&bytes), "{name}: rejected");
            assert!(frame_ok(&sync_frame(1, &bytes)), "{name}: step2 frame");
            assert!(frame_ok(&sync_frame(2, &bytes)), "{name}: update frame");
        }
    }

    #[test]
    fn yrs_written_updates_pass() {
        let doc = Doc::with_client_id(7);
        let text = doc.get_or_insert_text("content");
        let map = doc.get_or_insert_map("frontmatter");
        {
            let mut txn = doc.transact_mut();
            text.insert(&mut txn, 0, "hello world");
            text.remove_range(&mut txn, 0, 6);
            map.insert(&mut txn, "title", "a note");
            map.insert(&mut txn, "n", 3.5);
        }
        assert!(update_ok(&yrs_state(&doc)));
    }

    #[test]
    fn delete_set_count_the_input_cannot_back_is_refused() {
        // No structs, one delete-set client whose range count is ~4e9.
        let mut u = vec![0, 1, 5];
        varuint(u32::MAX as u64, &mut u);
        assert!(!update_ok(&u));
        assert!(!frame_ok(&sync_frame(2, &u)));
        assert!(!frame_ok(&sync_frame(1, &u)));
    }

    #[test]
    fn struct_and_client_counts_the_input_cannot_back_are_refused() {
        let mut clients = vec![];
        varuint(u32::MAX as u64, &mut clients);
        assert!(!update_ok(&clients));

        let mut structs = vec![1];
        varuint(u32::MAX as u64, &mut structs);
        structs.extend_from_slice(&[1, 0]);
        assert!(!update_ok(&structs));
    }

    #[test]
    fn any_array_and_map_lengths_the_input_cannot_back_are_refused() {
        for tag in [117u8, 118] {
            let mut any = vec![tag];
            varuint(1 << 35, &mut any);
            assert!(!update_ok(&update_with_any(&any)), "tag {tag}");
        }
        // Content-level Any count too.
        let mut u = vec![1, 1, 1, 0, 0x20 | 8, 1, 1, b'm', 1, b'k'];
        varuint(u32::MAX as u64, &mut u);
        u.push(0);
        assert!(!update_ok(&u));
    }

    #[test]
    fn nesting_is_capped() {
        let nested = |depth: u32| {
            let mut any = Vec::new();
            for _ in 0..depth {
                any.extend_from_slice(&[117, 1]); // array of one
            }
            any.push(126); // null
            update_with_any(&any)
        };
        let ok = nested(MAX_ANY_DEPTH);
        assert!(Update::decode_v1(&ok).is_ok(), "fixture is a real update");
        assert!(update_ok(&ok));
        assert!(!update_ok(&nested(MAX_ANY_DEPTH + 1)));
        // What a 5 MB frame could hold; never handed to yrs here.
        assert!(!update_ok(&nested(2_000_000)));

        let mut map_nested = Vec::new();
        for _ in 0..=MAX_ANY_DEPTH {
            map_nested.extend_from_slice(&[118, 1, 1, b'k']);
        }
        map_nested.push(126);
        assert!(!update_ok(&update_with_any(&map_nested)));
    }

    #[test]
    fn every_truncation_of_a_real_update_is_refused_without_panic() {
        for (name, bytes) in golden() {
            for cut in 0..bytes.len() {
                let prefix = &bytes[..cut];
                if update_ok(prefix) {
                    // A prefix can itself be a complete update (trailing
                    // bytes are ignored); yrs must then read it as well.
                    assert!(yrs_agrees(prefix), "{name} cut at {cut}");
                }
            }
        }
    }

    #[test]
    fn single_byte_mutations_never_pass_what_yrs_rejects() {
        for (name, bytes) in golden() {
            for i in 0..bytes.len() {
                for v in [0u8, 1, 0x7f, 0x80, 0xff] {
                    let mut m = bytes.clone();
                    m[i] = v;
                    if update_ok(&m) {
                        assert!(yrs_agrees(&m), "{name} byte {i} = {v}");
                    }
                }
            }
        }
    }

    #[test]
    fn varints_past_ten_bytes_or_the_field_width_are_refused() {
        // Struct count wider than u32.
        let mut u = vec![1];
        varuint(1 << 33, &mut u);
        assert!(!update_ok(&u));
        // Eleven-byte varint.
        let mut long = vec![0x80; 10];
        long.push(0);
        assert!(!update_ok(&long));
        // The largest u32 count is read, then refused for lack of bytes.
        let mut max = vec![];
        varuint(u32::MAX as u64, &mut max);
        assert!(!update_ok(&max));
    }

    #[test]
    fn empty_and_truncated_input_is_refused() {
        assert!(!update_ok(&[]));
        assert!(!update_ok(&[1]));
        assert!(!update_ok(&[0])); // no delete set
        assert!(update_ok(&[0, 0]));
        assert!(!frame_ok(&[0, 1]));
        assert!(!frame_ok(&[0, 2, 9]));
        assert!(!frame_ok(&[0, 1, 5]));
    }

    #[test]
    fn state_vectors_need_two_bytes_per_client() {
        assert!(sv_ok(&[0]));
        assert!(sv_ok(&[1, 5, 3]));
        assert!(!sv_ok(&[1, 5]));
        assert!(!sv_ok(&[]));
        assert!(!sv_ok(&[128, 128, 128, 128, 15]));
        let doc = Doc::with_client_id(9);
        doc.get_or_insert_text("content")
            .insert(&mut doc.transact_mut(), 0, "x");
        assert!(sv_ok(&doc.transact().state_vector().encode_v1()));

        assert!(frame_ok(&sync_frame(0, &[1, 5, 3])));
        assert!(!frame_ok(&sync_frame(0, &[128, 128, 128, 128, 15])));
        assert!(!frame_ok(&[0, 0]));
        assert!(!frame_ok(&[0, 0, 0]));
        assert!(!frame_ok(&[0, 0, 10, 1, 2]));
    }

    #[test]
    fn awareness_counts_are_bounded() {
        let mut ok = vec![1, 3, 1];
        ok.extend_from_slice(&[2, b'{', b'}']);
        let mut frame = vec![1];
        varuint(ok.len() as u64, &mut frame);
        frame.extend_from_slice(&ok);
        assert!(frame_ok(&frame));

        let mut bad = vec![];
        varuint(1 << 40, &mut bad);
        let mut frame = vec![1];
        varuint(bad.len() as u64, &mut frame);
        frame.extend_from_slice(&bad);
        assert!(!frame_ok(&frame));
    }

    #[test]
    fn other_message_types_pass_through() {
        assert!(frame_ok(&[3])); // query awareness
        assert!(frame_ok(&[7, 7, 7]));
    }

    #[test]
    fn message_tags_must_be_one_byte() {
        use yrs::encoding::read::{Cursor, Read};

        // A payload that must never reach yrs (see the delete set test).
        let mut bomb = vec![0, 1, 5];
        varuint(u32::MAX as u64, &mut bomb);

        // A five-byte tag yrs reads as sync (its u32 varint wraps), followed
        // by a step2 frame body.
        let wide = [0x80, 0x80, 0x80, 0x80, 0x10];
        assert_eq!(Cursor::new(&wide).read_var::<u8>().ok(), Some(0));
        let mut f = wide.to_vec();
        f.extend_from_slice(&sync_frame(1, &bomb)[1..]);
        assert!(!frame_ok(&f));

        // Same for an awareness tag.
        let mut f = vec![0x81, 0x80, 0x80, 0x80, 0x10];
        varuint(3, &mut f);
        f.extend_from_slice(&[0x80, 0x80, 0x80, 0x80, 0x10]);
        assert!(!frame_ok(&f));

        // A two-byte sync step tag (y_ex reads it, the channel's raw byte
        // match does not), around a real update.
        let (_, real) = golden().remove(0);
        let mut f = vec![0, 0x81, 0x00];
        varuint(real.len() as u64, &mut f);
        f.extend_from_slice(&real);
        assert!(!frame_ok(&f));
        assert!(frame_ok(&sync_frame(1, &real)));

        // No tag at all.
        assert!(!frame_ok(&[]));
    }

    #[test]
    fn hand_built_xml_and_weak_link_type_refs_pass() {
        // ContentType XmlElement("p") under root "r".
        let xml = [1, 1, 1, 0, 7, 1, 1, b'r', 3, 1, b'p', 0];
        assert!(Update::decode_v1(&xml).is_ok());
        assert!(update_ok(&xml));
        // A weak link quoting two IDs (y_ex builds yrs with `weak`; this
        // crate does not, so only the walk is checked).
        let weak = [1, 1, 1, 0, 7, 1, 1, b'r', 7, 0b0000_0001, 1, 0, 1, 1, 0];
        assert!(update_ok(&weak));
        assert!(!update_ok(&weak[..weak.len() - 2]));
        // Unknown type ref.
        let bad = [1, 1, 1, 0, 7, 1, 1, b'r', 8, 0];
        assert!(!update_ok(&bad));
    }
}

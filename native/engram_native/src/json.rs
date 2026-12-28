//! JSON text -> Elixir terms, shaped exactly as `Jason.decode/1` returns them:
//! objects as maps with string keys (a repeated key keeps the FIRST value, as
//! Jason does), arrays as lists, integers as integers, other numbers as
//! floats, `null` as `nil`. Floats are correctly rounded (`float_roundtrip`),
//! as `:erlang.binary_to_float` is.
//!
//! Terms are built straight from the parser (a `DeserializeSeed` carrying the
//! `Env`), with no intermediate Rust tree.
//!
//! Client request bodies pass `max_values`: a dense body (`[1,1,...]`) costs
//! about 22 times its size in native memory, which no BEAM heap cap sees.
//!
//! Three documented differences: integers beyond i64/u64 come back as floats
//! (Jason: bignum; past the largest double it is an error), `-0` comes
//! back as the float `-0.0` (Jason: the integer 0), and nesting past
//! serde_json's 128 levels is an error (Jason: no limit).

use rustler::{Encoder, Env, NewBinary, Term};
use serde::de::{DeserializeSeed, Deserializer, MapAccess, SeqAccess, Visitor};
use std::cell::Cell;
use std::collections::HashSet;
use std::fmt;

#[derive(Debug, PartialEq)]
pub enum DecodeError {
    Invalid,
    TooManyValues,
}

/// `max_values` bounds the values and object keys decoded; `usize::MAX` is
/// no limit.
pub fn decode<'a>(env: Env<'a>, text: &[u8], max_values: usize) -> Result<Term<'a>, DecodeError> {
    let budget = Budget {
        left: Cell::new(max_values),
        over: Cell::new(false),
    };
    let mut de = serde_json::Deserializer::from_slice(text);
    TermSeed(env, &budget)
        .deserialize(&mut de)
        .and_then(|term| de.end().map(|()| term))
        .map_err(|_| {
            if budget.over.get() {
                DecodeError::TooManyValues
            } else {
                DecodeError::Invalid
            }
        })
}

struct Budget {
    left: Cell<usize>,
    over: Cell<bool>,
}

impl Budget {
    fn take<E: serde::de::Error>(&self) -> Result<(), E> {
        match self.left.get().checked_sub(1) {
            Some(left) => {
                self.left.set(left);
                Ok(())
            }
            None => {
                self.over.set(true);
                Err(E::custom("too many values"))
            }
        }
    }
}

/// Up to 64 bytes this is a heap binary. `str::encode` always allocates a
/// separate one plus its reference, so a body of many short strings crossed
/// Plug's heap cap where Jason's did not.
fn string_term<'a>(env: Env<'a>, s: &str) -> Term<'a> {
    let mut b = NewBinary::new(env, s.len());
    b.as_mut_slice().copy_from_slice(s.as_bytes());
    b.into()
}

#[derive(Clone, Copy)]
struct TermSeed<'a, 'b>(Env<'a>, &'b Budget);

impl<'de, 'a> DeserializeSeed<'de> for TermSeed<'a, '_> {
    type Value = Term<'a>;

    fn deserialize<D: Deserializer<'de>>(self, d: D) -> Result<Term<'a>, D::Error> {
        self.1.take()?;
        d.deserialize_any(self)
    }
}

impl<'de, 'a> Visitor<'de> for TermSeed<'a, '_> {
    type Value = Term<'a>;

    fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str("any JSON value")
    }
    fn visit_unit<E>(self) -> Result<Term<'a>, E> {
        Ok(rustler::types::atom::nil().encode(self.0))
    }
    fn visit_bool<E>(self, b: bool) -> Result<Term<'a>, E> {
        Ok(b.encode(self.0))
    }
    fn visit_i64<E>(self, i: i64) -> Result<Term<'a>, E> {
        Ok(i.encode(self.0))
    }
    fn visit_u64<E>(self, u: u64) -> Result<Term<'a>, E> {
        Ok(u.encode(self.0))
    }
    fn visit_f64<E>(self, f: f64) -> Result<Term<'a>, E> {
        Ok(f.encode(self.0))
    }
    fn visit_str<E>(self, s: &str) -> Result<Term<'a>, E> {
        Ok(string_term(self.0, s))
    }
    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Term<'a>, A::Error> {
        let mut items = Vec::with_capacity(seq.size_hint().unwrap_or(0));
        while let Some(t) = seq.next_element_seed(self)? {
            items.push(t);
        }
        Ok(items.encode(self.0))
    }
    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Term<'a>, A::Error> {
        let mut names: Vec<String> = Vec::new();
        let mut keys: Vec<Term<'a>> = Vec::new();
        let mut values: Vec<Term<'a>> = Vec::new();
        while let Some(name) = map.next_key::<String>()? {
            self.1.take()?;
            values.push(map.next_value_seed(self)?);
            keys.push(string_term(self.0, &name));
            names.push(name);
        }
        // The VM refuses a repeated key, so names are compared only then, and
        // by hash: a scan per key is quadratic in a body a client controls.
        if let Ok(term) = Term::map_from_term_arrays(self.0, &keys, &values) {
            return Ok(term);
        }
        let mut seen = HashSet::with_capacity(names.len());
        let first: Vec<bool> = names.iter().map(|n| seen.insert(n.as_str())).collect();
        let kept = |terms: Vec<Term<'a>>| -> Vec<Term<'a>> {
            let pairs = terms.into_iter().zip(&first);
            pairs.filter(|(_, f)| **f).map(|(t, _)| t).collect()
        };
        Ok(
            Term::map_from_term_arrays(self.0, &kept(keys), &kept(values))
                .expect("keys de-duplicated above"),
        )
    }
}

/// What `Jason` (its default `:json` escape) writes for one byte of a
/// string: 0 copies it, `b'u'` is `\u00XX` (uppercase hex), anything else
/// is that letter after a backslash. Bytes from 0x80 up are UTF-8 and copy.
const ESCAPE: [u8; 256] = {
    let mut t = [0u8; 256];
    let mut b = 0;
    while b < 0x20 {
        t[b] = b'u';
        b += 1;
    }
    t[0x08] = b'b';
    t[0x09] = b't';
    t[0x0A] = b'n';
    t[0x0C] = b'f';
    t[0x0D] = b'r';
    t[b'"' as usize] = b'"';
    t[b'\\' as usize] = b'\\';
    t
};

const HEX: &[u8; 16] = b"0123456789ABCDEF";

/// Bytes `escape_string_into` writes for `s`, quotes included.
pub fn escaped_len(s: &str) -> usize {
    s.bytes().fold(2, |n, b| {
        n + match ESCAPE[b as usize] {
            0 => 1,
            b'u' => 6,
            _ => 2,
        }
    })
}

/// `s` as a JSON string, quotes included, byte for byte what
/// `Jason.encode!(s)` returns. `out` must be `escaped_len(s)` long.
pub fn escape_string_into(s: &str, out: &mut [u8]) {
    let bytes = s.as_bytes();
    let mut o = 0;
    out[o] = b'"';
    o += 1;
    let mut start = 0;
    for (i, &b) in bytes.iter().enumerate() {
        let e = ESCAPE[b as usize];
        if e == 0 {
            continue;
        }
        let run = &bytes[start..i];
        out[o..o + run.len()].copy_from_slice(run);
        o += run.len();
        if e == b'u' {
            out[o..o + 6].copy_from_slice(&[
                b'\\',
                b'u',
                b'0',
                b'0',
                HEX[(b >> 4) as usize],
                HEX[(b & 0xF) as usize],
            ]);
            o += 6;
        } else {
            out[o] = b'\\';
            out[o + 1] = e;
            o += 2;
        }
        start = i + 1;
    }
    let run = &bytes[start..];
    out[o..o + run.len()].copy_from_slice(run);
    o += run.len();
    out[o] = b'"';
    debug_assert_eq!(o + 1, out.len());
}

#[cfg(test)]
mod escape_tests {
    use super::*;

    fn escape(s: &str) -> String {
        let mut out = vec![0u8; escaped_len(s)];
        escape_string_into(s, &mut out);
        String::from_utf8(out).unwrap()
    }

    #[test]
    fn escapes_like_jason() {
        assert_eq!(escape(""), "\"\"");
        assert_eq!(escape("plain"), "\"plain\"");
        assert_eq!(escape("a\"b\\c/d"), "\"a\\\"b\\\\c/d\"");
        assert_eq!(escape("\u{8}\t\n\u{c}\r"), "\"\\b\\t\\n\\f\\r\"");
        assert_eq!(escape("\u{0}\u{1f}\u{7f}"), "\"\\u0000\\u001F\u{7f}\"");
        assert_eq!(escape("café 日本 🙂 \u{2028}"), "\"café 日本 🙂 \u{2028}\"");
    }

    // Release throughput of the get_notes escape, against serde_json's own
    // string writer as a reference point (CI's Rust step prints it).
    #[test]
    #[ignore]
    fn json_string_bench() {
        let block = "## Section\n\nA paragraph about \"quoted\" things, café, 日本語 and 🙂.\n- path C:\\x\t(tab)\n\n";
        for mb in [0.2f64, 4.0] {
            let s = block.repeat((mb * 1e6) as usize / block.len());
            let best = |f: &dyn Fn() -> usize| {
                (0..7)
                    .map(|_| {
                        let t = std::time::Instant::now();
                        std::hint::black_box(f());
                        t.elapsed()
                    })
                    .min()
                    .unwrap()
            };
            let ours = best(&|| {
                let mut out = vec![0u8; escaped_len(&s)];
                escape_string_into(&s, &mut out);
                out.len()
            });
            let serde = best(&|| serde_json::to_vec(&s).unwrap().len());
            println!(
                "json_string {mb} MB: {:?} ({:.0} MB/s), serde_json {:?}",
                ours,
                s.len() as f64 / 1e6 / ours.as_secs_f64(),
                serde
            );
        }
    }

    #[test]
    fn every_byte_value_round_trips_through_serde() {
        let s: String = (0u32..0x800).filter_map(char::from_u32).collect();
        let back: String = serde_json::from_str(&escape(&s)).unwrap();
        assert_eq!(back, s);
    }
}

//! Elixir terms -> JSON text, byte for byte what `Jason.encode!/1` writes.
//!
//! Rust writes everything it can name: atoms, strings, integers of 64 bits,
//! floats, lists, plain maps, `Jason.OrderedObject` and ISO dates. Anything else
//! (a decimal, a fragment, a derived struct, a bignum, and every term Jason
//! refuses) is left as a HOLE for `Engram.Json`, which asks Jason, so protocol
//! implementations and error messages stay Jason's own.
//!
//! The result is one binary, or a list of binaries and holes: `{false, term}`
//! for a value, `{true, key}` for a map key.

use crate::json::atoms::{ordered_object, struct_key, values};
use crate::json::{escape_string_into, escaped_len};
use rustler::{types::atom, Binary, Encoder, Env, MapIterator, NewBinary, Term, TermType};
use std::fmt;
use std::io::Write;

rustler::atoms! {
    iso = "Elixir.Calendar.ISO",
    date = "Elixir.Date",
    naive = "Elixir.NaiveDateTime",
    date_time = "Elixir.DateTime",
    calendar, year, month, day, hour, minute, second, microsecond,
    time_zone, utc_offset, std_offset,
}

/// Deeper terms are holes: this recursion runs on a scheduler's C stack.
const MAX_DEPTH: usize = 128;

/// A string this long gets a binary of its own, written once at its exact
/// size, instead of growing the buffer and being copied out of it.
const OWN_BINARY: usize = 64 * 1024;

enum Stop {
    /// More than `budget` bytes: run again on a dirty scheduler.
    OverBudget,
    /// An improper list or a malformed `OrderedObject`: the whole term is one
    /// hole, and Jason raises on it.
    Refused,
}

/// Escaped text of the atoms written so far: a list of rows repeats its field
/// names, and reading one out of the VM costs more than writing it.
struct Names {
    /// `(atom, start, end)` in `text`, one slot per hash. No atom is 0.
    slots: [(usize, usize, usize); 64],
    text: Vec<u8>,
}

impl Names {
    const MAX_TEXT: usize = 16 * 1024;

    fn new() -> Self {
        Names {
            slots: [(0, 0, 0); 64],
            text: Vec::new(),
        }
    }

    /// `None` when `term` is not an atom.
    fn get(&mut self, term: Term) -> Option<&[u8]> {
        // An atom is an immediate: equal words are equal atoms. The low six
        // bits are its type tag.
        let word = term.as_c_arg();
        let slot = (word >> 6) % self.slots.len();
        let (held, start, end) = self.slots[slot];
        if held == word {
            return Some(&self.text[start..end]);
        }
        let name = term.atom_to_string().ok()?;
        if self.text.len() > Self::MAX_TEXT {
            self.text.clear();
            self.slots = [(0, 0, 0); 64];
        }
        let start = self.text.len();
        let end = start + escaped_len(&name);
        self.text.resize(end, 0);
        escape_string_into(&name, &mut self.text[start..]);
        self.slots[slot] = (word, start, end);
        Some(&self.text[start..end])
    }
}

struct Writer<'a> {
    env: Env<'a>,
    names: Names,
    out: Vec<u8>,
    parts: Vec<Term<'a>>,
    left: usize,
    indent: &'a [u8],
}

/// `None` past `budget` bytes of output.
pub fn encode<'a>(
    env: Env<'a>,
    term: Term<'a>,
    indent: &'a [u8],
    budget: usize,
) -> Option<Term<'a>> {
    let mut w = Writer {
        env,
        names: Names::new(),
        out: Vec::with_capacity(512),
        parts: Vec::new(),
        left: budget,
        indent,
    };
    match w.value(term, 0) {
        Ok(()) if w.parts.is_empty() => Some(binary(env, &w.out)),
        Ok(()) => {
            w.flush();
            Some(w.parts.encode(env))
        }
        Err(Stop::OverBudget) => None,
        Err(Stop::Refused) => Some(vec![(false, term)].encode(env)),
    }
}

fn binary<'a>(env: Env<'a>, bytes: &[u8]) -> Term<'a> {
    let mut b = NewBinary::new(env, bytes.len());
    b.as_mut_slice().copy_from_slice(bytes);
    b.into()
}

impl<'a> Writer<'a> {
    fn spend(&mut self, bytes: usize) -> Result<(), Stop> {
        self.left = self.left.checked_sub(bytes).ok_or(Stop::OverBudget)?;
        Ok(())
    }

    fn raw(&mut self, bytes: &[u8]) -> Result<(), Stop> {
        self.spend(bytes.len())?;
        self.out.extend_from_slice(bytes);
        Ok(())
    }

    fn display(&mut self, text: fmt::Arguments) -> Result<(), Stop> {
        let start = self.out.len();
        self.out.write_fmt(text).expect("a Vec takes every write");
        self.spend(self.out.len() - start)
    }

    /// The pretty form's line break before an item or a closing bracket.
    fn line(&mut self, depth: usize) -> Result<(), Stop> {
        if self.indent.is_empty() {
            return Ok(());
        }
        self.raw(b"\n")?;
        for _ in 0..depth {
            self.raw(self.indent)?;
        }
        Ok(())
    }

    fn flush(&mut self) {
        if !self.out.is_empty() {
            self.parts.push(binary(self.env, &self.out));
            self.out.clear();
        }
    }

    fn hole(&mut self, key: bool, term: Term<'a>) -> Result<(), Stop> {
        self.spend(16)?;
        self.flush();
        self.parts.push((key, term).encode(self.env));
        Ok(())
    }

    fn string(&mut self, s: &str) -> Result<(), Stop> {
        let len = escaped_len(s);
        self.spend(len)?;
        if len >= OWN_BINARY {
            self.flush();
            let mut b = NewBinary::new(self.env, len);
            escape_string_into(s, b.as_mut_slice());
            self.parts.push(b.into());
        } else {
            let start = self.out.len();
            self.out.resize(start + len, 0);
            escape_string_into(s, &mut self.out[start..]);
        }
        Ok(())
    }

    /// A string or atom; false when it is neither (or not UTF-8).
    fn text(&mut self, term: Term<'a>) -> Result<bool, Stop> {
        if term.is_atom() {
            let Some(name) = self.names.get(term) else {
                return Ok(false);
            };
            self.left = self.left.checked_sub(name.len()).ok_or(Stop::OverBudget)?;
            self.out.extend_from_slice(name);
            return Ok(true);
        }
        if let Ok(b) = term.decode::<Binary<'a>>() {
            // Before any byte is read, so an inline call never scans a string
            // longer than its budget.
            if b.len() > self.left {
                return Err(Stop::OverBudget);
            }
            return match std::str::from_utf8(b.as_slice()) {
                Ok(s) => self.string(s).map(|()| true),
                Err(_) => Ok(false),
            };
        }
        Ok(false)
    }

    fn value(&mut self, term: Term<'a>, depth: usize) -> Result<(), Stop> {
        match term.get_type() {
            TermType::Binary => {
                if !self.text(term)? {
                    self.hole(false, term)?;
                }
                Ok(())
            }
            TermType::Atom if term == atom::nil().to_term(self.env) => self.raw(b"null"),
            TermType::Atom if term == atom::true_().to_term(self.env) => self.raw(b"true"),
            TermType::Atom if term == atom::false_().to_term(self.env) => self.raw(b"false"),
            TermType::Atom => {
                if !self.text(term)? {
                    self.hole(false, term)?;
                }
                Ok(())
            }
            TermType::Integer => {
                if let Ok(i) = term.decode::<i64>() {
                    self.display(format_args!("{i}"))
                } else if let Ok(u) = term.decode::<u64>() {
                    self.display(format_args!("{u}"))
                } else {
                    self.hole(false, term)
                }
            }
            TermType::Float => match term.decode::<f64>() {
                Ok(f) => self.float(f),
                Err(_) => self.hole(false, term),
            },
            TermType::List if depth < MAX_DEPTH => self.list(term, depth + 1),
            TermType::Map if depth < MAX_DEPTH => self.map(term, depth + 1),
            _ => self.hole(false, term),
        }
    }

    fn list(&mut self, term: Term<'a>, depth: usize) -> Result<(), Stop> {
        self.raw(b"[")?;
        let mut rest = term;
        let mut first = true;
        while let Ok((head, tail)) = rest.list_get_cell() {
            if !first {
                self.raw(b",")?;
            }
            first = false;
            self.line(depth)?;
            self.value(head, depth)?;
            rest = tail;
        }
        if !rest.is_empty_list() {
            return Err(Stop::Refused);
        }
        if !first {
            self.line(depth - 1)?;
        }
        self.raw(b"]")
    }

    fn map(&mut self, term: Term<'a>, depth: usize) -> Result<(), Stop> {
        if let Ok(module) = term.map_get(struct_key()) {
            if module != ordered_object().to_term(self.env) {
                return match self.iso_date(term, module) {
                    Some(done) => done,
                    None => self.hole(false, term),
                };
            }
            let pairs = term.map_get(values()).map_err(|_| Stop::Refused)?;
            return self.ordered(pairs, depth);
        }
        let entries = MapIterator::new(term).ok_or(Stop::Refused)?;
        self.raw(b"{")?;
        let mut first = true;
        for (key, value) in entries {
            self.entry(first, key, value, depth)?;
            first = false;
        }
        if !first {
            self.line(depth - 1)?;
        }
        self.raw(b"}")
    }

    fn ordered(&mut self, pairs: Term<'a>, depth: usize) -> Result<(), Stop> {
        self.raw(b"{")?;
        let mut rest = pairs;
        let mut first = true;
        while let Ok((pair, tail)) = rest.list_get_cell() {
            let (key, value) = pair
                .decode::<(Term<'a>, Term<'a>)>()
                .map_err(|_| Stop::Refused)?;
            self.entry(first, key, value, depth)?;
            first = false;
            rest = tail;
        }
        if !rest.is_empty_list() {
            return Err(Stop::Refused);
        }
        if !first {
            self.line(depth - 1)?;
        }
        self.raw(b"}")
    }

    /// `to_iso8601/1` in quotes, for the dates every row carries: the ISO
    /// calendar, years 0 to 9999, UTC. `None` leaves the rest to Elixir.
    fn iso_date(&mut self, term: Term<'a>, module: Term<'a>) -> Option<Result<(), Stop>> {
        let env = self.env;
        let is = |a: rustler::Atom, t: Term<'a>| t == a.to_term(env);
        let field = |a: rustler::Atom| term.map_get(a).ok();
        let int = |a: rustler::Atom| field(a)?.decode::<u32>().ok();
        let utc = is(date_time(), module);
        if !(utc || is(naive(), module) || is(date(), module)) || !is(iso(), field(calendar())?) {
            return None;
        }
        let (y, m, d) = (int(year())?, int(month())?, int(day())?);
        if y > 9999 {
            return None;
        }
        if is(date(), module) {
            return Some(self.display(format_args!("\"{y:04}-{m:02}-{d:02}\"")));
        }
        let (h, min, s) = (int(hour())?, int(minute())?, int(second())?);
        let (us, precision) = field(microsecond())?.decode::<(u32, usize)>().ok()?;
        if us > 999_999 || precision > 6 {
            return None;
        }
        if utc {
            let zone = field(time_zone())?.decode::<Binary<'a>>().ok()?;
            if zone.as_slice() != b"Etc/UTC" || int(utc_offset())? != 0 || int(std_offset())? != 0 {
                return None;
            }
        }
        let end = if utc { "Z\"" } else { "\"" };
        let time = format_args!("\"{y:04}-{m:02}-{d:02}T{h:02}:{min:02}:{s:02}");
        Some(if precision == 0 {
            self.display(format_args!("{time}{end}"))
        } else {
            let part = us / 10u32.pow(6 - precision as u32);
            self.display(format_args!("{time}.{part:0precision$}{end}"))
        })
    }

    /// Most floats read the same from ryu and Erlang: digits on both sides of
    /// the point and no exponent. `float` has the rest.
    fn float(&mut self, f: f64) -> Result<(), Stop> {
        let mut buf = ryu::Buffer::new();
        let text = buf.format_finite(f);
        if same_as_erlang(f, text) {
            return self.raw(text.as_bytes());
        }
        self.raw(float(f).as_bytes())
    }

    fn entry(
        &mut self,
        first: bool,
        key: Term<'a>,
        value: Term<'a>,
        depth: usize,
    ) -> Result<(), Stop> {
        if !first {
            self.raw(b",")?;
        }
        self.line(depth)?;
        if !self.text(key)? {
            self.hole(true, key)?;
        }
        self.raw(if self.indent.is_empty() {
            &b":"[..]
        } else {
            b": "
        })?;
        self.value(value, depth)
    }
}

fn same_as_erlang(f: f64, text: &str) -> bool {
    let Some((int, frac)) = text.split_once('.') else {
        return false;
    };
    (1.0..9_007_199_254_740_992.0).contains(&f.abs())
        && !text.contains('e')
        && (frac != "0" || !int.ends_with('0'))
}

/// `:erlang.float_to_binary(f, [:short])`: the shortest digits that read back
/// as `f`, in decimal or scientific form, whichever is shorter (scientific
/// from 2^53 up).
fn float(f: f64) -> String {
    if f == 0.0 {
        return if f.is_sign_negative() { "-0.0" } else { "0.0" }.into();
    }
    let mut buf = ryu::Buffer::new();
    let text = buf.format_finite(f.abs());
    let (mantissa, exp) = text.split_once('e').unwrap_or((text, "0"));
    let (int, frac) = mantissa.split_once('.').unwrap_or((mantissa, ""));
    let all = format!("{int}{frac}");
    let lead = all.len() - all.trim_start_matches('0').len();
    let digits = all.trim_matches('0');
    // f = 0.DIGITS * 10^place
    let place = int.len() as i32 - lead as i32 + exp.parse::<i32>().unwrap_or(0);
    let len = digits.len() as i32;

    let scientific = || {
        let (head, tail) = digits.split_at(1);
        let tail = if tail.is_empty() { "0" } else { tail };
        format!("{head}.{tail}e{}", place - 1)
    };
    let cost = (place - 1).to_string().len() as i32 + if len == 1 { 3 } else { 2 };
    let body = if f.abs() >= 9_007_199_254_740_992.0 {
        scientific()
    } else if place <= 0 {
        if 2 - place <= cost || place == 0 {
            format!("0.{}{digits}", "0".repeat(-place as usize))
        } else {
            scientific()
        }
    } else if place >= len {
        if place - len + 2 <= cost {
            format!("{digits}{}.0", "0".repeat((place - len) as usize))
        } else {
            scientific()
        }
    } else {
        let (a, b) = digits.split_at(place as usize);
        format!("{a}.{b}")
    };
    if f < 0.0 {
        format!("-{body}")
    } else {
        body
    }
}

#[cfg(test)]
mod tests {
    use super::{float, same_as_erlang};

    // Values read from `:erlang.float_to_binary(f, [:short])` on OTP 29;
    // test/engram/json_test.exs compares random ones.
    #[test]
    fn floats_read_like_erlang() {
        for (f, text) in [
            (0.1, "0.1"),
            (-1.5, "-1.5"),
            (100.0, "100.0"),
            (1e5, "1.0e5"),
            (1766900001.25, "1766900001.25"),
            (0.001, "0.001"),
            (1e22, "1.0e22"),
            (1.25e-9, "1.25e-9"),
            (-0.0, "-0.0"),
        ] {
            assert_eq!(float(f), text);
            let ryu = ryu::Buffer::new().format_finite(f).to_owned();
            assert!(!same_as_erlang(f, &ryu) || ryu == text);
        }
    }
}

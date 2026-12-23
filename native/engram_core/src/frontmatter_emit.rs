//! The canonical frontmatter block: the one serializer every Engram writer
//! uses (backend NIF, `CrdtText.derive`, and the plugin and web app as
//! wasm32, pinned by `fixtures/frontmatter_canonical.json`).
//!
//! Input is what the CRDT stores: the key order (a Y.Array that may hold a
//! key twice after concurrent lifts), each good key's value as a JSON
//! string, and each degraded key's verbatim source span. Output is the YAML
//! block between the fences:
//!
//! - each key once, at its FIRST position in the order (`unique_keys`);
//! - a key with a raw span is copied verbatim (one trailing newline);
//! - any other key is rendered by Ymlr 5.1's rules (`Ymlr.Encode`), ported
//!   rule for rule: lists as a dash list indented two spaces (what
//!   Obsidian's Properties editor writes), quoting only where YAML needs it;
//! - LF between lines, one trailing newline, "" when nothing is left. A CR
//!   is always escaped.
//!
//! The value JSON is decoded as `Jason.decode/1` would (first of a repeated
//! object key wins, `-0` is the integer 0, a float that overflows is not
//! JSON), except that an unpaired surrogate (half an emoji, which a JS string
//! can hold) is U+FFFD; a value that is not JSON is the string itself. Floats print as
//! Erlang's `Float.to_string/1`. Where Ymlr follows the BEAM rather than a
//! rule, the canonical form picks one: object keys are always in bytewise
//! order (Ymlr follows hash order past 32 keys), a value nested deeper
//! than `MAX_DEPTH` is not JSON (Ymlr has no limit), and a map key holding a
//! line break is double-quoted with YAML escapes (Ymlr writes Elixir's
//! `inspect/1` of it, which for a key with control chars is a `<<9, ...>>`
//! byte list, not YAML). And text a YAML reader would not get back from
//! Ymlr's spelling is quoted (#3140, #3165): `plain_reads_back` and
//! `literal_reads_back`. Outside those, the output equals Ymlr byte for byte;
//! `content_hash` is taken over it, so the backend test diffs it against Ymlr
//! on generated input.

/// Deeper JSON is treated as a plain string. Bounds the recursion of both
/// the decoder and the render (a NIF runs on a scheduler's stack).
pub const MAX_DEPTH: usize = 64;

/// The order with each key once, at its first position.
pub fn unique_keys<'a>(order: &[&'a str]) -> Vec<&'a str> {
    let mut seen = std::collections::HashSet::with_capacity(order.len());
    order.iter().copied().filter(|k| seen.insert(*k)).collect()
}

/// The block for `order`: `value(key)` is a good key's JSON value, `raw(key)`
/// a degraded key's verbatim span (it wins over a value). A key with
/// neither is dropped.
pub fn emit<'a>(
    order: &[&'a str],
    value: impl Fn(&str) -> Option<&'a str>,
    raw: impl Fn(&str) -> Option<&'a str>,
) -> String {
    let mut out = String::new();
    for key in unique_keys(order) {
        if let Some(span) = raw(key) {
            out.push_str(span);
            if !span.is_empty() && !span.ends_with('\n') {
                out.push('\n');
            }
        } else if let Some(json) = value(key) {
            emit_key_into(&mut out, key, json);
        }
    }
    if !out.is_empty() && !out.ends_with('\n') {
        out.push('\n');
    }
    out
}

/// One key: `Ymlr.document!(%{key => Jason.decode!(json)})` minus `---\n`.
pub fn emit_key(key: &str, json: &str) -> String {
    let mut out = String::with_capacity(key.len() + json.len() + 8);
    emit_key_into(&mut out, key, json);
    out
}

fn emit_key_into(out: &mut String, key: &str, json: &str) {
    let v = decode(json).unwrap_or_else(|| Json::Str(json.to_string()));
    map_entry(out, key, &v, 0);
    out.push('\n');
}

/// A decoded value, as `Jason.decode/1` gives it.
#[derive(Debug, PartialEq)]
enum Json {
    Null,
    Bool(bool),
    /// The integer's digits, `-` only when nonzero.
    Int(String),
    Float(f64),
    Str(String),
    List(Vec<Json>),
    /// Keys in bytewise order, each once (the first wins).
    Object(Vec<(String, Json)>),
}

// ---------------------------------------------------------------- decode

/// `Jason.decode/1`, or None where it returns an error (or past MAX_DEPTH).
fn decode(s: &str) -> Option<Json> {
    let mut p = Parser {
        b: s.as_bytes(),
        s,
        i: 0,
    };
    p.ws();
    let v = p.value(0)?;
    p.ws();
    (p.i == p.b.len()).then_some(v)
}

struct Parser<'a> {
    b: &'a [u8],
    s: &'a str,
    i: usize,
}

impl Parser<'_> {
    fn ws(&mut self) {
        while matches!(self.b.get(self.i), Some(b' ' | b'\t' | b'\n' | b'\r')) {
            self.i += 1;
        }
    }

    fn lit(&mut self, word: &str, v: Json) -> Option<Json> {
        self.b[self.i..].starts_with(word.as_bytes()).then(|| {
            self.i += word.len();
            v
        })
    }

    fn value(&mut self, depth: usize) -> Option<Json> {
        if depth > MAX_DEPTH {
            return None;
        }
        match *self.b.get(self.i)? {
            b'n' => self.lit("null", Json::Null),
            b't' => self.lit("true", Json::Bool(true)),
            b'f' => self.lit("false", Json::Bool(false)),
            b'"' => self.string().map(Json::Str),
            b'[' => {
                self.i += 1;
                let mut items = Vec::new();
                self.ws();
                if self.b.get(self.i) == Some(&b']') {
                    self.i += 1;
                    return Some(Json::List(items));
                }
                loop {
                    self.ws();
                    items.push(self.value(depth + 1)?);
                    self.ws();
                    match *self.b.get(self.i)? {
                        b',' => self.i += 1,
                        b']' => {
                            self.i += 1;
                            return Some(Json::List(items));
                        }
                        _ => return None,
                    }
                }
            }
            b'{' => {
                self.i += 1;
                let mut pairs: Vec<(String, Json)> = Vec::new();
                self.ws();
                if self.b.get(self.i) == Some(&b'}') {
                    self.i += 1;
                    return Some(Json::Object(pairs));
                }
                loop {
                    self.ws();
                    if self.b.get(self.i) != Some(&b'"') {
                        return None;
                    }
                    let k = self.string()?;
                    self.ws();
                    if self.b.get(self.i) != Some(&b':') {
                        return None;
                    }
                    self.i += 1;
                    self.ws();
                    let v = self.value(depth + 1)?;
                    pairs.push((k, v));
                    self.ws();
                    match *self.b.get(self.i)? {
                        b',' => self.i += 1,
                        b'}' => {
                            self.i += 1;
                            break;
                        }
                        _ => return None,
                    }
                }
                // Stable: of a repeated key, the first stays first and wins.
                pairs.sort_by(|a, b| a.0.as_bytes().cmp(b.0.as_bytes()));
                pairs.dedup_by(|later, first| later.0 == first.0);
                Some(Json::Object(pairs))
            }
            b'-' | b'0'..=b'9' => self.number(),
            _ => None,
        }
    }

    fn number(&mut self) -> Option<Json> {
        let start = self.i;
        let digits = |p: &mut Self| {
            let s = p.i;
            while p.b.get(p.i).is_some_and(u8::is_ascii_digit) {
                p.i += 1;
            }
            p.i > s
        };
        if self.b[self.i] == b'-' {
            self.i += 1;
        }
        let int_start = self.i;
        if !digits(self) {
            return None;
        }
        // JSON forbids leading zeros.
        if self.b[int_start] == b'0' && self.i - int_start > 1 {
            return None;
        }
        let mut float = false;
        if self.b.get(self.i) == Some(&b'.') {
            self.i += 1;
            if !digits(self) {
                return None;
            }
            float = true;
        }
        if matches!(self.b.get(self.i), Some(b'e' | b'E')) {
            self.i += 1;
            if matches!(self.b.get(self.i), Some(b'+' | b'-')) {
                self.i += 1;
            }
            if !digits(self) {
                return None;
            }
            float = true;
        }
        let text = &self.s[start..self.i];
        if float {
            // Erlang's binary_to_float fails on overflow; Jason then errors.
            let f: f64 = text.parse().ok()?;
            return f.is_finite().then_some(Json::Float(f));
        }
        let digits = text.trim_start_matches('-');
        Some(Json::Int(if digits.bytes().all(|c| c == b'0') {
            "0".to_string()
        } else {
            text.to_string()
        }))
    }

    /// A JSON string at `self.i` (on its `"`). Raw control chars are
    /// errors, as in Jason; an unpaired surrogate, an error there, is U+FFFD.
    fn string(&mut self) -> Option<String> {
        self.i += 1;
        let mut out = String::new();
        loop {
            let run = self.i;
            while let Some(&c) = self.b.get(self.i) {
                if c == b'"' || c == b'\\' || c < 0x20 {
                    break;
                }
                self.i += 1;
            }
            out.push_str(&self.s[run..self.i]);
            match *self.b.get(self.i)? {
                b'"' => {
                    self.i += 1;
                    return Some(out);
                }
                b'\\' => {
                    self.i += 1;
                    let c = *self.b.get(self.i)?;
                    self.i += 1;
                    out.push(match c {
                        b'"' => '"',
                        b'\\' => '\\',
                        b'/' => '/',
                        b'b' => '\u{8}',
                        b'f' => '\u{C}',
                        b'n' => '\n',
                        b'r' => '\r',
                        b't' => '\t',
                        b'u' => {
                            let hi = self.hex4()?;
                            match (hi, self.low_surrogate(hi)) {
                                (_, Some(lo)) => {
                                    char::from_u32(0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00))?
                                }
                                (hi, None) => char::from_u32(hi).unwrap_or('\u{FFFD}'),
                            }
                        }
                        _ => return None,
                    });
                }
                _ => return None,
            }
        }
    }

    /// The `\uDC00`-`\uDFFF` escape that completes `hi`, if it is next.
    fn low_surrogate(&mut self, hi: u32) -> Option<u32> {
        let at = self.i;
        if (0xD800..=0xDBFF).contains(&hi) && self.b[at..].starts_with(b"\\u") {
            self.i += 2;
            if let Some(lo) = self.hex4().filter(|lo| (0xDC00..=0xDFFF).contains(lo)) {
                return Some(lo);
            }
            self.i = at;
        }
        None
    }

    fn hex4(&mut self) -> Option<u32> {
        let h = self.s.get(self.i..self.i + 4)?;
        if !h.bytes().all(|c| c.is_ascii_hexdigit()) {
            return None;
        }
        self.i += 4;
        u32::from_str_radix(h, 16).ok()
    }
}

// ---------------------------------------------------------------- floats

/// Erlang's `float_to_binary(f, [short])` (`Float.to_string/1`): the
/// shortest round-trip digits, in decimal or scientific notation, whichever
/// is shorter (decimal on a tie), except that an integral value of at least
/// 2^53 is always scientific.
pub fn erlang_float(f: f64) -> String {
    let sci = shortest_digits(f);
    let (neg, sci) = match sci.strip_prefix('-') {
        Some(rest) => (true, rest),
        None => (false, sci.as_str()),
    };
    let (mant, exp) = sci.split_once('e').unwrap_or((sci, "0"));
    let exp: i64 = exp.parse().unwrap_or(0);
    let digits: String = mant.chars().filter(|c| *c != '.').collect();
    let n = digits.len() as i64;

    let mut s_form = String::new();
    s_form.push_str(&digits[..1]);
    s_form.push('.');
    s_form.push_str(if n > 1 { &digits[1..] } else { "0" });
    s_form.push('e');
    s_form.push_str(&exp.to_string());

    let p = exp + 1; // digits before the point
    let d_form = if p <= 0 {
        format!("0.{}{}", "0".repeat((-p) as usize), digits)
    } else if p >= n {
        format!("{}{}.0", digits, "0".repeat((p - n) as usize))
    } else {
        format!("{}.{}", &digits[..p as usize], &digits[p as usize..])
    };

    let big_int = f.fract() == 0.0 && f.abs() >= 9_007_199_254_740_992.0;
    let body = if big_int || s_form.len() < d_form.len() {
        s_form
    } else {
        d_form
    };
    if neg {
        format!("-{body}")
    } else {
        body
    }
}

/// `{:e}` digits as Erlang's Ryu picks them. Rust's `{:e}` finds the
/// shortest digit count that round-trips, but on an exact tie in the last
/// digit (9180420797851.0625 at 16 digits) it rounds up, where Ryu takes the
/// candidate closest to the exact value and, on a tie, the even one. Rust's
/// fixed-precision `{:.N e}` is exact with round-half-even, so re-formatting
/// at that digit count gives Ryu's choice; it is kept only if it still
/// round-trips (it always does here, checked rather than assumed).
fn shortest_digits(f: f64) -> String {
    let shortest = format!("{f:e}");
    let mant = shortest.split('e').next().unwrap_or("");
    let n = mant.bytes().filter(u8::is_ascii_digit).count();
    let even = format!("{:.*e}", n.saturating_sub(1), f);
    if even.parse::<f64>() == Ok(f) {
        even
    } else {
        shortest
    }
}

// ---------------------------------------------------------------- render

fn indent(out: &mut String, level: usize) {
    out.push('\n');
    for _ in 0..level {
        out.push_str("  ");
    }
}

/// `Ymlr.Encode.map/3`'s entry for (key, value) in a map at `level`.
fn map_entry(out: &mut String, key: &str, v: &Json, level: usize) {
    string(out, key, None);
    out.push(':');
    match v {
        Json::Null => {}
        Json::List(items) if items.is_empty() => out.push_str(" []"),
        Json::Object(pairs) if pairs.is_empty() => out.push_str(" {}"),
        Json::Object(_) | Json::List(_) => {
            indent(out, level);
            out.push_str("  ");
            value(out, v, level + 1);
        }
        _ => {
            out.push(' ');
            value(out, v, level + 1);
        }
    }
}

/// `Ymlr.Encoder.encode/3`.
fn value(out: &mut String, v: &Json, level: usize) {
    match v {
        // Only reached as a list item (handled there) or a map value
        // (handled in map_entry); Ymlr writes nothing for it.
        Json::Null => {}
        Json::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
        Json::Int(i) => out.push_str(i),
        Json::Float(f) => out.push_str(&erlang_float(*f)),
        Json::Str(s) => string(out, s, Some(level)),
        Json::List(items) if items.is_empty() => out.push_str("[]"),
        Json::Object(pairs) if pairs.is_empty() => out.push_str("{}"),
        Json::List(items) => {
            for (n, item) in items.iter().enumerate() {
                if n > 0 {
                    indent(out, level);
                }
                match item {
                    Json::Null => out.push('-'),
                    Json::Str(s) if s.is_empty() => out.push_str("- \"\""),
                    item => {
                        out.push_str("- ");
                        value(out, item, level + 1);
                    }
                }
            }
        }
        Json::Object(pairs) => {
            for (n, (k, item)) in pairs.iter().enumerate() {
                if n > 0 {
                    indent(out, level);
                }
                map_entry(out, k, item, level);
            }
        }
    }
}

const EXACT_SINGLE: &[&str] = &[
    "", "~", "?", "-", "null", "Null", "NULL", "y", "Y", "n", "N", "yes", "Yes", "YES", "no", "No",
    "NO", "true", "True", "TRUE", "false", "False", "FALSE", "on", "On", "ON", "off", "Off", "OFF",
    ".NaN",
];

const START_SINGLE: &[&str] = &[
    " ", "\t", "!", "&", "*", "{", "}", "[", "]", ",", "#", "|", ">", "@", "`", "\"", "- ", ": ",
    ":{", ":,", ":[", ":]", ":}", "%", "? ", "0b", "0o", "0x", ".inf", ".Inf", ".INF", "+.inf",
    "+.Inf", "+.INF", "-.inf", "-.Inf", "-.INF", ".nan", ".Nan", ".NAN",
];

#[derive(Clone, Copy, PartialEq)]
enum Quote {
    Plain,
    MaybeDouble,
    Single,
    Double,
    Multiline,
}

fn printable(c: char) -> bool {
    matches!(c, ' '..='~' | '\t' | '\n' | '\u{85}' | '\u{A0}'..='\u{FFFD}' | '\u{10000}'..)
}

/// The escape letter for chars Ymlr writes as `\x` inside double quotes.
fn escape_letter(c: char) -> Option<char> {
    Some(match c {
        '\u{7}' => 'a',
        '\u{8}' => 'b',
        '\u{1B}' => 'e',
        '\u{C}' => 'f',
        '\r' => 'r',
        '\u{B}' => 'v',
        '\0' => '0',
        '\u{A0}' => '_',
        '\u{85}' => 'N',
        '\u{2028}' => 'L',
        '\u{2029}' => 'P',
        '"' => '"',
        '\\' => '\\',
        _ => return None,
    })
}

fn forces_double(c: char) -> bool {
    !printable(c) || (escape_letter(c).is_some() && c != '"' && c != '\\')
}

/// `Ymlr.Encode`'s `numeric?/1`: `Float.parse(s)` consumes all of `s`,
/// i.e. `[-+]?\d+(\.\d+)?([eE][-+]?\d+)?` whose value does not overflow
/// (Float.parse/1 then fails; an underflow parses, to 0.0).
fn numeric(s: &str) -> bool {
    let b = s.as_bytes();
    let digits = |mut i: usize| {
        let start = i;
        while i < b.len() && b[i].is_ascii_digit() {
            i += 1;
        }
        (i > start).then_some(i)
    };
    let i = usize::from(matches!(b.first(), Some(b'-' | b'+')));
    let Some(mut j) = digits(i) else {
        return false;
    };
    if b.get(j) == Some(&b'.') {
        match digits(j + 1) {
            Some(k) => j = k,
            None => return false,
        }
    }
    if j < b.len() {
        if !matches!(b[j], b'e' | b'E') {
            return false;
        }
        let e = j + 1 + usize::from(matches!(b.get(j + 1), Some(b'-' | b'+')));
        if digits(e) != Some(b.len()) {
            return false;
        }
    }
    s.parse::<f64>().is_ok_and(f64::is_finite)
}

/// Double-quoted, every char Ymlr escapes escaped.
fn double_quoted(out: &mut String, s: &str, escape_breaks: bool) {
    out.push('"');
    for c in s.chars() {
        match (c, escape_letter(c)) {
            ('\n', _) if escape_breaks => out.push_str("\\n"),
            ('\t', _) if escape_breaks => out.push_str("\\t"),
            (_, Some(e)) => {
                out.push('\\');
                out.push(e);
            }
            (c, None) if !printable(c) => {
                let n = c as u32;
                out.push_str(&if n <= 0xFF {
                    format!("\\x{n:02X}")
                } else if n <= 0xFFFF {
                    format!("\\u{n:04X}")
                } else {
                    format!("\\U{n:06X}")
                });
            }
            (c, None) => out.push(c),
        }
    }
    out.push('"');
}

/// Whether every reader gets `s` back from a literal block. A reader takes the
/// block's indent from its first non-empty line, so a space there is lost, and
/// folds a CR into the line break; js-yaml refuses other control chars. Not
/// `|2`: the `yaml` npm package (plugin, web) misreads that when the last line
/// is only spaces.
fn literal_reads_back(s: &str) -> bool {
    !s.trim_start_matches('\n').starts_with(' ')
        && !s
            .bytes()
            .any(|c| c.is_ascii_control() && !matches!(c, b'\n' | b'\t'))
}

/// Whether every reader gets the one-line text `s` back when it is written
/// without quotes. Asked of each text Ymlr's rules leave plain: when in doubt,
/// no. A new doubt belongs here; test/engram/native/frontmatter_round_trip_test.exs
/// finds them.
fn plain_reads_back(s: &str, key: bool) -> bool {
    let b = s.as_bytes();
    // A reader takes a tab for the space in `- x`, `? x`, `a: x` and `a #x`.
    let tab_as_space =
        matches!(b, [b'-' | b'?', b'\t', ..]) || b.windows(2).any(|w| w == b":\t" || w == b"\t#");
    // Only a key can start a line, where these end the document (js-yaml
    // reads any `---` so).
    let marker = key && ["---", "... ", "...\t"].iter().any(|m| s.starts_with(m));
    // yamerl drops a leading byte order mark.
    !(tab_as_space || marker || s.starts_with('\u{FEFF}') || reads_as_number(s))
}

/// Whether YAML's core schema reads `s` as a number: `.5`, `5.`, `1e400`,
/// `-0x1F`, and to yamerl a lone `+`. `numeric` is narrower: only what
/// `Float.parse/1` takes.
fn reads_as_number(s: &str) -> bool {
    let s = s.strip_prefix(['-', '+']).unwrap_or(s);
    if s.is_empty() {
        return true;
    }
    for (prefix, radix) in [("0x", 16), ("0o", 8), ("0b", 2)] {
        if let Some(rest) = s.strip_prefix(prefix) {
            return rest.chars().all(|c| c.is_digit(radix));
        }
    }
    let digits = |s: &str| s.bytes().all(|c| c.is_ascii_digit());
    let (mantissa, exponent) = match s.split_once(['e', 'E']) {
        Some((m, e)) => (m, Some(e.strip_prefix(['-', '+']).unwrap_or(e))),
        None => (s, None),
    };
    let (whole, fraction) = mantissa.split_once('.').unwrap_or((mantissa, ""));
    !(whole.is_empty() && fraction.is_empty())
        && digits(whole)
        && digits(fraction)
        && exponent.is_none_or(|e| !e.is_empty() && digits(e))
}

/// `Ymlr.Encode.encode_binary/2`. `level` None: a map key.
fn string(out: &mut String, s: &str, level: Option<usize>) {
    if s.len() <= 5 && EXACT_SINGLE.contains(&s) {
        out.push('\'');
        out.push_str(s);
        out.push('\'');
        return;
    }
    if s == "\n" {
        out.push_str("\"\\n\"");
        return;
    }
    let special_start = s
        .bytes()
        .next()
        .is_some_and(|c| b" \t!&*{}[],#|>@`\"-:%?0.+".contains(&c));
    let prefix = || START_SINGLE.iter().find(|p| s.starts_with(**p));
    let kind = if let Some(rest) = s.strip_prefix('\'') {
        scan(rest, Quote::Double)
    } else if let Some(p) = special_start.then(prefix).flatten() {
        scan(&s[p.len()..], Quote::Single)
    } else if numeric(s) {
        Quote::Single
    } else {
        scan(s, Quote::Plain)
    };
    let kind = match kind {
        Quote::Plain | Quote::MaybeDouble if !plain_reads_back(s, level.is_none()) => {
            scan(s, Quote::Single)
        }
        kind => kind,
    };
    match (kind, level) {
        (Quote::Plain | Quote::MaybeDouble, _) => out.push_str(s),
        (Quote::Single, _) => {
            out.push('\'');
            out.push_str(s);
            out.push('\'');
        }
        (Quote::Double, _) => double_quoted(out, s, false),
        // A multi-line map key: Ymlr writes it as an escaped string.
        (Quote::Multiline, None) => double_quoted(out, s, true),
        (Quote::Multiline, Some(_)) if !literal_reads_back(s) => double_quoted(out, s, true),
        (Quote::Multiline, Some(level)) => {
            let level = level.max(1);
            out.push_str(if s.ends_with("\n\n") {
                "|+"
            } else if s.ends_with('\n') {
                "|"
            } else {
                "|-"
            });
            for line in s.strip_suffix('\n').unwrap_or(s).split('\n') {
                if line.is_empty() {
                    out.push('\n');
                } else {
                    indent(out, level);
                    out.push_str(line);
                }
            }
        }
    }
}

/// `do_string_encoding_type/2`: scan `s` from state `q`. Bytewise: every
/// char that steers the state is ASCII except the non-printable and
/// escape-letter ones, which only ever force double quotes.
fn scan(s: &str, mut q: Quote) -> Quote {
    let b = s.as_bytes();
    let quoted_by = |q: Quote| match q {
        Quote::Double | Quote::MaybeDouble => Quote::Double,
        _ => Quote::Single,
    };
    let mut i = 0;
    while i < b.len() {
        let c = b[i];
        if c >= 0x80 {
            let ch = s[i..].chars().next().unwrap_or(' ');
            if forces_double(ch) {
                q = Quote::Double;
            }
            i += ch.len_utf8();
            continue;
        }
        match c {
            b'\n' => return Quote::Multiline,
            b'\t' => {}
            0..=0x1F | 0x7F => q = Quote::Double,
            b'\'' => {
                q = if q == Quote::Plain {
                    Quote::MaybeDouble
                } else {
                    Quote::Double
                }
            }
            b' ' if b.get(i + 1) == Some(&b'#') => {
                q = quoted_by(q);
                i += 2;
                continue;
            }
            b':' if b.get(i + 1) == Some(&b' ') => {
                q = quoted_by(q);
                i += 2;
                continue;
            }
            b' ' | b':' if i + 1 == b.len() => return quoted_by(q),
            _ => {}
        }
        if c == b'\t' && i + 1 == b.len() {
            return quoted_by(q);
        }
        i += 1;
    }
    q
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeMap;

    /// One row of `fixtures/frontmatter_canonical.json`: the contract every
    /// writer (backend, plugin, web) is tested against.
    #[derive(serde::Serialize, serde::Deserialize, Debug, PartialEq)]
    struct Case {
        name: String,
        order: Vec<String>,
        values: BTreeMap<String, String>,
        #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
        raws: BTreeMap<String, String>,
        block: String,
    }

    const FIXTURE: &str = "fixtures/frontmatter_canonical.json";

    fn s(v: &[&str]) -> Vec<String> {
        v.iter().map(|x| x.to_string()).collect()
    }

    fn m(v: &[(&str, &str)]) -> BTreeMap<String, String> {
        v.iter()
            .map(|(k, x)| (k.to_string(), x.to_string()))
            .collect()
    }

    /// The inputs. `block` is computed by `emit`, then reviewed in the diff.
    /// A fixture row's inputs: name, order, values, raws.
    type Input = (
        &'static str,
        Vec<String>,
        BTreeMap<String, String>,
        BTreeMap<String, String>,
    );

    fn inputs() -> Vec<Input> {
        let none = BTreeMap::new;
        vec![
            ("empty order", s(&[]), m(&[]), none()),
            (
                "one string",
                s(&["title"]),
                m(&[("title", r#""My note""#)]),
                none(),
            ),
            (
                "duplicated keys keep the first position (bucket A)",
                s(&["tags", "reviewed", "tags", "reviewed"]),
                m(&[("tags", r#"["a","b"]"#), ("reviewed", "true")]),
                none(),
            ),
            (
                "tags are a dash list (bucket B)",
                s(&["tags"]),
                m(&[("tags", r#"["alpha","beta"]"#)]),
                none(),
            ),
            ("empty list", s(&["tags"]), m(&[("tags", "[]")]), none()),
            ("empty map", s(&["m"]), m(&[("m", "{}")]), none()),
            ("null value", s(&["k"]), m(&[("k", "null")]), none()),
            (
                "null and empty in a list",
                s(&["k"]),
                m(&[("k", r#"[null,"",1]"#)]),
                none(),
            ),
            (
                "booleans",
                s(&["a", "b"]),
                m(&[("a", "true"), ("b", "false")]),
                none(),
            ),
            (
                "integers",
                s(&["a", "b", "c"]),
                m(&[
                    ("a", "4"),
                    ("b", "-0"),
                    ("c", "123456789012345678901234567890"),
                ]),
                none(),
            ),
            (
                "floats print as Erlang does",
                s(&["a", "b", "c", "d", "e", "f", "g"]),
                m(&[
                    ("a", "1.5"),
                    ("b", "1.0E2"),
                    ("c", "1e15"),
                    ("d", "0.0001"),
                    ("e", "1e-5"),
                    ("f", "-0.0"),
                    ("g", "9007199254740994.0"),
                ]),
                none(),
            ),
            (
                "strings YAML would misread are quoted",
                s(&["a", "b", "c", "d", "e", "f", "g", "h"]),
                m(&[
                    ("a", r#""yes""#),
                    ("b", r#""2024-01-15""#),
                    ("c", r#""1.5""#),
                    ("d", r#""a: b""#),
                    ("e", r##""#hash""##),
                    ("f", r#""- item""#),
                    ("g", r#""it's""#),
                    ("h", r#""trailing ""#),
                ]),
                none(),
            ),
            (
                "multi-line strings are literal blocks",
                s(&["a", "b", "c"]),
                m(&[
                    ("a", r#""one\ntwo""#),
                    ("b", r#""one\ntwo\n""#),
                    ("c", r#""one\n\ntwo\n\n""#),
                ]),
                none(),
            ),
            (
                "control chars are escaped",
                s(&["a"]),
                m(&[("a", r#""bell\u0007 tab\t""#)]),
                none(),
            ),
            (
                "nested maps sort their keys",
                s(&["nested"]),
                m(&[("nested", r#"{"b":[1,{"c":"d"}],"a":"x"}"#)]),
                none(),
            ),
            (
                "a repeated object key keeps the first value",
                s(&["o"]),
                m(&[("o", r#"{"a":1,"a":2}"#)]),
                none(),
            ),
            (
                "a value that is not JSON is the string itself",
                s(&["a", "b"]),
                m(&[("a", "not json"), ("b", "1e400")]),
                none(),
            ),
            (
                "unicode",
                s(&["名前"]),
                m(&[("名前", r#""日本語 😀""#)]),
                none(),
            ),
            (
                "a multi-line key is double-quoted",
                s(&["a\nb"]),
                m(&[("a\nb", "1")]),
                none(),
            ),
            (
                "a degraded key is copied verbatim, in order",
                s(&["title", "raw", "tags"]),
                m(&[
                    ("title", r#""T""#),
                    ("raw", "\"shadow\""),
                    ("tags", r#"["a"]"#),
                ]),
                m(&[("raw", "raw: [a, b")]),
            ),
            (
                "a carriage return is always escaped",
                s(&["a", "b", "c"]),
                m(&[
                    ("a", r#""a\r\nb""#),
                    ("b", r#""a\rb""#),
                    ("c", r#""line\r\n""#),
                ]),
                none(),
            ),
            (
                "a leading BOM is quoted, other invisible chars are escaped",
                s(&["a", "b", "c", "d"]),
                m(&[
                    ("a", r#""\ufefftitle""#),
                    ("b", r#""nbsp\u00a0x""#),
                    ("c", r#""nel\u0085x""#),
                    ("d", r#""ls\u2028x""#),
                ]),
                none(),
            ),
            (
                "dates, datetimes and times stay plain",
                s(&["a", "b", "c"]),
                m(&[
                    ("a", r#""2024-01-15T10:00:00Z""#),
                    ("b", r#""10:30""#),
                    ("c", r#""2026-09-02T17:00""#),
                ]),
                none(),
            ),
            (
                "keys YAML would misread are quoted",
                s(&["yes", "a: b", "#x", "1.5", "\u{feff}k"]),
                m(&[
                    ("yes", "1"),
                    ("a: b", "1"),
                    ("#x", "1"),
                    ("1.5", "1"),
                    ("\u{feff}k", "1"),
                ]),
                none(),
            ),
            (
                "lists of maps and nested lists",
                s(&["k"]),
                m(&[("k", r#"[{"b":1,"a":[1,2]},[["x"]],{}]"#)]),
                none(),
            ),
            (
                "a key with no value or raw is dropped",
                s(&["title", "missing"]),
                m(&[("title", r#""T""#)]),
                none(),
            ),
            (
                "a multi-line string whose first text line is indented is double-quoted",
                s(&["a", "b", "c", "d", "e", "f"]),
                m(&[
                    ("a", r#""  one\ntwo\n""#),
                    ("b", r#""\n  one\ntwo""#),
                    ("c", r#""  say \"hi\"\n\tback\\slash\n ""#),
                    ("d", r#"["  one\ntwo",{"k":" one\ntwo"}]"#),
                    ("e", r#""one\n  two\n""#),
                    ("f", r#""\tone\ntwo""#),
                ]),
                none(),
            ),
            (
                "text and keys that start with a colon and a flow character are quoted",
                s(&["a", "b", "c", "d", "e", ":,k", ":[k", ":]k", ":}k", ":ok"]),
                m(&[
                    ("a", r#"":,x""#),
                    ("b", r#"":[x""#),
                    ("c", r#"":]it's""#),
                    ("d", r#"[":}x",{":,n":1}]"#),
                    ("e", r#""x:,y""#),
                    (":,k", "1"),
                    (":[k", "1"),
                    (":]k", "1"),
                    (":}k", "1"),
                    (":ok", r#"":ok""#),
                ]),
                none(),
            ),
            (
                "text a reader takes for a number or a word is quoted",
                s(&[
                    "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m",
                ]),
                m(&[
                    ("a", r#"".5""#),
                    ("b", r#""5.""#),
                    ("c", r#""+.5""#),
                    ("d", r#""-1.e3""#),
                    ("e", r#""1e400""#),
                    ("f", r#"".NaN""#),
                    ("g", r#""-.INF""#),
                    ("h", r#""-0x1F""#),
                    ("i", r#""+""#),
                    ("j", r#""1.5.5""#),
                    ("k", r#""v1.0""#),
                    ("l", r#""+1 555 0100""#),
                    ("m", r#""1,5""#),
                ]),
                none(),
            ),
            (
                "a tab that would act as a space is quoted",
                s(&["a", "b", "c", "d", "e", "f", "g"]),
                m(&[
                    ("a", r#""-\tx""#),
                    ("b", r#""?\tx""#),
                    ("c", r#"":\tx""#),
                    ("d", r#""a:\tx""#),
                    ("e", r#""a\t#x""#),
                    ("f", r#""it's\t#x""#),
                    ("g", r#""a\tb""#),
                ]),
                none(),
            ),
            (
                "a key that would end the document is quoted",
                s(&["--- x", "... x", "---\tx", "...\tx", "---", "...x", "a"]),
                m(&[
                    ("--- x", "1"),
                    ("... x", "1"),
                    ("---\tx", "1"),
                    ("...\tx", "1"),
                    ("---", "1"),
                    ("...x", "1"),
                    ("a", r#""--- x""#),
                ]),
                none(),
            ),
            (
                "half an emoji becomes U+FFFD",
                s(&["a", "b"]),
                m(&[("a", r#""a\ud83d b""#), ("b", r#"["\ude00\ud83d\ude00"]"#)]),
                none(),
            ),
            (
                "control chars in multi-line text are escaped",
                s(&["a", "b", "c", "d"]),
                m(&[
                    ("a", r#""\r\n  a\nb""#),
                    ("b", r#""a\rb\n""#),
                    ("c", r#""a\u0007\nb""#),
                    ("d", r#""a\u00a0b\nc""#),
                ]),
                none(),
            ),
        ]
    }

    fn run(
        order: &[String],
        values: &BTreeMap<String, String>,
        raws: &BTreeMap<String, String>,
    ) -> String {
        let order: Vec<&str> = order.iter().map(String::as_str).collect();
        emit(
            &order,
            |k| values.get(k).map(String::as_str),
            |k| raws.get(k).map(String::as_str),
        )
    }

    fn generated() -> Vec<Case> {
        inputs()
            .into_iter()
            .map(|(name, order, values, raws)| {
                let block = run(&order, &values, &raws);
                Case {
                    name: name.to_string(),
                    order,
                    values,
                    raws,
                    block,
                }
            })
            .collect()
    }

    /// The fixture is generated from this module: `ENGRAM_REGEN_FIXTURES=1
    /// cargo test -p engram_core frontmatter_emit` rewrites it; otherwise the
    /// committed file must equal what the code emits today.
    #[test]
    fn the_canonical_fixture_is_current() {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(FIXTURE);
        let want = serde_json::to_string_pretty(&generated()).unwrap() + "\n";
        if std::env::var_os("ENGRAM_REGEN_FIXTURES").is_some() {
            std::fs::write(&path, &want).unwrap();
        }
        let have = std::fs::read_to_string(&path).unwrap_or_default();
        assert!(
            have == want,
            "{FIXTURE} is stale: rerun with ENGRAM_REGEN_FIXTURES=1 and review the diff"
        );
    }

    #[test]
    fn the_known_bytes() {
        let block = |order: &[&str], vals: &[(&str, &str)]| {
            let vals = m(vals);
            run(&s(order), &vals, &BTreeMap::new())
        };
        assert_eq!(
            block(
                &["tags", "reviewed", "tags", "reviewed"],
                &[("tags", r#"["a","b"]"#), ("reviewed", "true")]
            ),
            "tags:\n  - a\n  - b\nreviewed: true\n"
        );
        assert_eq!(block(&["k"], &[("k", "null")]), "k:\n");
        assert_eq!(
            block(&["k"], &[("k", r#"[null,"",1]"#)]),
            "k:\n  -\n  - \"\"\n  - 1\n"
        );
        assert_eq!(
            block(&["a\nb'c\""], &[("a\nb'c\"", "1")]),
            "\"a\\nb'c\\\"\": 1\n"
        );
        assert_eq!(block(&["a\tb\n"], &[("a\tb\n", "1")]), "\"a\\tb\\n\": 1\n");
        assert_eq!(block(&[""], &[("", "1")]), "'': 1\n");
        assert_eq!(block(&["k"], &[("k", r#""1e400""#)]), "k: '1e400'\n");
        assert_eq!(block(&["k"], &[("k", r#""1e-400""#)]), "k: '1e-400'\n");
        assert_eq!(block(&["k"], &[("k", r#""+1""#)]), "k: '+1'\n");
        assert_eq!(block(&[], &[]), "");
    }

    #[test]
    fn floats_match_erlang_short() {
        for (f, want) in [
            (1.0, "1.0"),
            (0.1, "0.1"),
            (100.0, "100.0"),
            (1000.0, "1.0e3"),
            (1250.0, "1250.0"),
            (12500.0, "1.25e4"),
            (1.0e15, "1.0e15"),
            (123456789.0, "123456789.0"),
            (0.0001, "0.0001"),
            (1.0e-5, "1.0e-5"),
            (0.0015, "0.0015"),
            (1.25e-4, "1.25e-4"),
            (0.0012345678901234567, "0.0012345678901234567"),
            (1.2345678901234567e-4, "1.2345678901234567e-4"),
            (1234567890123456.8, "1234567890123456.8"),
            (1.2345678901234566e16, "1.2345678901234566e16"),
            (9007199254740994.0, "9.007199254740994e15"),
            (9007199254740992.0, "9.007199254740992e15"),
            (4503599627370497.0, "4503599627370497.0"),
            (1234567890123456.0, "1234567890123456.0"),
            (-2.5, "-2.5"),
            (-0.0, "-0.0"),
            (5.0e-324, "5.0e-324"),
            (0.15000000000000002, "0.15000000000000002"),
            // Exact ties in the last digit go to the even digit (Ryu).
            (9180420797851.062, "9180420797851.062"),
            (1556488930236186.2, "1556488930236186.2"),
            (18348503283656.312, "18348503283656.312"),
        ] {
            assert_eq!(erlang_float(f), want, "{f:e}");
        }
    }

    #[test]
    fn decode_is_jason() {
        assert_eq!(decode(" 1 "), Some(Json::Int("1".into())));
        assert_eq!(decode("-0"), Some(Json::Int("0".into())));
        assert_eq!(decode("01"), None);
        assert_eq!(decode("1e400"), None);
        assert_eq!(decode("1e-400"), Some(Json::Float(0.0)));
        // Half an emoji, which a JS string can hold and a note cannot.
        let half = |s: &str| assert_eq!(decode(s), Some(Json::Str("a\u{FFFD}b".into())), "{s}");
        half(r#""a\ud83db""#);
        half(r#""a\ude00b""#);
        assert_eq!(
            decode(r#""\ud83d\ud83d\ude00\ud83d\n""#),
            Some(Json::Str("\u{FFFD}😀\u{FFFD}\n".into()))
        );
        assert_eq!(decode(r#""\ud83d\uZZZZ""#), None);
        assert_eq!(decode(r#""\ud83d\ude00""#), Some(Json::Str("😀".into())));
        assert_eq!(decode("[1,2"), None);
        assert_eq!(decode("\"a\u{1}\""), None);
        assert_eq!(
            decode(r#"{"a":1,"a":2}"#),
            Some(Json::Object(vec![("a".into(), Json::Int("1".into()))]))
        );
        let deep = "[".repeat(MAX_DEPTH + 2) + &"]".repeat(MAX_DEPTH + 2);
        assert_eq!(decode(&deep), None, "past MAX_DEPTH is not JSON");
    }

    #[test]
    fn unique_keys_keeps_first_positions() {
        assert_eq!(unique_keys(&["b", "a", "b", "c", "a"]), ["b", "a", "c"]);
    }
}

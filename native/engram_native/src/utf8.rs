//! `Engram.Notes.Helpers.scrub_utf8/1` in Rust: invalid UTF-8 becomes
//! U+FFFD, one per invalid BYTE, not one per maximal subpart as
//! `String::from_utf8_lossy` does. The output is stored and hashed
//! (`content_hash`), so the rule is the Elixir one, pinned by the property
//! test in `test/engram/native/utf8_scrub_test.exs`.

use std::borrow::Cow;

/// The scrubbed text, borrowed when `b` is already valid, and how many
/// bytes were replaced. Linear: each invalid byte resumes validation after
/// it, without moving the rest.
pub fn scrub(b: &[u8]) -> (Cow<'_, str>, usize) {
    let mut err = match std::str::from_utf8(b) {
        Ok(s) => return (Cow::Borrowed(s), 0),
        Err(e) => e,
    };
    let mut out = String::with_capacity(b.len() + 2);
    let mut at = 0;
    let mut bad = 0;
    loop {
        let ok = at + err.valid_up_to();
        // Valid by `valid_up_to`.
        out.push_str(std::str::from_utf8(&b[at..ok]).unwrap());
        out.push('\u{FFFD}');
        bad += 1;
        at = ok + 1;
        match std::str::from_utf8(&b[at..]) {
            Ok(s) => {
                out.push_str(s);
                return (Cow::Owned(out), bad);
            }
            Err(e) => err = e,
        }
    }
}

/// `scrub` of an owned buffer: no copy when it is valid.
pub fn scrub_owned(b: Vec<u8>) -> (String, bool) {
    match String::from_utf8(b) {
        Ok(s) => (s, false),
        Err(e) => (scrub(e.as_bytes()).0.into_owned(), true),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn valid_text_is_borrowed() {
        assert!(matches!(
            scrub("héllo".as_bytes()),
            (Cow::Borrowed("héllo"), 0)
        ));
    }

    #[test]
    fn one_replacement_per_invalid_byte() {
        // E2 82 is a truncated 3-byte sequence: two bytes, two U+FFFD
        // (from_utf8_lossy would give one).
        let (s, n) = scrub(b"a\xE2\x82b\xFF");
        assert_eq!(s, "a\u{FFFD}\u{FFFD}b\u{FFFD}");
        assert_eq!(n, 3);
    }

    #[test]
    fn surrogates_and_overlongs_are_invalid_bytes() {
        assert_eq!(scrub(b"\xED\xA0\x80").0, "\u{FFFD}\u{FFFD}\u{FFFD}");
        assert_eq!(scrub(b"\xC0\x80").0, "\u{FFFD}\u{FFFD}");
    }

    #[test]
    fn linear_in_the_invalid_byte_count() {
        let bad = vec![0xFFu8; 4_000_000];
        let t = std::time::Instant::now();
        assert_eq!(scrub(&bad).1, 4_000_000);
        assert!(t.elapsed().as_secs() < 2, "{:?}", t.elapsed());
    }
}

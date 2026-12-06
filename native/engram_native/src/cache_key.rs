//! The vector cache's input digest (`Engram.Indexing.VectorCache.digest/2`):
//! SHA-256 of a prefix (`"v1|model|dims|dtype|input_type|"`) and the text
//! in NFC with every `\p{Cf}` code point removed. The digest is the cache
//! key's input, so its bytes must equal the Elixir code's exactly: one
//! drifted byte is a cache miss, and a miss is a paid re-embed.
//!
//! Exactness against OTP comes from two pinned tables, not from this
//! crate's own Unicode version (`otp_unicode.rs`, generated from the OTP
//! the release runs):
//!
//! - `\p{Cf}` is OTP's PCRE table (PCRE2 10.47 in OTP 29, Unicode 16.0,
//!   older than OTP's own 17.0), not `char::is_format` or the `regex`
//!   crate's.
//! - NFC is never computed here. OTP's NFC composes per grapheme cluster
//!   and does not follow the standard inside clusters that join marks: the
//!   golden set found drift on `a` CGJ U+0301, Bengali U+09C7 U+09BE, and
//!   even the already-NFC U+09CB U+09CB and Telugu U+0C48 U+0C48. So Rust
//!   answers only for text the quick check calls NFC made of `inert` code
//!   points, where neither side has anything to change. Everything else
//!   (NFD text, combining marks, precomposed marks, Hangul syllables, code
//!   points OTP does not assign; the crate and OTP 29 both have Unicode 17.0)
//!   gets `None`, and the caller computes it in Elixir.
//!
//! Not valid UTF-8 has no NFC form and is hashed as given, as in Elixir.

use std::borrow::Cow;

use sha2::{Digest, Sha256};
use unicode_normalization::char::{
    canonical_combining_class, decompose_canonical, is_combining_mark,
};
use unicode_normalization::{is_nfc_quick, IsNormalized};

use crate::otp_unicode::{OTP_ASSIGNED, OTP_CF};

fn in_table(table: &[(u32, u32)], c: char) -> bool {
    let c = c as u32;
    table
        .binary_search_by(|&(lo, hi)| {
            if hi < c {
                std::cmp::Ordering::Less
            } else if lo > c {
                std::cmp::Ordering::Greater
            } else {
                std::cmp::Ordering::Equal
            }
        })
        .is_ok()
}

/// Grapheme_Cluster_Break=Prepend (Unicode 17.0, OTP 29's version): a
/// Prepend code point joins the NEXT character's cluster, so `U+0600 ü` is
/// one cluster, and OTP's per-cluster NFC drifts on it (golden set).
static PREPEND: &[(u32, u32)] = &[
    (0x0600, 0x0605),
    (0x06DD, 0x06DD),
    (0x070F, 0x070F),
    (0x0890, 0x0891),
    (0x08E2, 0x08E2),
    (0x0D4E, 0x0D4E),
    (0x110BD, 0x110BD),
    (0x110CD, 0x110CD),
    (0x111C2, 0x111C3),
    (0x113D1, 0x113D1),
    (0x1193F, 0x1193F),
    (0x11941, 0x11941),
    (0x11A84, 0x11A89),
    (0x11D46, 0x11D46),
    (0x11F02, 0x11F02),
];

/// A code point OTP's NFC leaves as it is in text the quick check calls
/// NFC: assigned in OTP's tables, a starter (ccc 0) that is not a mark, and
/// with no canonical decomposition or a starter-then-marks one (`é` is `e`
/// U+0301). OTP composes per grapheme cluster, and its output drifts from
/// the standard's inside clusters that join marks: Bengali U+09CB U+09CB,
/// Telugu U+0C48 U+0C48, `a` CGJ U+0301 (found by the golden set). A
/// non-mark starts its own cluster, so a precomposed letter is safe; a
/// precomposed mark (U+09CB) or a two-starter composite (a Hangul
/// syllable) is not, and its text goes to Elixir.
fn inert(c: char) -> bool {
    if c.is_ascii() {
        return true;
    }
    if !in_table(OTP_ASSIGNED, c)
        || canonical_combining_class(c) != 0
        || is_combining_mark(c)
        || in_table(PREPEND, c)
    {
        return false;
    }
    let mut first = true;
    let mut ok = true;
    decompose_canonical(c, |d| {
        let ccc = canonical_combining_class(d);
        ok &= if first { ccc == 0 } else { ccc != 0 };
        first = false;
    });
    ok
}

/// `VectorCache.normalize/1`, or `None` when the text is not NFC by the
/// quick check or holds a code point that is not `inert` (computed in
/// Elixir instead). Borrowed unless a `\p{Cf}` code point goes.
pub fn normalize(text: &[u8]) -> Option<Cow<'_, [u8]>> {
    let s = match std::str::from_utf8(text) {
        Ok(s) => s,
        Err(_) => return Some(Cow::Borrowed(text)),
    };

    // ASCII is assigned, NFC, and holds no `\p{Cf}`.
    if s.is_ascii() {
        return Some(Cow::Borrowed(text));
    }

    if !s.chars().all(inert) || is_nfc_quick(s.chars()) != IsNormalized::Yes {
        return None;
    }

    let cf = |c: char| !c.is_ascii() && in_table(OTP_CF, c);

    Some(if s.chars().any(cf) {
        Cow::Owned(
            s.chars()
                .filter(|&c| !cf(c))
                .collect::<String>()
                .into_bytes(),
        )
    } else {
        Cow::Borrowed(text)
    })
}

/// SHA-256 of `prefix <> normalize(text)` for each prefix, in order, or
/// `None` (see `normalize`). Normalizes once whatever the prefix count.
pub fn digests(text: &[u8], prefixes: &[&[u8]]) -> Option<Vec<[u8; 32]>> {
    let normalized = normalize(text)?;

    Some(
        prefixes
            .iter()
            .map(|prefix| {
                let mut h = Sha256::new();
                h.update(prefix);
                h.update(&normalized);
                let mut out = [0u8; 32];
                out.copy_from_slice(&h.finalize());
                out
            })
            .collect(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn norm(s: &str) -> Option<String> {
        normalize(s.as_bytes()).map(|b| String::from_utf8(b.into_owned()).unwrap())
    }

    #[test]
    fn ascii_and_nfc_text_borrow() {
        assert!(matches!(normalize(b"plain"), Some(Cow::Borrowed(_))));
        assert!(matches!(
            normalize("\u{65E5}\u{672C} \u{1F642}".as_bytes()),
            Some(Cow::Borrowed(_))
        ));
        // A precomposed letter is NFC already.
        assert!(matches!(
            normalize("caf\u{E9} \u{439}".as_bytes()),
            Some(Cow::Borrowed(_))
        ));
    }

    #[test]
    fn text_nfc_would_change_falls_back() {
        // NFD, and marks OTP's per-cluster NFC composes differently.
        assert_eq!(norm("cafe\u{301}"), None);
        assert_eq!(norm("a\u{34F}\u{301}"), None);
        assert_eq!(norm("x\u{9C7}\u{9BE}y"), None);
        assert_eq!(norm("\u{1100}\u{1161}"), None);
        // NFC already, but two-starter composites OTP recomposes its own way.
        assert_eq!(norm("\u{9CB}\u{9CB}"), None);
        assert_eq!(norm("\u{AC00}"), None);
        assert_eq!(norm("\u{C48}\u{C48}"), None);
        // Marks: their order is the quick check's, left to OTP.
        assert_eq!(norm("\u{5D0}\u{5B8}"), None);
    }

    #[test]
    fn format_chars_go() {
        assert_eq!(norm("pass\u{200B}word\u{AD}").as_deref(), Some("password"));
        // ZWJ is Cf: an emoji sequence loses it, as in Elixir.
        assert_eq!(
            norm("\u{1F468}\u{200D}\u{1F469}").as_deref(),
            Some("\u{1F468}\u{1F469}")
        );
    }

    #[test]
    fn an_egyptian_format_control_goes() {
        // U+13430 is Cf since Unicode 12. OTP 27's PCRE 8.45 did not match
        // it; OTP 29's PCRE2 (Unicode 16.0) does, so Elixir strips it too.
        assert_eq!(norm("a\u{13430}b").as_deref(), Some("ab"));
    }

    #[test]
    fn a_prepend_cf_char_falls_back() {
        // U+0890 is Cf and Prepend: OTP's
        // per-cluster NFC joins it to the next character, so Elixir answers.
        assert_eq!(norm("a\u{890}b"), None);
    }

    #[test]
    fn a_code_point_otp_does_not_assign_falls_back() {
        // U+1FAFF is unassigned in Unicode 17.0 (OTP 29's version).
        assert_eq!(norm("x \u{1FAFF}"), None);
        assert_eq!(norm("\u{E0080}"), None);
        // U+1FAE9 (Unicode 16) is assigned in OTP 29: answered here.
        assert_eq!(norm("x \u{1FAE9}").as_deref(), Some("x \u{1FAE9}"));
    }

    #[test]
    fn invalid_utf8_is_hashed_as_given() {
        let bad = b"bad \xFF\xC3 bytes";
        assert_eq!(normalize(bad).as_deref(), Some(&bad[..]));
    }

    #[test]
    fn one_digest_per_prefix() {
        let d = digests(b"abc", &[b"p1|", b"p2|"]).unwrap();
        assert_eq!(d.len(), 2);
        assert_eq!(&d[0][..], &Sha256::digest(b"p1|abc")[..]);
        assert_eq!(&d[1][..], &Sha256::digest(b"p2|abc")[..]);
    }
}

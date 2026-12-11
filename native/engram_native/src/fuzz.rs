//! Documents for the segmented-parse fuzz (`links` and `outline` tests),
//! built from a list of pieces: the markup that spans lines or segments.
//!
//! The checks cut at every safe line (segment = 1), so a document needs only
//! a few pieces to put a construct on each side of a cut. What finds bugs is
//! which pieces meet, not volume: every document of one or two pieces is
//! checked, then `ENGRAM_FUZZ_CASES` random ones of 3 to 40 pieces from
//! `ENGRAM_FUZZ_SEED`. A failure is shrunk to the fewest pieces that still
//! fail and reported with its seed and case, so it reproduces.

use std::panic::{catch_unwind, AssertUnwindSafe};

/// Runs `check(doc, case)`, which panics on a mismatch, over the documents
/// above. `case` numbers the documents, for checks that rotate a setting.
pub fn run(pieces: &[&str], default_cases: u64, check: impl Fn(&str, u64)) {
    let env = |k: &str| std::env::var(k).ok().and_then(|v| v.parse::<u64>().ok());
    let cases = env("ENGRAM_FUZZ_CASES").unwrap_or(default_cases);
    let seed_in = env("ENGRAM_FUZZ_SEED");
    let mut seed = seed_in.map_or(0x9E37_79B9_7F4A_7C15, |s| {
        s.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1
    });
    let mut next = move || {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        seed
    };
    let p = pieces.len();
    let pairs = (0..p)
        .map(|a| vec![a])
        .chain((0..p * p).map(|i| vec![i / p, i % p]));
    let random = (0..cases).map(|_| {
        let n = 3 + (next() % 38) as usize;
        (0..n).map(|_| (next() % p as u64) as usize).collect()
    });
    for (case, doc) in pairs.chain(random).enumerate() {
        let case = case as u64;
        let text = |d: &[usize]| d.iter().map(|&i| pieces[i]).collect::<String>();
        if catch_unwind(AssertUnwindSafe(|| check(&text(&doc), case))).is_ok() {
            continue;
        }
        // Shrink quietly: drop any piece the failure does not need.
        let hook = std::panic::take_hook();
        std::panic::set_hook(Box::new(|_| {}));
        let mut small = doc.clone();
        let mut i = 0;
        while i < small.len() {
            let mut fewer = small.clone();
            fewer.remove(i);
            if catch_unwind(AssertUnwindSafe(|| check(&text(&fewer), case))).is_err() {
                small = fewer;
            } else {
                i += 1;
            }
        }
        std::panic::set_hook(hook);
        eprintln!(
            "segmented fuzz failed: ENGRAM_FUZZ_SEED={seed_in:?} case {case}, {:?} shrunk to {:?}",
            text(&doc),
            text(&small)
        );
        check(&text(&small), case);
        unreachable!("the shrunk document passed on a rerun");
    }
}

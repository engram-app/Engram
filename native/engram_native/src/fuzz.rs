//! Documents for the segmented-parse fuzz (`links` and `outline` tests),
//! built from a list of pieces: the markup that spans lines or segments.
//!
//! The checks cut at every safe line (segment = 1), so a document needs only
//! a few pieces to put a construct on each side of a cut. What finds bugs is
//! which pieces meet, not volume: every document of one or two pieces is
//! checked, then `ENGRAM_FUZZ_CASES` random ones of 3 to 40 pieces from
//! `ENGRAM_FUZZ_SEED`. A failure is shrunk to the fewest pieces that still
//! fail and reported with its seed and case, so it reproduces.

use std::cell::Cell;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::Once;

/// Runs `check(doc, case)`, which panics on a mismatch, over the documents
/// above. `case` numbers the documents, for checks that rotate a setting.
/// The env prefix that reruns a failure: the same seed and case count.
pub(crate) fn repro(seed: Option<u64>, cases: u64) -> String {
    let seed = seed.map_or(String::new(), |s| format!("ENGRAM_FUZZ_SEED={s} "));
    format!("{seed}ENGRAM_FUZZ_CASES={cases}")
}

thread_local! {
    static QUIET: Cell<bool> = const { Cell::new(false) };
}

/// Runs `f` with this thread's panic messages muted. The hook is
/// process-wide and tests run in parallel, so swapping it out would mute
/// every other test's failure too, and two swaps at once could restore the
/// muted hook for the rest of the run.
fn quietly<R>(f: impl FnOnce() -> R) -> R {
    static WRAP: Once = Once::new();
    WRAP.call_once(|| {
        let inner = std::panic::take_hook();
        std::panic::set_hook(Box::new(move |info| {
            if !QUIET.with(Cell::get) {
                inner(info)
            }
        }));
    });
    QUIET.with(|q| q.set(true));
    let out = f();
    QUIET.with(|q| q.set(false));
    out
}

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
        let small = quietly(|| {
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
            small
        });
        eprintln!(
            "segmented fuzz failed ({}): case {case}, {:?} shrunk to {:?}",
            repro(seed_in, cases),
            text(&doc),
            text(&small)
        );
        check(&text(&small), case);
        unreachable!("the shrunk document passed on a rerun");
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicBool, Ordering::SeqCst};
    use std::sync::mpsc;

    // Tests run in parallel and the panic hook is process-wide: while one
    // fuzz failure shrinks, another test's failure must still print.
    #[test]
    fn shrinking_keeps_other_threads_panics_visible() {
        static SEEN: AtomicBool = AtomicBool::new(false);
        let prev = std::panic::take_hook();
        std::panic::set_hook(Box::new(move |info| {
            if info.payload().downcast_ref::<&str>() == Some(&"other thread") {
                SEEN.store(true, SeqCst);
            }
            prev(info);
        }));
        let (shrinking, wait_shrink) = mpsc::channel();
        let (other_done, wait_other) = mpsc::channel::<()>();
        let fuzz = std::thread::spawn(move || {
            // "a" fails; the shrink then tries "", with this thread muted.
            let _ = std::panic::catch_unwind(|| {
                super::run(&["a"], 0, |doc, _| {
                    if doc.is_empty() {
                        shrinking.send(()).unwrap();
                        wait_other.recv().unwrap();
                    }
                    assert!(doc.is_empty(), "expected");
                })
            });
        });
        wait_shrink.recv().unwrap();
        let _ = std::thread::spawn(|| std::panic::panic_any("other thread")).join();
        other_done.send(()).unwrap();
        fuzz.join().unwrap();
        assert!(SEEN.load(SeqCst), "a panic on another thread was muted");
    }

    #[test]
    fn the_failure_line_reruns_as_a_shell_prefix() {
        assert_eq!(
            super::repro(Some(48911342282), 1_000_000),
            "ENGRAM_FUZZ_SEED=48911342282 ENGRAM_FUZZ_CASES=1000000"
        );
        assert_eq!(super::repro(None, 20_000), "ENGRAM_FUZZ_CASES=20000");
    }
}

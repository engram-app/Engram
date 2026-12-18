//! Per-note language detection for the keyword stemmer
//! (`Engram.KeywordIndex.LangDetect`): which Snowball stemmer a Latin-script
//! text gets, or none.
//!
//! Replaced the hex `lingua` 0.3.6 NIF, which built a detector over every
//! Latin-script language (~50) for each call and classified 2,000 graphemes.
//! Now (same lingua-rs 1.7.2 and models 1.2.0, same candidates, low accuracy
//! mode):
//! - one detector, built on first use and shared by every scheduler thread;
//! - it reads the first `SAMPLE_CHARS` characters.
//!
//! The candidates stay every Latin-script language, not just the ones with a
//! stemmer (`LANGS`): with only those 24, short or foreign text (`café`,
//! `foo_bar(baz)`) cleared `FLOOR` for a wrong stemmer, 183 of the 907 golden
//! texts, and no floor or letter-count gate separated them from real
//! detections. A language without a stemmer gets raw tokens.
//!
//! Memory: lingua keeps n-gram models in process-global maps, loaded per
//! language on first use. Low accuracy mode loads trigram models only (~55 MB
//! for the 49 Latin-script languages); full accuracy loaded ~945 MB and
//! OOM-looped the 1 GB prod task (#891/#892). Never drop
//! `with_low_accuracy_mode` without resizing the task. Only Latin-script
//! models are compiled in (Cargo.toml features).
//!
//! kwsearch index vnext (gen 2 on) makes its own decision from the same
//! detection (`vnext`), never seen by gen 1 or the sparse store: a text
//! with no stemmer gets Indonesian's when lingua's top answer is Malay at
//! `MALAY_AS_ID_FLOOR` or more, else `tokenizer::SCRIPT_ONLY` (Cyrillic,
//! Greek and Arabic tokens stemmed by script, the stems a query's get).
//! Script, not more models: no memory, and a query is too short to tell
//! Russian from Serbian or Ukrainian. Measured on MIRACL id (dev queries
//! and 3,000 passages): Malay is the top answer for 31% of queries and 20%
//! of passages, which had no stemmer, and a lower `FLOOR` adds under 1%.

use lingua::Language::{self, *};
use lingua::{LanguageDetector, LanguageDetectorBuilder};
use std::sync::LazyLock;

/// lingua language -> Snowball stemmer code (`stem_languages/0`). Both
/// Norwegian written forms stem as `no`.
pub const LANGS: [(Language, &str); 24] = [
    (English, "en"),
    (German, "de"),
    (French, "fr"),
    (Spanish, "es"),
    (Italian, "it"),
    (Portuguese, "pt"),
    (Dutch, "nl"),
    (Danish, "da"),
    (Finnish, "fi"),
    (Hungarian, "hu"),
    (Romanian, "ro"),
    (Swedish, "sv"),
    (Turkish, "tr"),
    (Catalan, "ca"),
    (Czech, "cs"),
    (Esperanto, "eo"),
    (Estonian, "et"),
    (Indonesian, "id"),
    (Irish, "ga"),
    (Lithuanian, "lt"),
    (Polish, "pl"),
    (Basque, "eu"),
    (Bokmal, "no"),
    (Nynorsk, "no"),
];

/// Below this top confidence the text is indexed as raw tokens.
pub const FLOOR: f64 = 0.40;

/// Gen 2 only: lingua's Malay at or above this confidence takes the
/// Indonesian stemmer (one written standard apart; Malay has no Snowball
/// stemmer). Higher than `FLOOR`: on the golden set, English code
/// (`# A Radix menu item...`, 0.49) and junk (`gegangen tewali a`, 0.43)
/// top as Malay under it, real Malay sentences at 0.71 and 0.99.
pub const MALAY_AS_ID_FLOOR: f64 = 0.60;

/// Characters classified. Cost is linear in the sample (lingua scores each
/// trigram against every candidate), and agreement with the 2,000-grapheme
/// detector it replaced is in lang_detect_sample_agreement below.
pub const SAMPLE_CHARS: usize = 500;

/// `LanguageDetector` is `Sync` (sets, maps and `&'static` model maps;
/// lingua documents one instance as safe across threads).
static DETECTOR: LazyLock<LanguageDetector> = LazyLock::new(|| {
    LanguageDetectorBuilder::from_all_languages_with_latin_script()
        .with_low_accuracy_mode()
        .build()
});

/// The first `n` characters of the valid UTF-8 prefix of `bytes`, read no
/// further than it needs (a note can be megabytes).
pub fn sample(bytes: &[u8], n: usize) -> &str {
    let head = &bytes[..bytes.len().min(n * 4)];
    let text = match std::str::from_utf8(head) {
        Ok(t) => t,
        // A cut mid-character (or bad bytes): keep what decodes.
        Err(e) => std::str::from_utf8(&head[..e.valid_up_to()]).unwrap_or(""),
    };
    match text.char_indices().nth(n) {
        Some((i, _)) => &text[..i],
        None => text,
    }
}

/// lingua's top `(language, confidence)` for the first `n` characters.
/// Text with no Latin-script letter is not classified (CJK and other
/// scripts are routed elsewhere): None.
fn top(bytes: &[u8], n: usize) -> Option<(Language, f64)> {
    let text = sample(bytes, n);
    if !re!(r"\p{Latin}").is_match(text) {
        return None;
    }
    DETECTOR
        .compute_language_confidence_values(text)
        .first()
        .copied()
}

/// `(stemmer code or None, top confidence)`: gen 1's and the sparse
/// store's decision. None under `FLOOR`, for a language with no stemmer,
/// and for text with no Latin letter (`(None, 0.0)`).
fn stemmer(top: Option<(Language, f64)>) -> (Option<&'static str>, f64) {
    match top {
        Some((language, confidence)) if confidence >= FLOOR => (code(language), confidence),
        Some((_, confidence)) => (None, confidence),
        None => (None, 0.0),
    }
}

/// Gen 2's stemmer code (see the module doc): gen 1's when it has one,
/// else `id` for confident Malay, else `tokenizer::SCRIPT_ONLY`. Never None.
fn vnext(top: Option<(Language, f64)>) -> &'static str {
    match (stemmer(top).0, top) {
        (Some(code), _) => code,
        (None, Some((Malay, c))) if c >= MALAY_AS_ID_FLOOR => "id",
        _ => crate::tokenizer::SCRIPT_ONLY,
    }
}

/// Gen 1's decision alone over the first `n` characters (tests and the
/// sample-size study; the NIF calls `detect_gens`).
#[cfg(test)]
pub fn detect_sample(bytes: &[u8], n: usize) -> (Option<&'static str>, f64) {
    stemmer(top(bytes, n))
}

#[cfg(test)]
pub fn detect(bytes: &[u8]) -> (Option<&'static str>, f64) {
    detect_sample(bytes, SAMPLE_CHARS)
}

/// `(stemmer code or None, top confidence)`, gen 1's and the sparse
/// store's, and gen 2's code (`vnext`), from one classification of the
/// first `SAMPLE_CHARS` characters.
pub fn detect_gens(bytes: &[u8]) -> ((Option<&'static str>, f64), &'static str) {
    let top = top(bytes, SAMPLE_CHARS);
    (stemmer(top), vnext(top))
}

fn code(language: Language) -> Option<&'static str> {
    LANGS.iter().find(|(l, _)| *l == language).map(|(_, c)| *c)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn assert_sync<T: Sync + Send>() {}

    #[test]
    fn the_candidates_are_every_latin_script_language() {
        assert_eq!(Language::all_with_latin_script().len(), 49);
    }

    #[test]
    fn the_shared_detector_is_sync() {
        assert_sync::<LanguageDetector>();
    }

    #[test]
    fn detects_and_maps_to_a_stemmer() {
        assert_eq!(
            detect(b"die Bereitstellung wurde heute getestet").0,
            Some("de")
        );
        assert_eq!(
            detect(b"the deployment process was tested today").0,
            Some("en")
        );
        assert_eq!(
            detect(b"utrullinga vart testa i dag og ingenting gjekk i stykke").0,
            Some("no")
        );
    }

    #[test]
    fn non_latin_and_no_words_are_not_classified() {
        assert_eq!(detect("東京都".as_bytes()), (None, 0.0));
        assert_eq!(detect(b"123 ...").0, None);
        assert_eq!(detect(b"").0, None);
    }

    // "Warm" means warm on THIS thread for THIS text: the lazy-DFA caches of
    // the per-thread `\p{Latin}` clone (`re!`) and of lingua's static
    // regexes grow the first time a thread sees a text shape. After a short
    // warm-up text the first 1 MB call peaked at 389-399 KB, then 8.5 KB
    // every call; a thread that never ran detect peaked at 73 KB. The Elixir
    // version could not pick its dirty scheduler thread or test order, so
    // it failed at random (#2818). min of 3: other tests in this binary use
    // lingua's shared regex pools at the same time, and a busy pool hands
    // this thread a fresh cache.
    #[test]
    fn a_warm_calls_peak_is_bounded_by_the_sample_not_the_input() {
        use crate::memory::measured;
        let big = "the quick brown fox jumps over the lazy dog ".repeat(23_000);
        let head = sample(big.as_bytes(), SAMPLE_CHARS).to_owned();
        let peak = |text: &str| {
            detect(text.as_bytes());
            (0..3)
                .map(|_| measured(|| detect(text.as_bytes())).1)
                .min()
                .unwrap()
        };
        let (big_peak, head_peak) = (peak(&big), peak(&head));
        assert_eq!(big_peak, head_peak, "1 MB input vs its sample");
        assert!(big_peak <= 100_000, "{big_peak} for {} B", big.len());
    }

    #[test]
    fn gen_2_adds_confident_malay_as_id_and_script_stems_and_keeps_gen_1() {
        use crate::tokenizer::SCRIPT_ONLY;
        // Malay: no stemmer in gen 1; Indonesian's in gen 2 when confident.
        let malay = b"pelaksanaan telah diuji hari ini dan tiada apa yang rosak";
        // Codes only: the confidence moves in its last bit between calls.
        let codes = |t: &[u8]| (detect_gens(t).0 .0, detect_gens(t).1);
        assert_eq!(detect(malay).0, None);
        assert_eq!(codes(malay), (None, "id"));
        // Under MALAY_AS_ID_FLOOR (0.49 Malay): script-only, as raw.
        let code = b"# A Radix menu item that opens an inline editor needs `modal";
        assert_eq!(codes(code), (None, SCRIPT_ONLY));
        // A stemmer language is the same in both; no Latin letter: script.
        let en = b"the deployment process was tested today";
        assert_eq!(codes(en), (Some("en"), "en"));
        assert_eq!(detect_gens("Москва".as_bytes()), ((None, 0.0), SCRIPT_ONLY));
        assert_eq!(detect_gens(b""), ((None, 0.0), SCRIPT_ONLY));
    }

    #[test]
    fn sample_counts_characters_and_survives_a_cut_character() {
        assert_eq!(sample("aé東b".as_bytes(), 3), "aé東");
        assert_eq!(sample("ab".as_bytes(), 5), "ab");
        // n * 4 bytes cut "é" (2 bytes) in half: the valid prefix is kept.
        assert_eq!(sample("aaaaaaaé".as_bytes(), 2), "aa");
        assert_eq!(sample(&[b'a', 0xff, b'b'], 3), "a");
    }

    #[test]
    fn every_stemmer_code_is_one_the_tokenizer_knows() {
        let known = crate::tokenizer::LANGUAGES;
        for (_, c) in LANGS {
            assert!(known.contains(&c), "{c}");
        }
    }

    // Agreement with the replaced detector (all Latin languages, 2,000
    // graphemes) over the golden set, per sample size. Prints only.
    //   cargo test -p engram_native --release lang_detect_sample_agreement -- --ignored --nocapture
    #[test]
    #[ignore]
    fn lang_detect_sample_agreement() {
        let golden: Vec<serde_json::Value> = serde_json::from_str(include_str!(
            "../../../test/support/fixtures/lang_detect_golden.json"
        ))
        .unwrap();
        for n in [500, 1_000, 2_000] {
            let (mut all, mut notes, mut short) = ((0, 0), (0, 0), (0, 0));
            for case in &golden {
                let text = case["text"].as_str().unwrap();
                let old = case["code"].as_str();
                let same = (detect_sample(text.as_bytes(), n).0 == old) as usize;
                let len = text.chars().count();
                all = (all.0 + same, all.1 + 1);
                if len >= 1_000 {
                    notes = (notes.0 + same, notes.1 + 1);
                }
                if len < 100 {
                    short = (short.0 + same, short.1 + 1);
                }
            }
            let pct =
                |(a, b): (usize, usize)| format!("{a}/{b} ({:.1}%)", 100.0 * a as f64 / b as f64);
            println!(
                "sample {n:>5}: all {}, notes >=1000 chars {}, short <100 chars {}",
                pct(all),
                pct(notes),
                pct(short)
            );
        }
        let mut moved: std::collections::BTreeMap<(String, String), usize> = Default::default();
        for case in &golden {
            let text = case["text"].as_str().unwrap();
            let (old, new) = (case["code"].as_str(), detect(text.as_bytes()).0);
            if old != new {
                let key = (
                    old.unwrap_or("raw").to_string(),
                    new.unwrap_or("raw").to_string(),
                );
                if text.len() < 40 && std::env::var("SHOW_SHORT").is_ok() {
                    println!("{text:?}: {key:?}");
                }
                *moved.entry(key).or_default() += 1;
            }
        }
        // Where a higher floor would put back the old raw answers: the new
        // confidence of texts that moved, against texts that kept a stemmer.
        let (mut flipped, mut kept): (Vec<f64>, Vec<f64>) = (vec![], vec![]);
        for case in &golden {
            let text = case["text"].as_str().unwrap();
            let (new, conf) = detect(text.as_bytes());
            match (case["code"].as_str(), new) {
                (None, Some(_)) => flipped.push(conf),
                (Some(o), Some(n)) if o == n => kept.push(conf),
                _ => {}
            }
        }
        for floor in [0.4, 0.5, 0.6, 0.7, 0.8, 0.9] {
            let f = flipped.iter().filter(|c| **c >= floor).count();
            let k = kept.iter().filter(|c| **c >= floor).count();
            println!(
                "floor {floor}: moved-to-stemmer still over {f}/{}, kept-stemmer still over {k}/{}",
                flipped.len(),
                kept.len()
            );
        }
        let mut moved: Vec<_> = moved.into_iter().collect();
        moved.sort_by_key(|b| std::cmp::Reverse(b.1));
        println!("old -> new at SAMPLE_CHARS: {moved:?}");
    }

    // Per call, by sample: a detector built per call over the whole text
    // (what the hex NIF did) against the shared one reading `SAMPLE_CHARS`.
    //   cargo test -p engram_native --release lang_detect_bench -- --ignored --nocapture
    #[test]
    #[ignore]
    fn lang_detect_bench() {
        let base = "The quick brown fox jumps over the lazy dog while the farmer watches. ";
        let long = base.repeat(40);
        detect(b"warm the models");
        let median = |f: &dyn Fn() -> usize| {
            let mut v: Vec<u128> = (0..301)
                .map(|_| {
                    let t = std::time::Instant::now();
                    std::hint::black_box(f());
                    t.elapsed().as_nanos()
                })
                .collect();
            v.sort_unstable();
            v[150] / 1000
        };
        for n in [0, 5, 20, 500, 1_000, 2_000] {
            let text: String = if n == 5 {
                "hello".into()
            } else {
                long.chars().take(n).collect()
            };
            let per_call = median(&|| {
                LanguageDetectorBuilder::from_all_languages_with_latin_script()
                    .with_low_accuracy_mode()
                    .build()
                    .compute_language_confidence_values(text.as_str())
                    .len()
            });
            let shared = median(&|| detect(text.as_bytes()).0.is_some() as usize);
            println!("lang_detect {n:>5} chars: built per call {per_call} us, shared {shared} us");
        }
    }
}

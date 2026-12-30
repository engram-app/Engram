//! In-house NIFs. Each is a pure function over binaries, runs on a dirty CPU
//! scheduler, and returns BEAM binaries (so its OUTPUT is visible to
//! `:erlang.memory(:binary)`). See docs/context for the memory standard.
/// A regex compiled once per process, searched with THIS thread's cache.
///
/// A plain `static Regex` shares one cache pool across threads, so a cache
/// one thread grew is cleared and regrown on another. Each thread's counter
/// in `memory` then counts bytes it allocated but another thread freed, and
/// a NIF's peak climbed with what ran beside it: the chunker's 10x test read
/// 4.7 MB alone and 12-13.6 MB in CI (#2186). A clone has a pool of its own,
/// so here every thread allocates and frees its own cache.
/// Cost per thread: the clone itself is small (a few hundred bytes); the
/// real cost is its cache, whose lazy DFAs grow up to ~2 MiB per regex per
/// direction (regex-automata's default `hybrid_cache_capacity`) on large
/// input, as the shared pool's caches already grew under contention.
/// ponytail: the clone is `Box::leak`ed, so each thread keeps its regexes
/// (25 `re!` call sites, one each on first use) for the process lifetime.
/// The BEAM's dirty and normal schedulers live as long as the node; a
/// short-lived thread (a test harness thread, any thread spawned later)
/// leaks at most those 25 clones and their caches. Own them in the thread
/// local if threads ever come and go in production.
macro_rules! re {
    (bytes $pat:expr) => {
        re!(@ regex::bytes::Regex, $pat)
    };
    ($pat:expr) => {
        re!(@ regex::Regex, $pat)
    };
    (@ $ty:ty, $pat:expr) => {{
        static SHARED: std::sync::OnceLock<$ty> = std::sync::OnceLock::new();
        thread_local! {
            static LOCAL: &'static $ty = Box::leak(Box::new(
                SHARED.get_or_init(|| <$ty>::new($pat).unwrap()).clone(),
            ));
        }
        LOCAL.with(|r| *r)
    }};
}

mod cache_key;
mod chunker;
mod crdt_text;
mod frontmatter;
#[cfg(test)]
mod fuzz;
mod gzip;
mod json;
mod json_encode;
mod lang_detect;
mod links;
mod memory;
mod meta;
mod mmr;
mod names;
mod otp_unicode;
mod outline;
mod state_vector;
mod text_diff;
mod tokenizer;
mod tree_rows;
mod utf8;
mod vectors;
mod xml;
mod yaml;
mod yjs_bounds;
mod yjs_lineage;

// Under `cargo test` it counts over the system allocator (see memory.rs).
#[global_allocator]
static ALLOCATOR: memory::Counting = memory::Counting;

use engram_core::{envelope, segment};
use hmac::{Hmac, KeyInit, Mac};
use rustler::{
    Atom, Binary, Decoder, Encoder, Env, Error, ListIterator, NewBinary, NifResult, OwnedBinary,
    ResourceArc, Term,
};
use sha2::Sha256;
use std::borrow::Cow;
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering::Relaxed};
use std::sync::{Arc, Mutex};

const K1: f64 = 1.2;
// Same bound and reason as QdrantSparse's @memo_max.
const MEMO_MAX: usize = 20_000;

/// HMAC-SHA256 state keyed once per call; each message clones it (the key
/// setup is two SHA-256 blocks, more than hashing a short token).
fn keyed(key: &[u8]) -> Hmac<Sha256> {
    Hmac::<Sha256>::new_from_slice(key).expect("hmac accepts any key length")
}

/// A token's sparse dim: the first 4 bytes of its HMAC, big-endian.
fn dim(keyed: &Hmac<Sha256>, token: &str) -> u32 {
    dim_parts(keyed, &[token.as_bytes()])
}

fn dim_parts(keyed: &Hmac<Sha256>, parts: &[&[u8]]) -> u32 {
    let mut mac = keyed.clone();
    for p in parts {
        mac.update(p);
    }
    let out = mac.finalize().into_bytes();
    u32::from_be_bytes([out[0], out[1], out[2], out[3]])
}

/// Term id of the adjacent word pair `a b` (phrase forms, kwsearch index
/// vnext): the HMAC of "\x01bg " a " " b, #2147's preimage under the same
/// per-user key. A unigram is one word run, which never holds \x01 or a
/// space, so no unigram has this preimage. Pair ids go to kwsearch's own
/// pair field only, never to the sparse vectors (#2281).
fn pair_dim(keyed: &Hmac<Sha256>, a: &str, b: &str) -> u32 {
    dim_parts(keyed, &[b"\x01bg ", a.as_bytes(), b" ", b.as_bytes()])
}

/// BM25 length options. `b` is the length weight (0.75 for every v3 point);
/// `cap`, when set, scores a document as if it were at most `cap` x avgdl
/// long (floor points and capped groups use 3.0).
///
/// `feed`: also return the document's `keyword_feed.terms` column (kwfeed
/// codec) from the same counting pass, so a pass that writes both the sparse
/// store and the kwsearch feed tokenizes once (review #13). `v2`: that
/// column is kwfeed v2 (gen 2 and up) and carries the word pairs too; the
/// sparse vector never does.
#[derive(Clone, Copy)]
struct Bm25 {
    avgdl: f64,
    b: f64,
    cap: Option<f64>,
    feed: bool,
    v2: bool,
}

/// One chunk's tokens as `(dim, occurrences)`, one entry per distinct TOKEN in
/// first-occurrence order (two tokens on one dim stay separate entries), and
/// the raw word count. The one counting pass behind both the BM25 encoder
/// (`encode`) and the keyword feed (`keyword_feed_terms_nif`).
///
/// Work is per DISTINCT word, not per occurrence: each word slice of the
/// normalized text is looked up once per occurrence, and only the first
/// sight of it stems and interns its tokens.
///
/// `pairs`, when given, also gets the adjacent word pairs as
/// `(pair_dim, occurrences)` from the same walk, over each word's phrase
/// form (its stem token when it has one, else its raw token; the rule is
/// `tokenizer::Adjacent`, the same one queries use).
fn count_terms(
    text: &str,
    keyed: &Hmac<Sha256>,
    lang: Option<&str>,
    memo: &mut HashMap<String, u32>,
    buf: &mut String,
    pairs: Option<&mut Vec<(u32, u32)>>,
) -> (Vec<(u32, u32)>, usize) {
    let norm = tokenizer::normalize(text, buf);
    // token -> id, and id -> occurrences (tf).
    let mut ids: HashMap<Cow<str>, u32> = HashMap::new();
    let mut tf: Vec<u32> = Vec::new();
    // raw word -> (its token id, its stem's token id when it has one).
    let mut words: HashMap<&str, (u32, Option<u32>)> = HashMap::new();
    let mut doc_len = 0;
    let want_pairs = pairs.is_some();
    let mut adj = tokenizer::Adjacent::default();
    let mut pair_tf: HashMap<(u32, u32), u32> = HashMap::new();
    tokenizer::for_each_raw(&norm, |word, stemmable| {
        doc_len += 1;
        let (raw, stem) = *words.entry(word).or_insert_with(|| {
            let mut intern = |t| -> u32 {
                let next = tf.len() as u32;
                *ids.entry(t).or_insert_with(|| {
                    tf.push(0);
                    next
                })
            };
            let raw = intern(Cow::Borrowed(word));
            let stem = stemmable
                .then(|| tokenizer::stem_of(word, lang))
                .flatten()
                .map(|s| intern(Cow::Owned(s)));
            (raw, stem)
        });
        tf[raw as usize] += 1;
        if let Some(s) = stem {
            tf[s as usize] += 1;
        }
        if want_pairs {
            if let Some(p) = adj.next(stem.unwrap_or(raw), stemmable) {
                *pair_tf.entry(p).or_insert(0) += 1;
            }
        }
    });
    let mut tokens: Vec<&str> = vec![""; tf.len()];
    for (t, &id) in &ids {
        tokens[id as usize] = t;
    }
    let counts = tokens
        .iter()
        .zip(&tf)
        .map(|(token, &n)| {
            let d = match memo.get(*token) {
                Some(d) => *d,
                None => {
                    let d = dim(keyed, token);
                    if memo.len() < MEMO_MAX {
                        memo.insert(token.to_string(), d);
                    }
                    d
                }
            };
            (d, n)
        })
        .collect();
    if let Some(out) = pairs {
        out.extend(
            pair_tf
                .into_iter()
                .map(|((a, b), n)| (pair_dim(keyed, tokens[a as usize], tokens[b as usize]), n)),
        );
    }
    (counts, doc_len)
}

/// A chunk's feed column from its counting pass: v1 (`kwfeed::pack`), or
/// v2 with its word pairs (the merged flag is set by its owner,
/// `kwfeed_merged`; unset here).
fn feed_column(
    counts: impl IntoIterator<Item = (u32, u32)>,
    pairs: Vec<(u32, u32)>,
    v2: bool,
) -> Vec<u8> {
    if v2 {
        kwfeed::pack_v2(false, counts, pairs)
    } else {
        kwfeed::pack(counts)
    }
}

/// One chunk -> (u32 LE indices sorted ascending, f64 LE values, raw doc_len).
///
/// Token ids follow first occurrence, so same-dim collisions sum in that
/// order (deterministic; the HashMap this replaced summed in a randomly
/// seeded order, which only differs from this for three or more tokens on
/// one dim).
fn encode(
    text: &str,
    keyed: &Hmac<Sha256>,
    bm25: Bm25,
    lang: Option<&str>,
    memo: &mut HashMap<String, u32>,
    buf: &mut String,
) -> Encoded {
    let mut pairs = Vec::new();
    let want = (bm25.feed && bm25.v2).then_some(&mut pairs);
    let (counts, doc_len) = count_terms(text, keyed, lang, memo, buf, want);
    let feed = bm25
        .feed
        .then(|| feed_column(counts.iter().copied(), pairs, bm25.v2));

    // Uncapped, this is the exact expression the encoder always used, so a
    // b 0.75 uncapped vector is bit-identical to before the options existed.
    let len = doc_len as f64;
    let len = match bm25.cap {
        Some(cap) if len > cap * bm25.avgdl => cap * bm25.avgdl,
        _ => len,
    };
    let norm = (1.0 - bm25.b) + bm25.b * len / bm25.avgdl;

    let mut pairs: Vec<(u32, f64)> = counts
        .into_iter()
        .map(|(d, n)| {
            let n = n as f64;
            (d, n * (K1 + 1.0) / (n + K1 * norm))
        })
        .collect();
    // Stable: tokens on one dim stay in first-occurrence order to be summed.
    pairs.sort_by_key(|p| p.0);
    let mut idx = Vec::with_capacity(pairs.len() * 4);
    let mut val: Vec<u8> = Vec::with_capacity(pairs.len() * 8);
    let mut last = None;
    for (d, w) in pairs {
        if last == Some(d) {
            let at = val.len() - 8;
            let sum = f64::from_le_bytes(val[at..].try_into().unwrap()) + w;
            val[at..].copy_from_slice(&sum.to_le_bytes());
        } else {
            idx.extend_from_slice(&d.to_le_bytes());
            val.extend_from_slice(&w.to_le_bytes());
            last = Some(d);
        }
    }
    (idx, val, doc_len, feed)
}

/// Per text, its `keyword_feed.terms` column (kwfeed codec: raw counts per
/// HMAC dim, no BM25 weighting; kwsearch scores at query time). Same
/// tokenizer and dims as `encode`, through the same `count_terms` pass.
/// `v2`: kwfeed v2 columns with the word pairs (gen 2 and up).
/// With the call's native peak bytes, for `[:engram, :nif, :call, :stop]`.
#[rustler::nif(schedule = "DirtyCpu")]
fn keyword_feed_terms_nif<'a>(
    env: Env<'a>,
    texts: Vec<Binary<'a>>,
    key: Binary<'a>,
    lang: Option<String>,
    v2: bool,
) -> (Vec<Binary<'a>>, usize) {
    memory::measured(|| {
        let keyed = keyed(key.as_slice());
        let (mut memo, mut buf) = (HashMap::new(), String::new());
        texts
            .iter()
            .map(|t| {
                let text = String::from_utf8_lossy(t.as_slice());
                let mut pairs = Vec::new();
                let want = v2.then_some(&mut pairs);
                let (counts, _) =
                    count_terms(&text, &keyed, lang.as_deref(), &mut memo, &mut buf, want);
                to_binary(env, &feed_column(counts, pairs, v2))
            })
            .collect()
    })
}

fn to_binary<'a>(env: Env<'a>, bytes: &[u8]) -> Binary<'a> {
    let mut b = NewBinary::new(env, bytes.len());
    b.as_mut_slice().copy_from_slice(bytes);
    b.into()
}

/// One document's packed sparse vector: (indices, values, doc_len), and its
/// feed terms when asked for (`Bm25::feed`).
type Encoded = (Vec<u8>, Vec<u8>, usize, Option<Vec<u8>>);

/// `Encoded` as BEAM binaries.
type EncodedTerm<'a> = (Binary<'a>, Binary<'a>, usize, Option<Binary<'a>>);

/// Encodes `texts` in order with one memo and buffer, handing each result
/// to `out` as soon as it is built.
fn encode_run<'t>(
    texts: impl IntoIterator<Item = &'t [u8]>,
    keyed: &Hmac<Sha256>,
    bm25: Bm25,
    lang: Option<&str>,
    mut out: impl FnMut(Encoded),
) {
    let mut memo = HashMap::new();
    let mut buf = String::new();
    for t in texts {
        let text = String::from_utf8_lossy(t);
        out(encode(&text, keyed, bm25, lang, &mut memo, &mut buf));
    }
}

/// The NIF's own worker pool, sized to the BEAM's dirty CPU schedulers
/// online (passed raw from Elixir on every call), built on first parallel use
/// and rebuilt only when that count changes, so each worker's `re!` regexes
/// are made once. A batch's size never resizes it: it only decides how many
/// runs the work splits into (`runs_for`).
///
/// The count comes from Elixir because rel/env.sh.eex sizes the schedulers
/// from the real CPU quota. NOT `std::thread::available_parallelism()`: on
/// Fargate the quota is on the task's microVM, the container cgroup reads
/// `max`, and std sees the VM's 2 CPUs on a 0.5 vCPU task, so two workers
/// would burn the quota twice as fast and throttle every scheduler.
static POOL: PoolSlot = PoolSlot::new();

struct PoolSlot {
    pool: Mutex<Option<Arc<rayon::ThreadPool>>>,
    // Pools built; read by tests. Kept in prod: one relaxed add per rebuild.
    builds: AtomicUsize,
}

impl PoolSlot {
    const fn new() -> Self {
        PoolSlot {
            pool: Mutex::new(None),
            builds: AtomicUsize::new(0),
        }
    }
}

/// The pool and run count for a batch, or None for the sequential path
/// (one run: one scheduler, one text, or a small batch), which never builds
/// a pool.
fn batch_pool(
    slot: &PoolSlot,
    schedulers: usize,
    texts: usize,
    bytes: usize,
) -> Option<(Arc<rayon::ThreadPool>, usize)> {
    let runs = runs_for(schedulers, texts, bytes);
    (runs > 1).then(|| (pool_in(slot, schedulers), runs))
}

/// The pool in `slot` when it has `schedulers` threads, else a new one in its
/// place (a self-host node whose count drops must not keep more threads than
/// it now has). The old pool's threads exit once its last in-flight call
/// drops it.
/// ponytail: each rebuild's threads leak their `re!` regex clones (see the
/// macro); the count changes only on an operator's system_flag, so rarely.
fn pool_in(slot: &PoolSlot, schedulers: usize) -> Arc<rayon::ThreadPool> {
    let n = schedulers.max(1);
    let mut pool = slot.pool.lock().unwrap_or_else(|e| e.into_inner());
    match &*pool {
        Some(p) if p.current_num_threads() == n => p.clone(),
        _ => {
            slot.builds.fetch_add(1, Relaxed);
            let p = Arc::new(build_pool(n));
            *pool = Some(p.clone());
            p
        }
    }
}

fn build_pool(workers: usize) -> rayon::ThreadPool {
    rayon::ThreadPoolBuilder::new()
        .num_threads(workers.max(1))
        .thread_name(|i| format!("engram-nif-{i}"))
        .build()
        .expect("NIF worker pool")
}

/// How many runs a batch splits into: 1 (the sequential path, and nothing
/// touches the pool) with one worker, one text, or under PAR_MIN_BYTES.
fn runs_for(workers: usize, texts: usize, bytes: usize) -> usize {
    if bytes < PAR_MIN_BYTES {
        1
    } else {
        workers.min(texts).max(1)
    }
}

/// A batch smaller than this stays on the calling thread: the handoff to a
/// worker costs more than the work.
const PAR_MIN_BYTES: usize = 64 * 1024;

/// `encode_run` over `runs` contiguous runs of `texts` on `pool`, each
/// with its own memo (dims are a pure function of the token, so the output
/// is the same), results in input order. Also the sum of the runs' peaks:
/// a worker's allocations are counted on its own thread (memory.rs), and
/// summing is the bound when all runs overlap.
/// ponytail: runs split by count, so one huge text can leave its run the
/// long pole; split by bytes if batches ever mix sizes that much.
fn encode_parallel(
    texts: &[&[u8]],
    keyed: &Hmac<Sha256>,
    bm25: Bm25,
    lang: Option<&str>,
    pool: &rayon::ThreadPool,
    runs: usize,
) -> (Vec<Encoded>, usize) {
    use rayon::prelude::*;
    let per = texts.len().div_ceil(runs.max(1)).max(1);
    let runs: Vec<(Vec<Encoded>, usize)> = pool.install(|| {
        texts
            .par_chunks(per)
            .map(|run| {
                memory::measured(|| {
                    let mut out = Vec::with_capacity(run.len());
                    encode_run(run.iter().copied(), keyed, bm25, lang, |e| out.push(e));
                    out
                })
            })
            .collect()
    });
    let peak = runs.iter().map(|r| r.1).sum();
    (runs.into_iter().flat_map(|r| r.0).collect(), peak)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn encode_documents_nif<'a>(
    env: Env<'a>,
    texts: Vec<Binary<'a>>,
    key: Binary<'a>,
    avgdl: f64,
    lang: Option<String>,
    // `{b, cap, workers, feed}`: BM25 length weight and cap, worker threads,
    // and whether to return each document's feed terms too: `false`, `true`
    // (a v1 column) or `:v2` (a v2 column with word pairs).
    (b, cap, workers, feed): (f64, Option<f64>, usize, Term<'a>),
) -> NifResult<(Vec<EncodedTerm<'a>>, usize)> {
    let (feed, is_v2) = match feed.decode::<bool>() {
        Ok(on) => (on, false),
        Err(_) if feed.decode::<Atom>()? == v2() => (true, true),
        Err(_) => return Err(Error::BadArg),
    };
    let bm25 = Bm25 {
        avgdl,
        b,
        cap,
        feed,
        v2: is_v2,
    };
    let lang = lang.as_deref();
    let bytes: usize = texts.iter().map(|t| t.len()).sum();
    let parallel = batch_pool(&POOL, workers, texts.len(), bytes);
    let packed = |(i, v, n, f): Encoded| {
        (
            to_binary(env, &i),
            to_binary(env, &v),
            n,
            f.map(|f| to_binary(env, &f)),
        )
    };
    let ((out, worker_peak), peak) = memory::measured(|| {
        let keyed = keyed(key.as_slice());
        if let Some((pool, runs)) = parallel {
            let slices: Vec<&[u8]> = texts.iter().map(|t| t.as_slice()).collect();
            let (encoded, worker_peak) = encode_parallel(&slices, &keyed, bm25, lang, &pool, runs);
            (encoded.into_iter().map(packed).collect(), worker_peak)
        } else {
            // One thread: each vector becomes a BEAM binary as it is built.
            let mut out = Vec::with_capacity(texts.len());
            encode_run(
                texts.iter().map(|t| t.as_slice()),
                &keyed,
                bm25,
                lang,
                |e| out.push(packed(e)),
            );
            (out, 0)
        }
    });
    Ok((out, peak + worker_peak))
}

/// Query vector: distinct tokens, value 1.0 each (Qdrant applies IDF).
/// Plain lists: a query is a few terms and goes straight into a JSON body.
/// Dirty like the rest: query length is caller-controlled.
#[rustler::nif(schedule = "DirtyCpu")]
fn encode_query_nif(query: &str, key: Binary, lang: Option<String>) -> (Vec<u32>, Vec<f64>) {
    let (tokens, _) = tokenizer::tokens_with_len(query, lang.as_deref());
    let keyed = keyed(key.as_slice());
    let mut dims: Vec<u32> = tokens.iter().map(|t| dim(&keyed, t)).collect();
    dims.sort_unstable();
    dims.dedup();
    let values = vec![1.0; dims.len()];
    (dims, values)
}

/// Word-pair term ids of a search (kwsearch index vnext): `quoted` from each
/// double-quoted phrase, `adjacent` from the whole query minus those, each
/// in query order and distinct, at most `kwfeed::MAX_QUERY_PAIRS` together
/// with quoted first (the constant-time cap: a long query adds at most that
/// many posting lists). Same pair rule and phrase forms as the documents
/// (`tokenizer::phrase_pairs`, `count_terms`).
fn query_pairs(
    query: &str,
    keyed: &Hmac<Sha256>,
    lang: Option<&str>,
    phrases: &[String],
) -> (Vec<u32>, Vec<u32>) {
    let mut seen = std::collections::HashSet::new();
    let mut take = |text: &str, out: &mut Vec<u32>, room: usize| {
        for (a, b) in tokenizer::phrase_pairs(text, lang) {
            if out.len() >= room {
                break;
            }
            let d = pair_dim(keyed, &a, &b);
            if seen.insert(d) {
                out.push(d);
            }
        }
    };
    let (mut quoted, mut adjacent) = (Vec::new(), Vec::new());
    for p in phrases {
        take(p, &mut quoted, kwfeed::MAX_QUERY_PAIRS);
    }
    take(query, &mut adjacent, kwfeed::MAX_QUERY_PAIRS - quoted.len());
    (quoted, adjacent)
}

/// `{quoted, adjacent}` pair term ids of a query (`query_pairs`).
#[rustler::nif(schedule = "DirtyCpu")]
fn keyword_query_pairs_nif(
    query: &str,
    key: Binary,
    lang: Option<String>,
    phrases: Vec<String>,
) -> (Vec<u32>, Vec<u32>) {
    query_pairs(query, &keyed(key.as_slice()), lang.as_deref(), &phrases)
}

/// Per text, how many of `phrases` it holds as a contiguous run of words,
/// compared as the indexer sees them (same normalisation, same stemmer, CJK
/// as char bigrams). Reads at most `max_bytes` of each text. A phrase with
/// no words is never counted.
#[rustler::nif(schedule = "DirtyCpu")]
fn phrase_matches_nif(
    texts: Vec<Binary>,
    phrases: Vec<String>,
    lang: Option<String>,
    max_bytes: usize,
) -> Vec<usize> {
    let wanted: Vec<Vec<String>> = phrases
        .iter()
        .map(|p| tokenizer::phrase_seq(p, lang.as_deref()))
        .filter(|p| !p.is_empty())
        .collect();
    texts
        .iter()
        .map(|t| {
            let bytes = t.as_slice();
            let text = String::from_utf8_lossy(&bytes[..bytes.len().min(max_bytes)]);
            let seq = tokenizer::phrase_seq(&text, lang.as_deref());
            wanted
                .iter()
                .filter(|p| seq.windows(p.len()).any(|w| w == p.as_slice()))
                .count()
        })
        .collect()
}

/// Language codes with a Snowball stemmer.
#[rustler::nif]
fn stem_languages() -> Vec<&'static str> {
    tokenizer::LANGUAGES.to_vec()
}

/// The gen 1 (v1) column inside a kwfeed v2 one (`kwfeed::v1_of`), as a
/// sub-binary of it (no copy): `Tantivy.feed_terms/2` writes gen 1's column
/// from the same v2 encode. Constant time. Badarg on a column that is not v2.
#[rustler::nif]
fn kwfeed_v1_of<'a>(column: Binary<'a>) -> NifResult<Binary<'a>> {
    let all = column.as_slice();
    let body = kwfeed::v1_of(all).ok_or(Error::BadArg)?;
    let offset = body.as_ptr() as usize - all.as_ptr() as usize;
    column.make_subbinary(offset, body.len())
}

/// A kwfeed v2 column with no terms at all (`kwfeed::pack_v2` of nothing).
#[rustler::nif]
fn kwfeed_empty_v2<'a>(env: Env<'a>) -> Binary<'a> {
    to_binary(env, &kwfeed::pack_v2(false, [], []))
}

/// A kwfeed v2 column with the merged flag set (`kwfeed::with_merged`), for
/// a merged chunk (`Engram.Indexing.merged_chunk?/1`). One copy of the
/// column, no tokenizing. Badarg on a column that is not v2.
#[rustler::nif]
fn kwfeed_merged<'a>(env: Env<'a>, column: Binary<'a>) -> NifResult<Binary<'a>> {
    let out = kwfeed::with_merged(column.as_slice()).ok_or(Error::BadArg)?;
    Ok(to_binary(env, &out))
}

/// Live bytes held by this library's Rust heap, process-wide.
#[rustler::nif]
fn live_bytes() -> isize {
    memory::live_bytes()
}

// The note parsers come in two schedules. A note up to `Engram.Native`'s
// @inline_max (16 KB) parses in well under a millisecond (adversarial input,
// growing backtick runs, measured 2.8 ms for title plus tags) and runs on the
// calling scheduler: no hop, and no queueing behind a long keyword encode
// on prod's single dirty CPU scheduler. Bigger notes go dirty.

/// `sized_nif!(f, f_nif, f_dirty_nif, (params) [arg names] -> Ret)` exports
/// `f_nif` (calling scheduler) and `f_dirty_nif` (dirty CPU), both calling
/// `f`; `Engram.Native.sized/3` picks one by input size. Names are spelled
/// out (macro_rules cannot build an identifier). Params and the return type
/// pass as raw tokens (a `$x:ty` reaches `#[rustler::nif]` as an opaque
/// group it rejects), and `env` is written here, not passed in: rustler
/// binds it by name, so it must share the attribute's hygiene.
macro_rules! sized_nif {
    ($imp:ident, $inline:ident, $dirty:ident, <$lt:lifetime>(env, $($params:tt)*) [$($arg:ident),*] -> $($ret:tt)+) => {
        #[rustler::nif]
        fn $inline<$lt>(env: Env<$lt>, $($params)*) -> $($ret)+ {
            $imp(env, $($arg),*)
        }

        #[rustler::nif(schedule = "DirtyCpu")]
        fn $dirty<$lt>(env: Env<$lt>, $($params)*) -> $($ret)+ {
            $imp(env, $($arg),*)
        }
    };
    ($imp:ident, $inline:ident, $dirty:ident, $params:tt [$($arg:ident),*] -> $($ret:tt)+) => {
        #[rustler::nif]
        fn $inline $params -> $($ret)+ {
            $imp($($arg),*)
        }

        #[rustler::nif(schedule = "DirtyCpu")]
        fn $dirty $params -> $($ret)+ {
            $imp($($arg),*)
        }
    };
}

/// `Links.Parser.extract/2`: `{[{position, kind, target_start, target_len,
/// target, alias, anchor}], scrub_count, cut?}`, and the call's native peak.
/// Each link is encoded as a term the moment it is built, so the output
/// never exists as a Rust copy. Linear in the note. `limit` keeps the first
/// N links (usize::MAX: all, for the rename rewrite, which needs every one);
/// `cut?` says the limit dropped some.
fn link_extract<'a>(
    env: Env<'a>,
    content: &str,
    limit: usize,
) -> ((Vec<Term<'a>>, usize, bool), usize) {
    memory::measured(|| {
        let mut terms = Vec::new();
        let (scrubs, cut) = links::extract(
            content,
            limit,
            |(pos, kind, ts, tl, target, alias, anchor)| {
                terms.push(
                    (pos, kind, ts, tl, target.as_ref(), alias, anchor.as_deref()).encode(env),
                );
            },
        );
        (terms, scrubs, cut)
    })
}

sized_nif!(link_extract, link_extract_nif, link_extract_dirty_nif, <'a>(env, content: &str, limit: usize) [content, limit] -> ((Vec<Term<'a>>, usize, bool), usize));

/// The keyword tokenizer: `{tokens, raw_len}`, and the peak. Always dirty:
/// it allocates and stems per token (only the batch encoder interns words),
/// and `keyword_encode_bench` shows no size small enough to be safely inline.
#[rustler::nif(schedule = "DirtyCpu")]
fn tokens_with_len_nif(text: &str, lang: Option<String>) -> ((Vec<String>, usize), usize) {
    memory::measured(|| tokenizer::tokens_with_len(text, lang.as_deref()))
}

/// `Helpers.scrub_utf8/1`: nil when `bytes` is valid UTF-8 (the caller
/// keeps its own binary, no copy), else the scrubbed text (`utf8::scrub`).
fn utf8_scrub<'a>(env: Env<'a>, bytes: Binary<'a>) -> (Term<'a>, usize) {
    memory::measured(|| match utf8::scrub(bytes.as_slice()) {
        (Cow::Borrowed(_), _) => rustler::types::atom::nil().encode(env),
        (Cow::Owned(s), _) => s.encode(env),
    })
}

sized_nif!(utf8_scrub, utf8_scrub_nif, utf8_scrub_dirty_nif, <'a>(env, bytes: Binary<'a>) [bytes] -> (Term<'a>, usize));

/// `Helpers.extract_title/2` without the file-name fallback, and the peak.
/// Takes any bytes: invalid UTF-8 is scrubbed here (`utf8::scrub`), so the
/// caller makes no validity pass of its own.
fn note_title(content: Binary) -> (Option<String>, usize) {
    memory::measured(|| meta::title(&utf8::scrub(content.as_slice()).0))
}

sized_nif!(note_title, note_title_nif, note_title_dirty_nif, (content: Binary) [content] -> (Option<String>, usize));

/// `Helpers.extract_title_and_tags/2` without the file-name fallback, and
/// the peak. Any bytes, scrubbed here, as `note_title`.
fn note_meta<'a>(env: Env<'a>, content: Binary<'a>) -> ((Option<String>, Vec<Term<'a>>), usize) {
    memory::measured(|| {
        let content = utf8::scrub(content.as_slice()).0;
        let mut tags = Vec::new();
        let title = meta::title_and_tags(&content, |t| tags.push(t.encode(env)));
        (title, tags)
    })
}

sized_nif!(note_meta, note_meta_nif, note_meta_dirty_nif, <'a>(env, content: Binary<'a>) [content] -> ((Option<String>, Vec<Term<'a>>), usize));

// A JSON number decodes to an integer when it has no fraction (`0`, `1`).
fn number(t: Term) -> NifResult<f64> {
    t.decode::<f64>()
        .or_else(|_| t.decode::<i64>().map(|i| i as f64))
}

fn vector(t: Term) -> NifResult<Option<Vec<f64>>> {
    // `nil` only: no vector, similarity 0.0. Any other atom is refused, as
    // the Elixir version's `unit/1` refused it.
    if t.is_atom() {
        return match t.decode::<rustler::Atom>() {
            Ok(a) if a == rustler::types::atom::nil() => Ok(None),
            _ => Err(Error::BadArg),
        };
    }
    // `list_length` fails on an improper list (`[1.0 | 2.0]`), which the
    // iterator alone would silently truncate.
    let len = t.list_length().map_err(|_| Error::BadArg)?;
    let items: ListIterator = t.decode().map_err(|_| Error::BadArg)?;
    let mut out = Vec::with_capacity(len);
    for item in items {
        out.push(number(item)?);
    }
    Ok(Some(out))
}

/// MMR picks: indices into the pool, in pick order. `vectors` entries are a
/// float list or `nil`; `groups` holds one note id per candidate. Dirty: a
/// pool is ~200 x 1024 floats.
#[rustler::nif(schedule = "DirtyCpu")]
fn mmr_select_nif(
    vectors: Vec<Term>,
    scores: Vec<Term>,
    groups: Vec<u64>,
    limit: usize,
    d: f64,
) -> NifResult<(Vec<usize>, usize)> {
    let (picked, peak) = memory::measured(|| {
        let vectors = vectors
            .into_iter()
            .map(vector)
            .collect::<NifResult<Vec<_>>>()?;
        let scores = scores
            .into_iter()
            .map(number)
            .collect::<NifResult<Vec<_>>>()?;
        if vectors.len() != scores.len() || groups.len() != scores.len() {
            return Err(Error::BadArg);
        }
        Ok(mmr::select(vectors, &scores, &groups, limit, d))
    });
    Ok((picked?, peak))
}

/// A measured `Option<Vec<u8>>` (None = bad input) as a binary and the peak.
fn finish<'a>(
    env: Env<'a>,
    (out, peak): (NifResult<Option<Vec<u8>>>, usize),
) -> NifResult<(Binary<'a>, usize)> {
    Ok((to_binary(env, &out?.ok_or(Error::BadArg)?), peak))
}

// The three below run on the CALLING scheduler: one vector per call (1024
// float32s, or one chunk's sparse dims), tens of microseconds. Queueing them
// behind a keyword encode on prod's single dirty scheduler would cost more.

/// Numbers (floats or integers) -> packed float32 LE.
#[rustler::nif]
fn pack_f32_nif<'a>(env: Env<'a>, values: Term<'a>) -> NifResult<(Binary<'a>, usize)> {
    finish(
        env,
        memory::measured(|| Ok(vectors::pack_f32(&vector(values)?.ok_or(Error::BadArg)?))),
    )
}

/// Packed float32 LE -> JSON array text.
#[rustler::nif]
fn dense_json_nif<'a>(env: Env<'a>, packed: Binary<'a>) -> NifResult<(Binary<'a>, usize)> {
    finish(
        env,
        memory::measured(|| Ok(vectors::dense_json(packed.as_slice()))),
    )
}

/// Packed sparse -> `{"indices":[..],"values":[..]}` text.
#[rustler::nif]
fn sparse_json_nif<'a>(
    env: Env<'a>,
    indices: Binary<'a>,
    values: Binary<'a>,
) -> NifResult<(Binary<'a>, usize)> {
    finish(
        env,
        memory::measured(|| Ok(vectors::sparse_json(indices.as_slice(), values.as_slice()))),
    )
}

/// `VectorCache.digests/2` for each text: one 32-byte digest per prefix, in
/// order, or nil for a text holding a code point OTP's Unicode tables do not
/// assign (`cache_key.rs`; the wrapper computes it in Elixir). Each text is
/// normalized once and borrowed when NFC already; only digests are built.
fn cache_digests<'a>(
    env: Env<'a>,
    texts: Vec<Binary<'a>>,
    prefixes: Vec<Binary<'a>>,
) -> (Vec<Term<'a>>, usize) {
    memory::measured(|| {
        let prefixes: Vec<&[u8]> = prefixes.iter().map(|p| p.as_slice()).collect();

        texts
            .iter()
            .map(|t| match cache_key::digests(t.as_slice(), &prefixes) {
                None => rustler::types::atom::nil().encode(env),
                Some(ds) => ds
                    .iter()
                    .map(|d| {
                        let mut b = NewBinary::new(env, 32);
                        b.as_mut_slice().copy_from_slice(d);
                        Binary::from(b)
                    })
                    .collect::<Vec<Binary<'a>>>()
                    .encode(env),
            })
            .collect()
    })
}

sized_nif!(cache_digests, cache_digests_nif, cache_digests_dirty_nif, <'a>(env, texts: Vec<Binary<'a>>, prefixes: Vec<Binary<'a>>) [texts, prefixes] -> (Vec<Term<'a>>, usize));

/// Lowercase hex HMAC-SHA256 of `prefix <> text` for each text, one key
/// setup for the whole batch. Matches `Crypto.hmac_content_hash/2`.
fn hmac_hex_many<'a>(
    env: Env<'a>,
    key: Binary<'a>,
    prefix: Binary<'a>,
    texts: Vec<Binary<'a>>,
) -> NifResult<(Vec<Binary<'a>>, usize)> {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let (out, peak) = memory::measured(|| -> NifResult<Vec<Binary<'a>>> {
        let keyed = keyed(key.as_slice());
        Ok(texts
            .iter()
            .map(|t| {
                let mut mac = keyed.clone();
                mac.update(prefix.as_slice());
                mac.update(t.as_slice());
                let digest = mac.finalize().into_bytes();
                let mut hex = NewBinary::new(env, 64);
                for (i, b) in digest.iter().enumerate() {
                    hex.as_mut_slice()[2 * i] = HEX[(b >> 4) as usize];
                    hex.as_mut_slice()[2 * i + 1] = HEX[(b & 15) as usize];
                }
                hex.into()
            })
            .collect())
    });
    Ok((out?, peak))
}

sized_nif!(hmac_hex_many, hmac_hex_many_nif, hmac_hex_many_dirty_nif, <'a>(env, key: Binary<'a>, prefix: Binary<'a>, texts: Vec<Binary<'a>>) [key, prefix, texts] -> NifResult<(Vec<Binary<'a>>, usize)>);

/// The decoded term, or the atom `too_many_values` (no JSON decodes to it),
/// and the call's native peak. Malformed text is `badarg`.
fn json_decode<'a>(
    env: Env<'a>,
    text: Binary<'a>,
    max_values: usize,
    exact: bool,
    ordered: bool,
) -> NifResult<(Term<'a>, usize)> {
    let shape = json::Shape { exact, ordered };
    let (term, peak) = memory::measured(|| json::decode(env, text.as_slice(), max_values, shape));
    match term {
        Ok(term) => Ok((term, peak)),
        Err(json::DecodeError::TooManyValues) => Ok((too_many_values().encode(env), peak)),
        Err(json::DecodeError::Invalid) => Err(Error::BadArg),
    }
}

sized_nif!(json_decode, json_decode_nif, json_decode_dirty_nif, <'a>(env, text: Binary<'a>, max_values: usize, exact: bool, ordered: bool) [text, max_values, exact, ordered] -> NifResult<(Term<'a>, usize)>);

/// Most output bytes `json_encode_nif` writes on the calling scheduler.
const INLINE_JSON: usize = 64 * 1024;

// `Jason.encode!/1` of a term (json_encode.rs). A term's size is not known
// before it is walked, so the inline variant stops at its budget and answers
// `:reschedule` for the dirty one (the envelope_open pattern).
// `indent` is one level's text of the pretty form, empty for compact.
fn json_encode<'a>(
    env: Env<'a>,
    term: Term<'a>,
    indent: Binary<'a>,
    budget: usize,
) -> (Term<'a>, usize) {
    memory::measured(|| {
        json_encode::encode(env, term, indent.as_slice(), budget)
            .unwrap_or_else(|| reschedule().encode(env))
    })
}

#[rustler::nif]
fn json_encode_nif<'a>(env: Env<'a>, term: Term<'a>, indent: Binary<'a>) -> (Term<'a>, usize) {
    json_encode(env, term, indent, INLINE_JSON)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn json_encode_dirty_nif<'a>(
    env: Env<'a>,
    term: Term<'a>,
    indent: Binary<'a>,
) -> (Term<'a>, usize) {
    json_encode(env, term, indent, usize::MAX)
}

/// `{head, rows}` of `xml::records`, and the call's native peak. Malformed
/// XML, a DTD or no `root` element is `badarg`.
fn xml_records<'a>(
    env: Env<'a>,
    text: &str,
    root: &str,
    head: Vec<&str>,
    tags: Vec<&str>,
    fields: Vec<&str>,
) -> NifResult<(Term<'a>, usize)> {
    let (term, peak) = memory::measured(|| {
        let doc = roxmltree::Document::parse(text).ok()?;
        let found = xml::records(&doc, root, &head, &tags, &fields)?;
        let list = |texts: Vec<&str>| -> Vec<Term<'a>> {
            texts.iter().map(|t| json::string_term(env, t)).collect()
        };
        let rows: Vec<Vec<Vec<Term<'a>>>> = found
            .rows
            .into_iter()
            .map(|tag| tag.into_iter().map(list).collect())
            .collect();
        Some((list(found.head), rows).encode(env))
    });
    Ok((term.ok_or(Error::BadArg)?, peak))
}

sized_nif!(xml_records, xml_records_nif, xml_records_dirty_nif, <'a>(env, text: &str, root: &str, head: Vec<&str>, tags: Vec<&str>, fields: Vec<&str>) [text, root, head, tags, fields] -> NifResult<(Term<'a>, usize)>);

/// `Jason.encode!/1` of one string, quotes included, byte for byte, built
/// straight into its BEAM binary: no iodata, nothing on the caller's heap.
/// Invalid UTF-8 is `badarg` (Jason raises there too). Peak is 0: the only
/// allocation is the output binary itself.
fn json_string<'a>(env: Env<'a>, text: Binary<'a>) -> NifResult<(Binary<'a>, usize)> {
    let s = std::str::from_utf8(text.as_slice()).map_err(|_| Error::BadArg)?;
    let mut out = NewBinary::new(env, json::escaped_len(s));
    json::escape_string_into(s, out.as_mut_slice());
    Ok((out.into(), 0))
}

sized_nif!(json_string, json_string_nif, json_string_dirty_nif, <'a>(env, text: Binary<'a>) [text] -> NifResult<(Binary<'a>, usize)>);

/// A gzip member of `bytes` and the call's native peak. Inline up to
/// `@inline_max` (16 KiB: about 0.2 ms), dirty above it.
fn gzip_reply<'a>(env: Env<'a>, bytes: Binary<'a>) -> (Binary<'a>, usize) {
    memory::measured(|| {
        let out = gzip::gzip(bytes.as_slice(), gzip::LEVEL);
        let mut bin = NewBinary::new(env, out.len());
        bin.as_mut_slice().copy_from_slice(&out);
        bin.into()
    })
}

sized_nif!(gzip_reply, gzip_nif, gzip_dirty_nif, <'a>(env, bytes: Binary<'a>) [bytes] -> (Binary<'a>, usize));

/// `Base.decode64/1`'s contract: standard alphabet, padding required, no
/// whitespace, unused trailing bits ignored (`"QR=="` is `"A"`, as in
/// Elixir). The output is decoded straight into its BEAM binary.
const B64: base64::engine::GeneralPurpose = base64::engine::GeneralPurpose::new(
    &base64::alphabet::STANDARD,
    base64::engine::GeneralPurposeConfig::new()
        .with_decode_allow_trailing_bits(true)
        .with_decode_padding_mode(base64::engine::DecodePaddingMode::RequireCanonical),
);

/// `{:ok, bytes}` or `:error`, and the call's native peak.
fn b64_decode<'a>(env: Env<'a>, b64: Binary<'a>) -> NifResult<(Term<'a>, usize)> {
    use base64::Engine;
    let mut out = OwnedBinary::new(base64::decoded_len_estimate(b64.len())).ok_or(Error::BadArg)?;
    let term = match B64.decode_slice(b64.as_slice(), out.as_mut_slice()) {
        Ok(n) => {
            out.realloc_or_copy(n);
            (rustler::types::atom::ok(), out.release(env)).encode(env)
        }
        Err(_) => rustler::types::atom::error().encode(env),
    };
    Ok((term, 0))
}

sized_nif!(b64_decode, b64_decode_nif, b64_decode_dirty_nif, <'a>(env, b64: Binary<'a>) [b64] -> NifResult<(Term<'a>, usize)>);

/// `Base.encode64/1`, padded, and the call's native peak.
fn b64_encode<'a>(env: Env<'a>, bytes: Binary<'a>) -> NifResult<(Binary<'a>, usize)> {
    use base64::Engine;
    let len = base64::encoded_len(bytes.len(), true).ok_or(Error::BadArg)?;
    let mut out = NewBinary::new(env, len);
    B64.encode_slice(bytes.as_slice(), out.as_mut_slice())
        .map_err(|_| Error::BadArg)?;
    Ok((out.into(), 0))
}

sized_nif!(b64_encode, b64_encode_nif, b64_encode_dirty_nif, <'a>(env, bytes: Binary<'a>) [bytes] -> NifResult<(Binary<'a>, usize)>);

/// `chunk/6`'s title: a binary (the caller's), or `{:derive, fallback}`
/// (`chunker::Title::Derive`: the note's own, read off the chunk parse).
enum TitleArg {
    Given(String),
    Derive(String),
}

impl<'a> Decoder<'a> for TitleArg {
    fn decode(term: Term<'a>) -> NifResult<Self> {
        if let Ok(title) = term.decode::<String>() {
            return Ok(TitleArg::Given(title));
        }
        match term.decode::<(Atom, String)>()? {
            (tag, fallback) if tag == derive() => Ok(TitleArg::Derive(fallback)),
            _ => Err(Error::BadArg),
        }
    }
}

impl TitleArg {
    fn as_title(&self) -> chunker::Title<'_> {
        match self {
            TitleArg::Given(t) => chunker::Title::Given(t),
            TitleArg::Derive(f) => chunker::Title::Derive(f),
        }
    }
}

/// `Engram.Parsers.Markdown.parse/2`'s chunks (positions are assigned in
/// Elixir), and the call's native peak.
fn chunk<'a>(
    env: Env<'a>,
    content: &str,
    folder: &str,
    title: TitleArg,
    aliases: Vec<String>,
    lead: Option<String>,
    layout: chunker::Layout,
) -> (Vec<Term<'a>>, usize) {
    memory::measured(|| {
        let mut out = Terms::new(env);
        chunker::each_chunk(
            content,
            folder,
            title.as_title(),
            &aliases,
            lead.as_deref(),
            layout,
            &mut out,
        );
        out.out
    })
}

/// Chunks encoded as they come, so Rust never holds them all. Terms a
/// cleared first pass made stay on the env until the call returns: at most
/// `budget` chunks, what a note just under it returns anyway.
struct Terms<'a> {
    env: Env<'a>,
    out: Vec<Term<'a>>,
    cleared: bool,
}

impl<'a> Terms<'a> {
    fn new(env: Env<'a>) -> Self {
        Terms {
            env,
            out: Vec::new(),
            cleared: false,
        }
    }
}

impl chunker::Sink for Terms<'_> {
    fn push(&mut self, c: chunker::Chunk) {
        self.out.push(c.encode(self.env))
    }
    fn clear(&mut self) {
        self.out.clear();
        self.cleared = true;
    }
}

/// A large note's chunking, resumed by `chunk_step_nif` one heading segment
/// (64 KB) per call, so one note never holds the dirty CPU scheduler (prod
/// has one) for its whole run: 4.5 MB of heading tree held it for 8 s.
pub struct ChunkJob(std::sync::Mutex<chunker::Job<'static>>);

#[rustler::resource_impl]
impl rustler::Resource for ChunkJob {}

/// Segments per `chunk_step_nif` call.
const STEP_SEGMENTS: usize = 1;

/// `{job, peak}` for `chunk/6`'s arguments. Dirty: it copies the body.
#[rustler::nif(schedule = "DirtyCpu")]
fn chunk_job_nif(
    content: &str,
    folder: &str,
    title: TitleArg,
    aliases: Vec<String>,
    lead: Option<String>,
    layout: chunker::Layout,
) -> (ResourceArc<ChunkJob>, usize) {
    memory::measured(|| {
        let job = chunker::Job::new(
            content,
            folder,
            title.as_title(),
            &aliases,
            lead.as_deref(),
            layout,
        );
        ResourceArc::new(ChunkJob(std::sync::Mutex::new(job.into_owned())))
    })
}

/// `{done, cleared, chunks}`.
type Step<'a> = (bool, bool, Vec<Term<'a>>);

/// `{{done, cleared, chunks}, peak}`: the next segment's chunks. `cleared`:
/// the body passed its budget, so the chunks of every earlier step are
/// dropped (it is chunked again, coalesced). Raises once a step panicked.
#[rustler::nif(schedule = "DirtyCpu")]
fn chunk_step_nif<'a>(env: Env<'a>, job: ResourceArc<ChunkJob>) -> NifResult<(Step<'a>, usize)> {
    let mut job = job
        .0
        .lock()
        .map_err(|_| Error::RaiseAtom("chunk_job_poisoned"))?;
    let ((done, terms), peak) = memory::measured(|| {
        let mut terms = Terms::new(env);
        let done = job.step(&mut terms, STEP_SEGMENTS);
        (done, terms)
    });
    Ok(((done, terms.cleared, terms.out), peak))
}

sized_nif!(chunk, chunk_nif, chunk_dirty_nif, <'a>(env, content: &str, folder: &str, title: TitleArg, aliases: Vec<String>, lead: Option<String>, layout: chunker::Layout) [content, folder, title, aliases, lead, layout] -> (Vec<Term<'a>>, usize));

/// `Frontmatter.split/1` as offsets: nil, or {block_start, block_end,
/// body_start, add_newline}, with the native peak. Takes raw bytes: invalid
/// UTF-8 splits as the Elixir regexes did.
/// Bytes the inline split reads. The scan runs line by line to the closing
/// fence, so an opened fence that never closes reads the whole note (1 MiB of
/// short lines is ~1M steps); past this the inline variant hands off.
const INLINE_FENCE_SCAN: usize = 16_384;

/// `frontmatter::split` reading at most `budget` bytes: None when the answer
/// needs more. A note without a leading fence answers at once at any size.
fn split_within(s: &[u8], budget: usize) -> Option<frontmatter::Split> {
    if s.len() <= budget {
        return Some(frontmatter::split(s));
    }
    // An opening fence is up to 5 bytes (`---\r\n`): less cannot tell.
    if budget < 5 {
        return None;
    }
    let head = &s[..budget];
    match frontmatter::split(head) {
        // The closing line ended (its newline) inside `head`, so the full
        // text gives the same answer; a close at `head`'s end could be a
        // longer line in the full text.
        Some(r) if r.2 < budget => Some(Some(r)),
        // No opening fence: none in the full text either.
        None if !head.starts_with(b"---\n") && !head.starts_with(b"---\r\n") => Some(None),
        _ => None,
    }
}

// The split pair is written out, not `sized_nif!`: the inline one has a scan
// budget and answers `:reschedule` past it (the envelope_open pattern).
#[rustler::nif]
fn frontmatter_split_nif<'a>(env: Env<'a>, content: Binary<'a>) -> (Term<'a>, usize) {
    memory::measured(
        || match split_within(content.as_slice(), INLINE_FENCE_SCAN) {
            Some(split) => split.encode(env),
            None => reschedule().encode(env),
        },
    )
}

/// `Frontmatter.split/1` as offsets with no budget, and the native peak.
#[rustler::nif(schedule = "DirtyCpu")]
fn frontmatter_split_dirty_nif(content: Binary) -> (frontmatter::Split, usize) {
    memory::measured(|| frontmatter::split(content.as_slice()))
}

/// `Frontmatter.parse/1`'s common case: `[{key, json}]` in source order, or
/// nil (YamlElixir decides), with the native peak.
fn frontmatter_parse(block: &str) -> (Option<Vec<(String, String)>>, usize) {
    memory::measured(|| yaml::parse(block))
}

sized_nif!(frontmatter_parse, frontmatter_parse_nif, frontmatter_parse_dirty_nif, (block: &str) [block] -> (Option<Vec<(String, String)>>, usize));

/// `Frontmatter.emit/3`: the canonical YAML block
/// (`engram_core::frontmatter_emit`) for the key order, the good keys' JSON
/// values and the degraded keys' raw spans, and the native peak. Invalid
/// UTF-8 is read lossily (one U+FFFD per bad sequence): CRDT strings are
/// valid by construction, so only a hand-built term can carry it.
fn frontmatter_emit<'a>(
    _env: Env<'a>,
    order: Vec<Binary<'a>>,
    values: Vec<(Binary<'a>, Binary<'a>)>,
    raws: Vec<(Binary<'a>, Binary<'a>)>,
) -> (String, usize) {
    use std::borrow::Cow;
    use std::collections::HashMap;

    fn text<'b>(b: &'b Binary) -> Cow<'b, str> {
        String::from_utf8_lossy(b.as_slice())
    }

    // Ymlr's input was an Elixir map: one value per key.
    fn by_key<'b>(list: &'b [(Binary, Binary)]) -> HashMap<Cow<'b, str>, Cow<'b, str>> {
        list.iter().map(|(k, v)| (text(k), text(v))).collect()
    }

    memory::measured(|| {
        let order: Vec<Cow<str>> = order.iter().map(text).collect();
        let order: Vec<&str> = order.iter().map(|k| k.as_ref()).collect();
        let (values, raws) = (by_key(&values), by_key(&raws));
        engram_core::frontmatter_emit::emit(
            &order,
            |k| values.get(k).map(|v| v.as_ref()),
            |k| raws.get(k).map(|v| v.as_ref()),
        )
    })
}

sized_nif!(frontmatter_emit, frontmatter_emit_nif, frontmatter_emit_dirty_nif, <'a>(env, order: Vec<Binary<'a>>, values: Vec<(Binary<'a>, Binary<'a>)>, raws: Vec<(Binary<'a>, Binary<'a>)>) [order, values, raws] -> (String, usize));

/// `CrdtBridge.diff_into_text/2`'s span, and the peak (zero: no allocation).
fn text_diff(current: &str, incoming: &str) -> ((usize, usize, usize, usize), usize) {
    memory::measured(|| text_diff::diff(current, incoming))
}

sized_nif!(text_diff, text_diff_nif, text_diff_dirty_nif, (current: &str, incoming: &str) [current, incoming] -> ((usize, usize, usize, usize), usize));

/// `Rewriter.apply_edits!/3`'s UTF-16 offsets: one per byte offset (sorted,
/// each on a char boundary), in one pass, and the peak. Raises otherwise.
fn utf16_offsets(text: &str, at: Vec<usize>) -> NifResult<(Vec<usize>, usize)> {
    let (out, peak) = memory::measured(|| text_diff::utf16_offsets(text, &at));
    Ok((out.ok_or(Error::BadArg)?, peak))
}

sized_nif!(utf16_offsets, utf16_offsets_nif, utf16_offsets_dirty_nif, (text: &str, at: Vec<usize>) [text, at] -> NifResult<(Vec<usize>, usize)>);

/// `Engram.Notes.SeenEdits`' byte offsets: one per UTF-16 offset (sorted), in
/// one pass, and the peak. nil when one is not in the text: they come from a
/// client's update.
fn utf8_offsets(text: &str, at: Vec<usize>) -> (Option<Vec<usize>>, usize) {
    memory::measured(|| text_diff::utf8_offsets(text, &at))
}

sized_nif!(utf8_offsets, utf8_offsets_nif, utf8_offsets_dirty_nif, (text: &str, at: Vec<usize>) [text, at] -> (Option<Vec<usize>>, usize));

/// `Engram.KeywordIndex.LangDetect`: `{stemmer code or nil, top
/// confidence, gen 2 stemmer code}` for a note or query (lang_detect.rs
/// `detect_gens`, reading at most its first `SAMPLE_CHARS` characters), and
/// the peak. Always dirty: a sample takes
/// up to milliseconds, and the first call loads the models (tens of MB).
#[rustler::nif(schedule = "DirtyCpu")]
fn lang_detect_nif(env: Env, text: Binary) -> NifResult<(Option<Atom>, f64, Atom, usize)> {
    let (((code, confidence), vnext), peak) =
        memory::measured(|| lang_detect::detect_gens(text.as_slice()));
    let code = code.map(|c| Atom::from_str(env, c)).transpose()?;
    Ok((code, confidence, Atom::from_str(env, vnext)?, peak))
}

/// `Engram.MCP.Sections`' view of a note, from the note as stored:
/// `{headings, explained_lines, safe_ranges}` (see outline.rs), or nil when
/// it has more than `outline::MAX_ITEMS` of them; and the peak. Raises on a
/// sourcepos outside the text, as the Elixir version did. Always dirty:
/// comrak takes ~10 ms on 16 KB of dense markup (a tight list, `# h` lines),
/// far past what may run on a normal scheduler, and MCP calls do not feel
/// the hop.
#[rustler::nif(schedule = "DirtyCpu")]
fn md_outline_nif(content: &str) -> NifResult<(Option<outline::Outline>, usize)> {
    let (o, peak) = memory::measured(|| outline::outline(content));
    match o {
        Ok(o) => Ok((Some(o), peak)),
        Err(outline::Refused::TooComplex) => Ok((None, peak)),
        Err(outline::Refused::BadSourcepos) => Err(Error::BadArg),
    }
}

/// `Engram.Notes.LineageAudit`: `(client, live_utf16_len, total_utf16_len)` of
/// every root insert into the root type `root`, wholly deleted ones included
/// (see yjs_lineage.rs), `None` for an update that does not decode. `update`
/// must be yrs's own fresh re-encode, never client bytes (yjs_lineage.rs says
/// why). Always dirty: an ops audit over whole stored docs.
#[rustler::nif(schedule = "DirtyCpu")]
fn yjs_root_inserts_nif(
    update: Binary,
    root: &str,
) -> (Option<Vec<yjs_lineage::RootLineage>>, usize) {
    let (r, peak) = memory::measured(|| yjs_lineage::root_inserts(update.as_slice(), root));
    (r.ok(), peak)
}

/// `CrdtPersistence.update_v1/4`: whether the update inserts text holding a
/// `\r` (see yjs_lineage.rs `inserts_cr`), `None` for one that does not decode.
/// O(update); inline for a keystroke, dirty for a whole-body seed.
fn yjs_inserts_cr(update: Binary) -> (Option<bool>, usize) {
    memory::measured(|| yjs_lineage::inserts_cr(update.as_slice()).ok())
}

sized_nif!(yjs_inserts_cr, yjs_inserts_cr_nif, yjs_inserts_cr_dirty_nif, (update: Binary) [update] -> (Option<bool>, usize));

/// `CrdtTransport.head_marker/1` and the delete fast path: the head marker of
/// a v1 state vector, clients sorted (see state_vector.rs), `None` for one
/// that does not decode. Any bytes: a client's vector is checked here.
fn yjs_sv_head(sv: Binary) -> (Option<String>, usize) {
    memory::measured(|| state_vector::head(sv.as_slice()))
}

sized_nif!(yjs_sv_head, yjs_sv_head_nif, yjs_sv_head_dirty_nif, (sv: Binary) [sv] -> (Option<String>, usize));

/// `CrdtTransport.safe_wire_frame?/1`: whether a client's y-protocols frame
/// is safe to hand to y_ex (see yjs_bounds.rs). O(frame), no allocation.
fn yjs_frame_ok(frame: Binary) -> (bool, usize) {
    memory::measured(|| yjs_bounds::frame_ok(frame.as_slice()))
}

sized_nif!(yjs_frame_ok, yjs_frame_ok_nif, yjs_frame_ok_dirty_nif, (frame: Binary) [frame] -> (bool, usize));

/// `CrdtTransport.plausible_state_vector?/1`: whether a client's state
/// vector claims no more clients than its bytes can hold.
fn yjs_sv_ok(sv: Binary) -> (bool, usize) {
    memory::measured(|| yjs_bounds::sv_ok(sv.as_slice()))
}

sized_nif!(yjs_sv_ok, yjs_sv_ok_nif, yjs_sv_ok_dirty_nif, (sv: Binary) [sv] -> (bool, usize));

/// `Engram.Native.crdt_text/2`'s answer (see crdt_text.rs): `{:text, text}`,
/// `{:parts, body, order, values, raws}`, `:fallback` (project through Yex),
/// or `:unsafe` / `:undecodable` (no doc was built).
#[derive(rustler::NifTaggedEnum)]
enum CrdtText {
    Text(String),
    Parts(
        String,
        Vec<String>,
        HashMap<String, String>,
        HashMap<String, String>,
    ),
    Fallback,
    Unsafe,
    Undecodable,
}

/// The text of a stored CRDT state plus its update-log tail, the doc's
/// client count, the count of skipped tail rows, and the peak. Every input is bounds-walked first, so tail
/// rows (client bytes) are safe here. O(state + tail).
fn crdt_text_of(state: Option<Binary>, tail: Vec<Binary>) -> ((CrdtText, usize, usize), usize) {
    memory::measured(|| {
        let tail: Vec<&[u8]> = tail.iter().map(|b| b.as_slice()).collect();
        match crdt_text::derive(state.as_ref().map(|b| b.as_slice()), &tail) {
            Ok(crdt_text::Decoded {
                derived,
                clients,
                skipped,
            }) => {
                let out = match derived {
                    crdt_text::Derived::Text(t) => CrdtText::Text(t),
                    crdt_text::Derived::Parts {
                        body,
                        order,
                        values,
                        raws,
                    } => CrdtText::Parts(body, order, values, raws),
                    crdt_text::Derived::Fallback => CrdtText::Fallback,
                };
                (out, clients, skipped)
            }
            Err(crdt_text::Refused::Unsafe) => (CrdtText::Unsafe, 0, 0),
            Err(crdt_text::Refused::Undecodable) => (CrdtText::Undecodable, 0, 0),
        }
    })
}

sized_nif!(crdt_text_of, crdt_text_nif, crdt_text_dirty_nif, (state: Option<Binary>, tail: Vec<Binary>) [state, tail] -> ((CrdtText, usize, usize), usize));

rustler::atoms! { none, zstd, auto, reschedule, derive, v2, too_many_values }

fn envelope_mode(mode: Atom) -> NifResult<envelope::Mode> {
    match mode {
        m if m == none() => Ok(envelope::Mode::None),
        m if m == zstd() => Ok(envelope::Mode::Zstd),
        m if m == auto() => Ok(envelope::Mode::Auto),
        _ => Err(Error::BadArg),
    }
}

/// `{ct_with_tag, nonce_field}`, or `:error` (bad key, no entropy). The
/// ciphertext was sealed straight into its BEAM binary.
fn sealed<'a>(env: Env<'a>, out: Result<(OwnedBinary, Vec<u8>), envelope::Error>) -> Term<'a> {
    match out {
        Ok((ct, nonce)) => (ct.release(env), to_binary(env, &nonce)).encode(env),
        Err(envelope::Error) => rustler::types::atom::error().encode(env),
    }
}

/// Every envelope seal (calls, input bytes at 0, 1) and open (2, 3) since
/// the library loaded, inline or dirty. `Engram.Native` skips the per-call
/// telemetry event for inline format-0 seals and every inline open, so this
/// is their only count. An open the inline NIF hands back as `:reschedule`
/// is counted once, by the dirty call that finishes it.
/// Relaxed: counters, not synchronisation.
static ENVELOPE_COUNTS: [AtomicU64; 4] = [const { AtomicU64::new(0) }; 4];

fn count_envelope(i: usize, bytes: usize) {
    ENVELOPE_COUNTS[i].fetch_add(1, Relaxed);
    ENVELOPE_COUNTS[i + 1].fetch_add(bytes as u64, Relaxed);
}

/// `{seal_calls, seal_bytes, open_calls, open_bytes}`.
#[rustler::nif]
fn envelope_counts_nif() -> (u64, u64, u64, u64) {
    let [a, b, c, d] = &ENVELOPE_COUNTS;
    (
        a.load(Relaxed),
        b.load(Relaxed),
        c.load(Relaxed),
        d.load(Relaxed),
    )
}

/// `Engram.Crypto.Envelope.encrypt/3`'s engine: optional zstd + AES-256-GCM
/// (see native/engram_core/src/envelope.rs for the formats), and the peak.
fn envelope_seal<'a>(
    env: Env<'a>,
    plain: Binary<'a>,
    key: Binary<'a>,
    aad: Binary<'a>,
    mode: Atom,
) -> NifResult<(Term<'a>, usize)> {
    let mode = envelope_mode(mode)?;
    count_envelope(0, plain.len());
    // The nonce comes from the OS here, at the edge: the core has no RNG.
    let (out, peak) = memory::measured(|| {
        let mut nonce = [0u8; envelope::NONCE];
        getrandom::fill(&mut nonce).map_err(|_| envelope::Error)?;
        envelope::seal(&plain, &key, &aad, mode, nonce, OwnedBinary::new)
    });
    Ok((sealed(env, out), peak))
}

sized_nif!(envelope_seal, envelope_seal_nif, envelope_seal_dirty_nif, <'a>(env, plain: Binary<'a>, key: Binary<'a>, aad: Binary<'a>, mode: Atom) [plain, key, aad, mode] -> NifResult<(Term<'a>, usize)>);

/// Test hook: a seal with a caller-chosen nonce, for byte-for-byte parity
/// with `:crypto`. A repeated nonce under one key breaks AES-GCM, so it is
/// compiled only with the `test-hooks` feature (dev and test configs): the
/// release NIF does not export it.
#[cfg(feature = "test-hooks")]
#[rustler::nif]
fn envelope_seal_with_nonce_nif<'a>(
    env: Env<'a>,
    plain: Binary<'a>,
    key: Binary<'a>,
    aad: Binary<'a>,
    mode: Atom,
    nonce: Binary<'a>,
) -> NifResult<(Term<'a>, usize)> {
    let mode = envelope_mode(mode)?;
    let nonce: [u8; envelope::NONCE] = nonce.as_slice().try_into().map_err(|_| Error::BadArg)?;
    let (out, peak) =
        memory::measured(|| envelope::seal(&plain, &key, &aad, mode, nonce, OwnedBinary::new));
    Ok((sealed(env, out), peak))
}

/// `Engram.Crypto.Envelope.decrypt/4`'s engine: any format; `:error` on
/// anything that does not authenticate and decode. Never raises on input.
/// `inflate_max` is the core's budget for a zstd body (see the pair below).
fn envelope_open<'a>(
    env: Env<'a>,
    ct: Binary<'a>,
    nonce: Binary<'a>,
    key: Binary<'a>,
    aad: Binary<'a>,
    inflate_max: usize,
) -> (Term<'a>, usize) {
    let (out, peak) =
        memory::measured(|| envelope::open(&ct, &nonce, &key, &aad, inflate_max, OwnedBinary::new));
    if !matches!(out, Ok(envelope::Opened::OverBudget)) {
        count_envelope(2, ct.len());
    }
    // Format 0 and raw format 1 decrypt in their BEAM binary; raw skips the
    // codec byte as a sub-binary, not a copy.
    let error = || rustler::types::atom::error().encode(env);
    let term = match out {
        Ok(envelope::Opened::InPlace(buf, 0)) => buf.release(env).encode(env),
        Ok(envelope::Opened::InPlace(buf, skip)) => {
            let buf = buf.release(env);
            match buf.make_subbinary(skip, buf.len() - skip) {
                Ok(sub) => sub.encode(env),
                Err(_) => error(),
            }
        }
        Ok(envelope::Opened::Inflated(v)) => to_binary(env, &v).encode(env),
        Ok(envelope::Opened::OverBudget) => reschedule().encode(env),
        Err(envelope::Error) => error(),
    };
    (term, peak)
}

/// `Engram.Native`'s @inline_max: the most a zstd body may inflate to on the
/// calling scheduler.
const INLINE_INFLATE_MAX: usize = 16_384;

// The open pair is written out, not `sized_nif!`: the two differ in budget.
// Inline (the caller keeps the ciphertext to 16 KB): decrypts, and inflates
// a zstd body only if its frame declares at most INLINE_INFLATE_MAX bytes,
// else returns `:reschedule` for the dirty variant (decode work is not
// bounded by ciphertext size: 1.5 KB of zstd inflated to 50 MB). The budget
// lives here, not in the caller, so no argument can lift it.

#[rustler::nif]
fn envelope_open_nif<'a>(
    env: Env<'a>,
    ct: Binary<'a>,
    nonce: Binary<'a>,
    key: Binary<'a>,
    aad: Binary<'a>,
) -> (Term<'a>, usize) {
    envelope_open(env, ct, nonce, key, aad, INLINE_INFLATE_MAX)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn envelope_open_dirty_nif<'a>(
    env: Env<'a>,
    ct: Binary<'a>,
    nonce: Binary<'a>,
    key: Binary<'a>,
    aad: Binary<'a>,
) -> (Term<'a>, usize) {
    envelope_open(env, ct, nonce, key, aad, usize::MAX)
}

// One encrypted field per row: raw 16-byte id, whether its AAD binds the id
// (`dek_version >= 2`), ciphertext, nonce field.
type FieldRow<'a> = (Binary<'a>, bool, Binary<'a>, Binary<'a>);

/// Batch `envelope_open` for one column across many rows under one key: the
/// key schedule is built once, and the AAD (`prefix <> raw id`, or empty for
/// legacy rows) is assembled here instead of per row in Elixir. `None` if
/// any row fails, matching the per-row path, which raises.
fn envelope_open_many<'a>(
    env: Env<'a>,
    key: Binary<'a>,
    prefix: Binary<'a>,
    rows: Vec<FieldRow<'a>>,
) -> (Option<Vec<Binary<'a>>>, usize) {
    let n = rows.len() as u64;
    let (out, peak) = memory::measured(|| {
        let k = envelope::OpenKey::new(&key).ok()?;
        let mut aad = Vec::with_capacity(prefix.len() + 16);
        rows.iter()
            .map(|(id, bind, ct, nonce)| {
                aad.clear();
                if *bind {
                    aad.extend_from_slice(&prefix);
                    aad.extend_from_slice(id);
                }
                match k.open(ct, nonce, &aad, usize::MAX, OwnedBinary::new).ok()? {
                    envelope::Opened::InPlace(buf, skip) => {
                        let buf = buf.release(env);
                        buf.make_subbinary(skip, buf.len() - skip).ok()
                    }
                    envelope::Opened::Inflated(v) => {
                        let mut b = NewBinary::new(env, v.len());
                        b.as_mut_slice().copy_from_slice(&v);
                        Some(b.into())
                    }
                    envelope::Opened::OverBudget => None,
                }
            })
            .collect::<Option<Vec<_>>>()
    });
    ENVELOPE_COUNTS[2].fetch_add(n, Relaxed);
    (out, peak)
}

sized_nif!(envelope_open_many, envelope_open_many_nif, envelope_open_many_dirty_nif, <'a>(env, key: Binary<'a>, prefix: Binary<'a>, rows: Vec<FieldRow<'a>>) [key, prefix, rows] -> (Option<Vec<Binary<'a>>>, usize));

// One tree row: raw id, whether its AAD binds the id, name ciphertext and
// nonce, raw parent id or nil, further JSON members.
type TreeRow<'a> = (
    Binary<'a>,
    bool,
    Binary<'a>,
    Binary<'a>,
    Option<Binary<'a>>,
    Binary<'a>,
);

/// `tree_rows::encode`: `{json, skipped}` or nil, and the call's peak.
fn tree_rows<'a>(
    env: Env<'a>,
    key: Binary<'a>,
    prefix: Binary<'a>,
    label: &'a str,
    rows: Vec<TreeRow<'a>>,
) -> (Option<(Binary<'a>, usize)>, usize) {
    memory::measured(|| {
        let rows: Vec<tree_rows::Row> = rows
            .iter()
            .map(|(id, bind, ct, nonce, parent, extra)| tree_rows::Row {
                id,
                bind: *bind,
                name: (ct, nonce),
                parent: parent.as_ref().map(|p| p.as_slice()),
                extra,
            })
            .collect();
        tree_rows::encode(&key, &prefix, label, &rows).map(|(json, skipped)| {
            let mut b = NewBinary::new(env, json.len());
            b.as_mut_slice().copy_from_slice(&json);
            (b.into(), skipped)
        })
    })
}

sized_nif!(tree_rows, tree_rows_nif, tree_rows_dirty_nif, <'a>(env, key: Binary<'a>, prefix: Binary<'a>, label: &'a str, rows: Vec<TreeRow<'a>>) [key, prefix, label, rows] -> (Option<(Binary<'a>, usize)>, usize));

#[rustler::resource_impl]
impl rustler::Resource for names::NameIndex {}

// A row for the name index: the path field plus an optional title field.
type NameRow<'a> = (
    Binary<'a>,
    bool,
    Binary<'a>,
    Binary<'a>,
    Option<Binary<'a>>,
    Option<Binary<'a>>,
);

/// Builds a vault's name index; `{handle, approx_bytes}` or nil. Always
/// dirty: it decrypts the whole vault's names.
#[rustler::nif(schedule = "DirtyCpu")]
fn name_index_build_nif<'a>(
    key: Binary<'a>,
    path_prefix: Binary<'a>,
    title_prefix: Binary<'a>,
    rows: Vec<NameRow<'a>>,
) -> (Option<(ResourceArc<names::NameIndex>, usize)>, usize) {
    let (out, peak) = memory::measured(|| {
        let rows: Vec<names::Row> = rows
            .iter()
            .map(|(id, bind, pc, pn, tc, tn)| names::Row {
                id,
                bind: *bind,
                path: (pc, pn),
                title: match (tc, tn) {
                    (Some(c), Some(n)) => Some((c.as_slice(), n.as_slice())),
                    _ => None,
                },
            })
            .collect();
        names::NameIndex::build(&key, &path_prefix, &title_prefix, &rows).map(|i| {
            let bytes = i.bytes();
            (ResourceArc::new(i), bytes)
        })
    });
    (out, peak)
}

/// `{paths, total, peak}`. Dirty: a fuzzy pass over a large vault takes
/// milliseconds.
#[rustler::nif(schedule = "DirtyCpu")]
fn name_index_search_nif(
    index: ResourceArc<names::NameIndex>,
    query: &str,
    limit: usize,
) -> (Vec<String>, usize, usize) {
    let ((hits, total), peak) = memory::measured(|| index.search(query, limit));
    (hits, total, peak)
}

// Patches take the write lock, which waits out any running search. Dirty, so
// that wait never parks a normal scheduler (prod runs exactly one).
#[rustler::nif(schedule = "DirtyCpu")]
fn name_index_put_nif(
    index: ResourceArc<names::NameIndex>,
    id: Binary,
    path: &str,
    title: &str,
) -> bool {
    index.put(&id, path, title)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn name_index_delete_nif(index: ResourceArc<names::NameIndex>, id: Binary, path: &str) -> Atom {
    index.delete(&id, path);
    rustler::types::atom::ok()
}

/// Ordered `{put?, raw_id, path, title}` events; one call per drained burst.
#[rustler::nif(schedule = "DirtyCpu")]
fn name_index_patch_nif(
    index: ResourceArc<names::NameIndex>,
    events: Vec<(bool, Binary, String, String)>,
) -> Atom {
    let events: Vec<(bool, &[u8], &str, &str)> = events
        .iter()
        .map(|(p, id, path, title)| (*p, id.as_slice(), path.as_str(), title.as_str()))
        .collect();
    index.patch(&events);
    rustler::types::atom::ok()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn name_index_bytes_nif(index: ResourceArc<names::NameIndex>) -> usize {
    index.bytes()
}

// ---- Attachment format v2 segments (native/engram_core/src/segment.rs) ----

fn upload_id(raw: &Binary) -> NifResult<[u8; segment::UPLOAD_ID]> {
    raw.as_slice().try_into().map_err(|_| Error::BadArg)
}

/// `Engram.Attachments.SegmentedCipher.seal_segment/5`'s engine:
/// `nonce || ct || tag` sealed straight into its BEAM binary, or `:error`
/// (bad key, index not below count, no entropy).
fn segment_seal<'a>(
    env: Env<'a>,
    plain: Binary<'a>,
    key: Binary<'a>,
    upload: Binary<'a>,
    index: u32,
    count: u32,
) -> NifResult<(Term<'a>, usize)> {
    let upload = upload_id(&upload)?;
    count_envelope(0, plain.len());
    // The nonce comes from the OS here, at the edge: the core has no RNG.
    let (out, peak) = memory::measured(|| {
        let mut nonce = [0u8; envelope::NONCE];
        getrandom::fill(&mut nonce).map_err(|_| envelope::Error)?;
        segment::seal(&plain, &key, &upload, index, count, nonce, OwnedBinary::new)
    });
    Ok((released(env, out), peak))
}

sized_nif!(segment_seal, segment_seal_nif, segment_seal_dirty_nif, <'a>(env, plain: Binary<'a>, key: Binary<'a>, upload: Binary<'a>, index: u32, count: u32) [plain, key, upload, index, count] -> NifResult<(Term<'a>, usize)>);

/// Test hook: `segment_seal` with a caller-chosen nonce, for byte parity
/// with the golden vectors. `test-hooks` only, like the envelope one.
#[cfg(feature = "test-hooks")]
#[rustler::nif]
fn segment_seal_with_nonce_nif<'a>(
    env: Env<'a>,
    plain: Binary<'a>,
    key: Binary<'a>,
    upload: Binary<'a>,
    index: u32,
    count: u32,
    nonce: Binary<'a>,
) -> NifResult<Term<'a>> {
    let upload = upload_id(&upload)?;
    let nonce: [u8; envelope::NONCE] = nonce.as_slice().try_into().map_err(|_| Error::BadArg)?;
    let out = segment::seal(&plain, &key, &upload, index, count, nonce, OwnedBinary::new);
    Ok(released(env, out))
}

/// `SegmentedCipher.open_segment/5`'s engine: the plaintext, or `:error` on
/// anything that does not authenticate as segment `index` of `count` of
/// this upload. Never raises on input bytes.
fn segment_open<'a>(
    env: Env<'a>,
    sealed: Binary<'a>,
    key: Binary<'a>,
    upload: Binary<'a>,
    index: u32,
    count: u32,
) -> NifResult<(Term<'a>, usize)> {
    let upload = upload_id(&upload)?;
    count_envelope(2, sealed.len());
    let (out, peak) =
        memory::measured(|| segment::open(&sealed, &key, &upload, index, count, OwnedBinary::new));
    Ok((released(env, out), peak))
}

sized_nif!(segment_open, segment_open_nif, segment_open_dirty_nif, <'a>(env, sealed: Binary<'a>, key: Binary<'a>, upload: Binary<'a>, index: u32, count: u32) [sealed, key, upload, index, count] -> NifResult<(Term<'a>, usize)>);

fn released<'a>(env: Env<'a>, out: Result<OwnedBinary, envelope::Error>) -> Term<'a> {
    match out {
        Ok(bin) => bin.release(env).encode(env),
        Err(envelope::Error) => rustler::types::atom::error().encode(env),
    }
}

/// `{part_size, count}` for a new upload of `size` bytes under the
/// part-size rule, or `:error` past `segment::Layout::max_size`.
#[rustler::nif]
fn segment_layout_nif(size: u64) -> Option<(u64, u32)> {
    segment::Layout::for_size(size)
        .ok()
        .map(|l| (l.part_size(), l.count()))
}

/// Segment `index` of a stored `size`-byte file written at `part_size`:
/// `{sealed_offset, sealed_len, plain_len}`, or nil past the last segment.
#[rustler::nif]
fn segment_range_nif(size: u64, part_size: u64, index: u32) -> Option<(u64, u64, u64)> {
    let l = segment::Layout::new(size, part_size).ok()?;
    Some((
        l.sealed_offset(index)?,
        l.sealed_len(index)?,
        l.plain_len(index)?,
    ))
}

/// The segments plaintext bytes `first..=last` of a stored file touch, as
/// `[{index, lo, hi}]` (bytes `lo..=hi` of each segment's plaintext), or nil
/// unless `first <= last < size`. At most `MAX_PARTS` entries.
#[rustler::nif]
fn segment_slices_nif(
    size: u64,
    part_size: u64,
    first: u64,
    last: u64,
) -> Option<Vec<(u32, u64, u64)>> {
    let l = segment::Layout::new(size, part_size).ok()?;
    Some(l.slices(first, last).ok()?.collect())
}

/// `{overhead, part_size, max_size}`: the format's per-segment overhead,
/// the part size new uploads use (advertised to clients) and the largest
/// file the part-size rule accepts.
#[rustler::nif]
fn segment_limits_nif() -> (usize, u64, u64) {
    (
        segment::OVERHEAD,
        segment::PART_SIZE,
        segment::Layout::max_size(),
    )
}

/// The v2 plaintext digest, fed a file's bytes in order across calls.
pub struct DigestState(std::sync::Mutex<Option<segment::Digest>>);

#[rustler::resource_impl]
impl rustler::Resource for DigestState {}

#[rustler::nif]
fn segment_digest_new_nif() -> ResourceArc<DigestState> {
    ResourceArc::new(DigestState(std::sync::Mutex::new(Some(
        segment::Digest::new(),
    ))))
}

/// `:ok`, or `:error` once finished, and the peak. SHA-256 runs at
/// hundreds of MB/s, so `Engram.Native` sends big pieces dirty.
fn segment_digest_update(state: ResourceArc<DigestState>, bytes: Binary) -> (Atom, usize) {
    memory::measured(
        || match state.0.lock().ok().as_deref_mut().and_then(Option::as_mut) {
            Some(d) => {
                d.update(&bytes);
                rustler::types::atom::ok()
            }
            None => rustler::types::atom::error(),
        },
    )
}

sized_nif!(segment_digest_update, segment_digest_update_nif, segment_digest_update_dirty_nif, (state: ResourceArc<DigestState>, bytes: Binary) [state, bytes] -> (Atom, usize));

/// The 32-byte digest; nil if already finished.
#[rustler::nif]
fn segment_digest_finish_nif<'a>(
    env: Env<'a>,
    state: ResourceArc<DigestState>,
) -> Option<Binary<'a>> {
    let d = state.0.lock().ok()?.take()?;
    let out = d.finish().ok()?;
    Some(to_binary(env, &out))
}

/// The v2 plaintext digest from its chunks' SHA-256s in order
/// (`segment::of_chunk_hashes`), or nil when one is not 32 bytes. A staged
/// upload's parts are its digest chunks, so the server derives the digest
/// from the per-part SHA-256 values S3 reports. Inline: at most 10,000
/// hashes (320 KB of SHA-256 input).
#[rustler::nif]
fn segment_digest_of_chunk_hashes_nif<'a>(
    env: Env<'a>,
    hashes: Vec<Binary<'a>>,
) -> Option<Binary<'a>> {
    let hashes: Vec<[u8; 32]> = hashes
        .iter()
        .map(|h| h.as_slice().try_into().ok())
        .collect::<Option<_>>()?;
    let out = segment::of_chunk_hashes(&hashes).ok()?;
    Some(to_binary(env, &out))
}

// ---- Attachment format v3 (native/engram_core/src/segment/v3.rs) ----

/// `Engram.Native.segment_seal_v3/5`'s engine: segment `index` of `count`,
/// compressed (the envelope's codec choice and the ratio cap) and sealed as
/// `nonce || ct || tag`, or `:error`. The server writes no v3 objects in
/// production (direct uploads seal on the client); tests and tools do.
fn segment_seal_v3<'a>(
    env: Env<'a>,
    plain: Binary<'a>,
    key: Binary<'a>,
    upload: Binary<'a>,
    index: u32,
    count: u32,
) -> NifResult<(Term<'a>, usize)> {
    let upload = upload_id(&upload)?;
    count_envelope(0, plain.len());
    let (out, peak) = memory::measured(|| {
        let mut nonce = [0u8; envelope::NONCE];
        getrandom::fill(&mut nonce).map_err(|_| envelope::Error)?;
        segment::seal_v3(&plain, &key, &upload, index, count, nonce, OwnedBinary::new)
    });
    Ok((released(env, out), peak))
}

sized_nif!(segment_seal_v3, segment_seal_v3_nif, segment_seal_v3_dirty_nif, <'a>(env, plain: Binary<'a>, key: Binary<'a>, upload: Binary<'a>, index: u32, count: u32) [plain, key, upload, index, count] -> NifResult<(Term<'a>, usize)>);

/// Test hook: `segment_seal_v3` with a caller-chosen nonce, for byte parity
/// with the golden vectors.
#[cfg(feature = "test-hooks")]
#[rustler::nif(schedule = "DirtyCpu")]
fn segment_seal_v3_with_nonce_nif<'a>(
    env: Env<'a>,
    plain: Binary<'a>,
    key: Binary<'a>,
    upload: Binary<'a>,
    index: u32,
    count: u32,
    nonce: Binary<'a>,
) -> NifResult<Term<'a>> {
    let upload = upload_id(&upload)?;
    let nonce: [u8; envelope::NONCE] = nonce.as_slice().try_into().map_err(|_| Error::BadArg)?;
    let out = segment::seal_v3(&plain, &key, &upload, index, count, nonce, OwnedBinary::new);
    Ok(released(env, out))
}

/// Test hook: a v3 segment around ANY body (`codec || payload`, unchecked)
/// under the right key and AAD, for hostile-segment tests (bombs, swapped
/// codecs): what only a key holder could write.
#[cfg(feature = "test-hooks")]
#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn segment_seal_v3_body_nif<'a>(
    env: Env<'a>,
    body: Binary<'a>,
    key: Binary<'a>,
    upload: Binary<'a>,
    index: u32,
    count: u32,
    plain_len: u64,
    nonce: Binary<'a>,
) -> NifResult<Term<'a>> {
    let upload = upload_id(&upload)?;
    let nonce: [u8; envelope::NONCE] = nonce.as_slice().try_into().map_err(|_| Error::BadArg)?;
    let out = segment::seal_body_v3_unchecked(
        &body,
        &key,
        &upload,
        index,
        count,
        plain_len,
        nonce,
        OwnedBinary::new,
    );
    Ok(released(env, out))
}

/// `Engram.Native.segment_open_v3/7`'s engine: segment `index` of `count`'s
/// plaintext, exactly `plain_len` bytes, or `:error`. `sealed_len` is the
/// segment index's entry: any other length, or one under the ratio-cap
/// floor, is refused before decrypting. Never raises on input bytes.
/// `lens` is `{plain_len, sealed_len}` (one tuple keeps the NIF at 7 args).
fn segment_open_v3<'a>(
    env: Env<'a>,
    sealed: Binary<'a>,
    key: Binary<'a>,
    upload: Binary<'a>,
    index: u32,
    count: u32,
    lens: (u64, u64),
) -> NifResult<(Term<'a>, usize)> {
    let (plain_len, sealed_len) = lens;
    let upload = upload_id(&upload)?;
    count_envelope(2, sealed.len());
    let (out, peak) = memory::measured(|| {
        segment::open_v3(
            &sealed,
            &key,
            &upload,
            index,
            count,
            plain_len,
            sealed_len,
            OwnedBinary::new,
        )
    });
    // Raw segments decrypt in their BEAM binary and skip the codec byte as a
    // sub-binary, not a copy; zstd ones inflate to exactly plain_len.
    let error = || rustler::types::atom::error().encode(env);
    let term = match out {
        Ok(envelope::Opened::InPlace(buf, skip)) => {
            let buf = buf.release(env);
            match buf.make_subbinary(skip, buf.len() - skip) {
                Ok(sub) => sub.encode(env),
                Err(_) => error(),
            }
        }
        Ok(envelope::Opened::Inflated(v)) => to_binary(env, &v).encode(env),
        Ok(envelope::Opened::OverBudget) | Err(envelope::Error) => error(),
    };
    Ok((term, peak))
}

sized_nif!(segment_open_v3, segment_open_v3_nif, segment_open_v3_dirty_nif, <'a>(env, sealed: Binary<'a>, key: Binary<'a>, upload: Binary<'a>, index: u32, count: u32, lens: (u64, u64)) [sealed, key, upload, index, count, lens] -> NifResult<(Term<'a>, usize)>);

/// The checked segment index of a new v3 upload of `size` bytes, or None:
/// one entry per segment of the plaintext layout, each between its floor
/// and its raw ceiling.
fn v3_index(size: u64, lens: Vec<u32>) -> Option<segment::Index> {
    let layout = segment::Layout::for_size(size).ok()?;
    segment::Index::new(&layout, lens).ok()
}

/// `{[{n, first_seg, last_seg, len}], sealed_size}`: the server's part plan
/// for a v3 upload of `size` bytes with these sealed segment lengths, or
/// nil if they do not fit the layout. Linear in the count (at most
/// `MAX_PARTS`).
type PlanV3 = (Vec<(u32, u32, u32, u64)>, u64);

#[rustler::nif]
fn segment_plan_v3_nif(size: u64, lens: Vec<u32>) -> Option<PlanV3> {
    let index = v3_index(size, lens)?;
    let parts = segment::Packer::plan(&index)
        .into_iter()
        .map(|p| (p.n, p.first, p.last, p.len))
        .collect();
    Some((parts, index.total()))
}

/// The sealed segment index (`nonce || ct || tag`) of a v3 upload, under
/// the file key, or `:error` (lengths that do not fit, bad key, no entropy).
#[rustler::nif]
fn segment_index_seal_nif<'a>(
    env: Env<'a>,
    lens: Vec<u32>,
    key: Binary<'a>,
    upload: Binary<'a>,
    size: u64,
) -> NifResult<Term<'a>> {
    let upload = upload_id(&upload)?;
    let out = (|| {
        let index = v3_index(size, lens).ok_or(envelope::Error)?;
        let mut nonce = [0u8; envelope::NONCE];
        getrandom::fill(&mut nonce).map_err(|_| envelope::Error)?;
        index.seal(&key, &upload, nonce)
    })();
    Ok(match out {
        Ok(sealed) => to_binary(env, &sealed).encode(env),
        Err(_) => rustler::types::atom::error().encode(env),
    })
}

/// A sealed segment index's `[{sealed_offset, sealed_len}]`, one per
/// segment of a `size`-byte file, or nil. Its length is checked before
/// decrypting and its entries against the layout after.
#[rustler::nif]
fn segment_index_open_nif(
    sealed: Binary,
    key: Binary,
    upload: Binary,
    size: u64,
) -> NifResult<Option<Vec<(u64, u64)>>> {
    let upload = upload_id(&upload)?;
    let Ok(layout) = segment::Layout::for_size(size) else {
        return Ok(None);
    };
    Ok(segment::Index::open(&layout, &sealed, &key, &upload)
        .ok()
        .map(|index| (0..index.count()).filter_map(|i| index.range(i)).collect()))
}

/// `segment::Packer::closes`: whether a v3 part holding `len` sealed bytes
/// closes after its latest segment (`is_last`: the file's last segment).
#[rustler::nif]
fn segment_part_closes_v3_nif(len: u64, is_last: bool) -> bool {
    segment::Packer::closes(len, is_last)
}

/// `{overhead, r_max, part_min, part_max, max_segments}` of format v3.
#[rustler::nif]
fn segment_limits_v3_nif() -> (usize, u64, u64, u64, u32) {
    (
        segment::OVERHEAD_V3,
        segment::R_MAX,
        segment::PART_MIN,
        segment::PART_MAX,
        segment::MAX_PARTS,
    )
}

rustler::init!("Elixir.Engram.Native");

#[cfg(test)]
mod tests {
    use super::*;
    use sha2::Digest;

    const KEY: [u8; 32] = [7; 32];
    const GOLDEN: &str = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/src/testdata/keyword_encode_golden.json"
    );

    /// The tokenizer golden set's texts, plus shapes it lacks: repeated
    /// words (tf > 1, stems shared with raw words), a word past the stem
    /// limit, CJK beside Latin, zalgo, NFKC-relevant forms, and two long
    /// generated notes (one ASCII, one not) so the memo is exercised.
    pub(crate) fn corpus() -> Vec<String> {
        let golden: serde_json::Value = serde_json::from_str(include_str!(
            "../../../test/support/fixtures/keyword_tokens_golden.json"
        ))
        .unwrap();
        let mut texts: Vec<String> = golden
            .as_array()
            .unwrap()
            .iter()
            .map(|c| c["text"].as_str().unwrap().to_string())
            .collect();
        texts.sort();
        texts.dedup();
        texts.extend(
            [
                "the the the running runs ran run RUNNING Running run",
                "Läuft läuft LAUFEN laufen gelaufen läuft",
                "東京abc東京タワーtokyo running 東 京 한국어한국어",
                "ẑ̷͎a̴l̸g̵o̶ zalgo İstanbul istanbul",
                "ﬁ ① Ｆｕｌｌｗｉｄｔｈ ｶﾀｶﾅ ㎏ Ⅻ",
                "snake_case_word 3.14159 x_y_z __init__ \r\nline\ttab",
                "Σίσυφος ΣΊΣΥΦΟΣ σίσυφος Москва МОСКВА москва",
            ]
            .map(String::from),
        );
        texts.push(format!("{} short", "a".repeat(70)));
        texts.push(
            (0..3_000)
                .map(|i| format!("word{} running{} the ", i % 97, i % 13))
                .collect(),
        );
        texts.push(
            (0..2_000)
                .map(|i| format!("Ζωή{} жизнь{} Straße{} ", i % 31, i % 7, i % 5))
                .collect(),
        );
        texts
    }

    fn configs() -> [(&'static str, Bm25); 2] {
        [
            (
                "b0.75",
                Bm25 {
                    avgdl: 50.0,
                    b: 0.75,
                    cap: None,
                    feed: false,
                    v2: false,
                },
            ),
            (
                "b0.4cap3",
                Bm25 {
                    avgdl: 7.5,
                    b: 0.4,
                    cap: Some(3.0),
                    feed: false,
                    v2: false,
                },
            ),
        ]
    }

    /// Per (language, BM25 config), the SHA-256 of every document's packed
    /// output (indices bytes, values bytes, doc_len), encoded as one batch.
    /// Shapes hashed under their own `|edge` keys, so adding them changed no
    /// `corpus()` entry: an empty text and a ~1.2 MB mixed-script note.
    fn edge_cases() -> Vec<String> {
        let big = (0..60_000)
            .map(|i| {
                let w = ["running", "東京タワー", "Σίσυφος", "données"][i % 4];
                format!("w{} Läuft {w} ", i % 1009)
            })
            .collect();
        vec![String::new(), big]
    }

    fn digests() -> std::collections::BTreeMap<String, String> {
        let langs = std::iter::once(None).chain(tokenizer::LANGUAGES.iter().map(|l| Some(*l)));
        let mut out = std::collections::BTreeMap::new();
        for lang in langs {
            for (name, bm25) in configs() {
                for (suffix, texts) in [("", corpus()), ("|edge", edge_cases())] {
                    let mut h = Sha256::new();
                    for (i, v, n, _) in encode_batch(&texts, &KEY, bm25, lang) {
                        h.update((i.len() as u64).to_le_bytes());
                        h.update(&i);
                        h.update(&v);
                        h.update((n as u64).to_le_bytes());
                    }
                    let hex: String = h.finalize().iter().map(|b| format!("{b:02x}")).collect();
                    out.insert(format!("{}|{name}{suffix}", lang.unwrap_or("none")), hex);
                }
            }
        }
        out
    }

    fn encode_batch(texts: &[String], key: &[u8], bm25: Bm25, lang: Option<&str>) -> Vec<Encoded> {
        let mut out = Vec::new();
        let texts = texts.iter().map(|t| t.as_bytes());
        encode_run(texts, &keyed(key), bm25, lang, |e| out.push(e));
        out
    }

    // The budgeted split answers exactly as the full scan, or hands off.
    #[test]
    fn split_within_equals_split_or_hands_off() {
        let short_lines = "---\n".to_string() + &"a: 1\n".repeat(50_000);
        let cases = [
            "plain note\n".repeat(10_000),
            "---\ntitle: x\n---\n".to_string() + &"body\n".repeat(10_000),
            short_lines.clone(),
            short_lines.clone() + "---\nbody\n",
            "---\n".to_string() + &"x".repeat(40_000) + "\n---\n",
            "---\r\n---\r\n".to_string() + &"y".repeat(40_000),
            "---\n".to_string() + &"a\n".repeat(8_190) + "---x\n---\n",
            "---".to_string() + &"\n".repeat(30_000),
        ];
        for (i, s) in cases.iter().enumerate() {
            for budget in [5, 64, 16_384, 1 << 20] {
                if let Some(got) = split_within(s.as_bytes(), budget) {
                    assert_eq!(
                        got,
                        frontmatter::split(s.as_bytes()),
                        "case {i} budget {budget}"
                    );
                }
            }
        }
        // An unclosed fence over many short lines is handed off; a note
        // without a fence, or one closed early, is answered inline.
        assert_eq!(
            split_within(short_lines.as_bytes(), INLINE_FENCE_SCAN),
            None
        );
        assert!(split_within(cases[0].as_bytes(), INLINE_FENCE_SCAN).is_some());
        assert!(split_within(cases[1].as_bytes(), INLINE_FENCE_SCAN).is_some());
    }

    // One worker is the sequential path (no pool); more split the batch,
    // never into more runs than texts; small batches never leave the caller.
    // A pool is as big as the count it is built with.
    #[test]
    fn worker_count_follows_the_passed_value() {
        let big = PAR_MIN_BYTES;
        assert_eq!(runs_for(1, 100, 10 * big), 1);
        assert_eq!(runs_for(0, 100, 10 * big), 1);
        assert_eq!(runs_for(4, 100, 10 * big), 4);
        assert_eq!(runs_for(4, 2, 10 * big), 2);
        assert_eq!(runs_for(4, 100, big - 1), 1);
        // The pool follows the count passed now, and is reused while it
        // holds (a local slot: other tests share the global one).
        let slot = PoolSlot::new();
        let two = pool_in(&slot, 2);
        assert_eq!(two.current_num_threads(), 2);
        assert!(Arc::ptr_eq(&two, &pool_in(&slot, 2)));
        assert_eq!(pool_in(&slot, 3).current_num_threads(), 3);
        assert_eq!(pool_in(&slot, 0).current_num_threads(), 1);
    }

    // With a fixed scheduler count, batches of any size share one pool of
    // that size: only the run count follows the batch. One scheduler never
    // builds a pool.
    #[test]
    fn alternating_batches_build_the_pool_once() {
        let big = 10 * PAR_MIN_BYTES;
        let batches = [(2, big), (100, big), (3, big), (1, big), (50, 10), (7, big)];
        let slot = PoolSlot::new();
        for _ in 0..3 {
            for (texts, bytes) in batches {
                if let Some((pool, runs)) = batch_pool(&slot, 4, texts, bytes) {
                    assert_eq!(pool.current_num_threads(), 4);
                    assert_eq!(runs, texts.min(4));
                }
            }
        }
        assert_eq!(slot.builds.load(Relaxed), 1);
        let one = PoolSlot::new();
        for (texts, bytes) in batches {
            assert!(batch_pool(&one, 1, texts, bytes).is_none());
        }
        assert_eq!(one.builds.load(Relaxed), 0);
    }

    // Under 5 bytes a budget cannot see a whole opening fence: hand off.
    #[test]
    fn split_within_hands_off_a_budget_too_small_for_a_fence() {
        for s in ["---\r\n---\r\nbody", "---\n---\nbody", "plain text here"] {
            for budget in 0..5 {
                assert_eq!(split_within(s.as_bytes(), budget), None, "{s:?} {budget}");
            }
            assert_eq!(
                split_within(s.as_bytes(), 64),
                Some(frontmatter::split(s.as_bytes()))
            );
        }
    }

    // Runs on worker threads give the sequential output, in input order, for
    // any worker count, and report a peak that covers what they built.
    #[test]
    fn parallel_runs_equal_the_sequential_run() {
        let texts = corpus();
        let slices: Vec<&[u8]> = texts.iter().map(|t| t.as_bytes()).collect();
        let pool = build_pool(3);
        for lang in [None, Some("en"), Some("de")] {
            let bm25 = configs()[0].1;
            let want = encode_batch(&texts, &KEY, bm25, lang);
            for workers in [1, 2, 3, 7, slices.len() + 5] {
                let (got, peak) =
                    encode_parallel(&slices, &keyed(&KEY), bm25, lang, &pool, workers);
                assert!(got == want, "{lang:?} x{workers}");
                let bytes: usize = got.iter().map(|(i, v, _, _)| i.len() + v.len()).sum();
                assert!(peak >= bytes, "{peak} < {bytes}");
            }
        }
    }

    // Generated from the encoder BEFORE the per-word interning rewrite, so
    // every later speedup must reproduce it byte for byte. Regenerate only
    // for a deliberate output change (that is a keyword index version bump):
    // ENGRAM_REGEN_KEYWORD_GOLDEN=1 cargo test -p engram_native golden
    #[test]
    fn encode_documents_output_matches_the_golden_bytes() {
        let got = digests();
        if std::env::var_os("ENGRAM_REGEN_KEYWORD_GOLDEN").is_some() {
            std::fs::write(GOLDEN, serde_json::to_string_pretty(&got).unwrap() + "\n").unwrap();
        }
        let want: std::collections::BTreeMap<String, String> =
            serde_json::from_str(&std::fs::read_to_string(GOLDEN).unwrap()).unwrap();
        assert_eq!(
            got.len(),
            2 * (tokenizer::LANGUAGES.len() + 1) * configs().len()
        );
        for (k, v) in &want {
            assert_eq!(got.get(k), Some(v), "{k}");
        }
        assert_eq!(got, want);
    }

    // The feed column names exactly the dims the BM25 vector has, and its
    // counts add up to every token the text produced (the golden digests
    // pin `encode` itself, which now goes through the same `count_terms`).
    #[test]
    fn feed_terms_name_the_encoded_dims() {
        let k = keyed(&KEY);
        let (mut memo, mut buf) = (HashMap::new(), String::new());
        let bm25 = Bm25 {
            avgdl: 50.0,
            b: 0.75,
            cap: None,
            feed: true,
            v2: false,
        };
        for text in corpus() {
            let (idx, val, doc_len, one_pass) =
                encode(&text, &k, bm25, Some("en"), &mut memo, &mut buf);
            let (counts, n) = count_terms(&text, &k, Some("en"), &mut memo, &mut buf, None);
            assert_eq!(n, doc_len);
            // Review #13: the feed column from the sparse encode's own pass is
            // the one the feed NIF makes, and asking for it moves no sparse byte.
            assert_eq!(
                one_pass.as_deref(),
                Some(kwfeed::pack(counts.clone()).as_slice())
            );
            let plain = encode(
                &text,
                &k,
                Bm25 {
                    feed: false,
                    ..bm25
                },
                Some("en"),
                &mut memo,
                &mut buf,
            );
            assert_eq!(
                (&plain.0, &plain.1, plain.2, plain.3),
                (&idx, &val, doc_len, None)
            );
            let total: u32 = counts.iter().map(|c| c.1).sum();
            let feed = kwfeed::unpack(&kwfeed::pack(counts)).unwrap();
            let dims: Vec<u8> = feed.iter().flat_map(|p| p.0.to_le_bytes()).collect();
            assert_eq!(dims, idx, "{text:?}");
            assert_eq!(feed.iter().map(|p| p.1).sum::<u32>(), total);
            assert!(total as usize >= doc_len);
        }
    }

    // Word pairs ride the v2 feed column only: the sparse vector is byte-
    // identical with or without them, the v1 column is the v2 body section,
    // and every pair id is one a query for that phrase sends.
    #[test]
    fn v2_feed_carries_query_matching_pairs_and_moves_no_sparse_byte() {
        let k = keyed(&KEY);
        let (mut memo, mut buf) = (HashMap::new(), String::new());
        let v1 = Bm25 {
            avgdl: 50.0,
            b: 0.75,
            cap: None,
            feed: true,
            v2: false,
        };
        let v2 = Bm25 { v2: true, ..v1 };
        for text in corpus() {
            let a = encode(&text, &k, v1, Some("en"), &mut memo, &mut buf);
            let b = encode(&text, &k, v2, Some("en"), &mut memo, &mut buf);
            assert_eq!((&a.0, &a.1, a.2), (&b.0, &b.1, b.2), "{text:?}");
            let col = b.3.unwrap();
            assert_eq!(kwfeed::v1_of(&col), a.3.as_deref());
            let doc = kwfeed::decode(2, &col).unwrap();
            let want: Vec<(u32, u32)> = {
                let found = tokenizer::phrase_pairs(&text, Some("en"));
                let ids = found.iter().map(|(x, y)| (pair_dim(&k, x, y), 1));
                kwfeed::unpack(&kwfeed::pack(ids)).unwrap()
            };
            assert_eq!(doc.pairs, want, "{text:?}");
            assert!(!doc.merged);
        }
        let (_, _, _, col) = encode(
            "Running shoes for trail running",
            &k,
            v2,
            Some("en"),
            &mut memo,
            &mut buf,
        );
        let doc = kwfeed::decode(2, &col.unwrap()).unwrap();
        let (quoted, adjacent) = query_pairs(
            "\"run shoes\" for",
            &k,
            Some("en"),
            &["run shoes".to_string()],
        );
        assert_eq!(quoted, vec![pair_dim(&k, "run", "shoe")]);
        assert_eq!(adjacent, vec![pair_dim(&k, "shoe", "for")]);
        assert!(doc.pairs.iter().any(|p| p.0 == quoted[0]));
        assert!(doc.pairs.iter().any(|p| p.0 == adjacent[0]));
    }

    // A query adds at most MAX_QUERY_PAIRS pair clauses, quoted first, each
    // once; one word or none adds nothing.
    #[test]
    fn query_pairs_are_capped_distinct_and_quoted_first() {
        let k = keyed(&KEY);
        let long: String = (0..100).map(|i| format!("w{i} ")).collect();
        let (q, a) = query_pairs(&long, &k, None, &["x y".to_string()]);
        assert_eq!(q, vec![pair_dim(&k, "x", "y")]);
        assert_eq!(q.len() + a.len(), kwfeed::MAX_QUERY_PAIRS);
        assert_eq!(a[0], pair_dim(&k, "w0", "w1"));
        let (q, a) = query_pairs("a b a b", &k, None, &[]);
        assert!(q.is_empty());
        assert_eq!(a, vec![pair_dim(&k, "a", "b"), pair_dim(&k, "b", "a")]);
        let (q, a) = query_pairs("one", &k, None, &["one".to_string()]);
        assert!(q.is_empty() && a.is_empty());
        // A quoted pair is not sent again as adjacent.
        let (q, a) = query_pairs("\"a b\"", &k, None, &["a b".to_string()]);
        assert_eq!((q.len(), a.len()), (1, 0));
    }

    // A cloned keyed state gives the HMAC a fresh key setup gives, for
    // every token in turn (encode_query and the encoder share `dim`).
    #[test]
    fn dim_from_one_keyed_state_equals_a_fresh_hmac() {
        let k = keyed(&KEY);
        for t in ["", "a", "running", "東京", &"x".repeat(200)] {
            let mut fresh = Hmac::<Sha256>::new_from_slice(&KEY).unwrap();
            fresh.update(t.as_bytes());
            let out = fresh.finalize().into_bytes();
            assert_eq!(
                dim(&k, t),
                u32::from_be_bytes([out[0], out[1], out[2], out[3]])
            );
        }
    }

    /// Deterministic text: `n` bytes of `line(i)` lines.
    fn generated(n: usize, line: impl Fn(u64) -> String) -> String {
        let mut out = String::with_capacity(n + 256);
        let mut i = 0u64;
        while out.len() < n {
            out.push_str(&line(i));
            i += 1;
        }
        out
    }

    fn rng(i: u64) -> u64 {
        i.wrapping_mul(6364136223846793005)
            .wrapping_add(1442695040888963407)
            >> 33
    }

    const WORDS: [&str; 24] = [
        "the",
        "running",
        "notes",
        "vault",
        "keyword",
        "index",
        "search",
        "läuft",
        "Straße",
        "naïve",
        "embedding",
        "quickly",
        "of",
        "and",
        "système",
        "données",
        "synchronisation",
        "conflict",
        "merge",
        "Москва",
        "ζωή",
        "東京タワー",
        "data",
        "is",
    ];

    fn prose(n: usize) -> String {
        generated(n, |i| {
            let words: Vec<String> = (0..12)
                .map(|k| {
                    let r = rng(i * 12 + k);
                    // Mostly common words, a tail of rarer ones.
                    match r % 4 {
                        0 => format!("term{}", r % 5_000),
                        _ => WORDS[(r % WORDS.len() as u64) as usize].to_string(),
                    }
                })
                .collect();
            format!("{}.\n", words.join(" "))
        })
    }

    fn code(n: usize) -> String {
        generated(n, |i| {
            format!(
                "fn handler_{a}(ctx: &mut Ctx{b}, req: Request) -> Result<Response, Error> {{\n    let value_{a} = ctx.lookup(\"key_{c}\")?; // TODO {c}\n    Ok(Response::new(value_{a} + {i}))\n}}\n",
                a = rng(i) % 400,
                b = rng(i + 1) % 30,
                c = rng(i + 2) % 2_000,
            )
        })
    }

    fn markdown(n: usize) -> String {
        generated(n, |i| match i % 6 {
            0 => format!("## Section {i}\n\n"),
            1 => format!(
                "- [[Note {}]] links to #tag{} and **bold** text\n",
                i % 300,
                i % 40
            ),
            2 => format!("```elixir\ndef f{i}(x), do: x + {i}\n```\n"),
            3 => format!(
                "> quote about {} and {}\n\n",
                WORDS[(i % 24) as usize],
                rng(i) % 999
            ),
            _ => prose(160),
        })
    }

    /// 2 KB chunks at line ends, as the indexer sends them.
    fn chunks(text: &str) -> Vec<String> {
        let mut out = vec![String::new()];
        for line in text.split_inclusive('\n') {
            if out.last().unwrap().len() + line.len() > 2_048 {
                out.push(String::new());
            }
            out.last_mut().unwrap().push_str(line);
        }
        out
    }

    // Throughput and peak of encode_documents' per-document work. Not run by
    // default; compare like with like (a debug build reads ~10x slower):
    //   cargo test -p engram_native --release keyword_encode_bench -- --ignored --nocapture
    #[test]
    #[ignore]
    fn keyword_encode_bench() {
        let bm25 = configs()[0].1;
        // tokens_with_len stays dirty; these show why (the worst shape is
        // many one-letter words: a token, and a list cell, each).
        // Warm this thread's regexes and stemmers first, as a long-lived
        // scheduler thread is.
        tokenizer::tokens_with_len("warm up running ünïcode", Some("en"));
        for n in [4_096, 16_384] {
            let words = "a b c d e f g h i j ".repeat(n / 20 + 1)[..n].to_string();
            let prose_n = prose(n);
            for (shape, text) in [("short words", &words), ("prose", &prose_n)] {
                let t = std::time::Instant::now();
                let (tokens, _) = tokenizer::tokens_with_len(text, Some("en"));
                let us = t.elapsed().as_micros();
                println!(
                    "tokens_with_len {n:>6} B {shape:>11}: {us} us, {} tokens",
                    tokens.len()
                );
            }
        }
        for (name, text) in [
            ("prose 1 MiB", prose(1 << 20)),
            ("code 1 MiB", code(1 << 20)),
            ("markdown 1.4 MB", markdown(1_400_000)),
        ] {
            for (shape, texts) in [
                ("2 KB chunks", chunks(&text)),
                ("one doc", vec![text.clone()]),
            ] {
                let t = std::time::Instant::now();
                let (out, peak) = memory::measured(|| encode_batch(&texts, &KEY, bm25, Some("en")));
                let ns = t.elapsed().as_nanos() as f64 / text.len() as f64;
                assert_eq!(out.len(), texts.len());
                println!("{name:>16} {shape:>11}: {ns:8.1} ns/byte, peak {peak} bytes");
            }
            let texts = chunks(&text);
            let slices: Vec<&[u8]> = texts.iter().map(|t| t.as_bytes()).collect();
            let t = std::time::Instant::now();
            let (_, peak) =
                encode_parallel(&slices, &keyed(&KEY), bm25, Some("en"), &build_pool(4), 4);
            let ns = t.elapsed().as_nanos() as f64 / text.len() as f64;
            let shape = "chunks x4";
            println!("{name:>16} {shape:>11}: {ns:8.1} ns/byte, peak {peak} bytes (workers)");
        }
    }
}

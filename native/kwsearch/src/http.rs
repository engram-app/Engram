//! HTTPS (HTTP/1.1 keep-alive) API: POST /search, /bulk, /notes, /digest, /rebuilt,
//! GET /health, /metrics, /cursor.
//!
//! Every search needs a signed token naming the user and the vaults
//! (`token`); the body cannot widen them. `/bulk`, `/notes` and `/digest` take the user
//! from a bulk token the same way. Error bodies are fixed strings, never
//! internals (security F15).

use crate::budget::WriterBudget;
use crate::feed::{now, Index, Stats};
use crate::shard::{BulkNote, Pairs, Rank, SearchTerms, BULK_MAX_AGE_S};
use crate::token::{Claims, Keys};
use axum::extract::State;
use axum::http::{header, HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use base64::Engine;
use serde::Deserialize;
use serde_json::json;
use std::sync::atomic::Ordering::Relaxed;
use std::sync::Arc;
use uuid::Uuid;

/// Same cap as `NoteFilter`'s id lists.
pub const MAX_IDS: usize = 10_240;
/// `Qdrant.max_page()`: the `:too_wide` oversample reads up to this many.
pub const MAX_LIMIT: usize = 4_096;
/// Query terms per search (a query is a handful of words; this bounds work).
pub const MAX_TERMS: usize = 1_024;
/// A pair weight above this is refused: a pair is a boost, not a term.
pub const MAX_PAIR_WEIGHT: f32 = 4.0;
/// Notes per bulk request, and per `/notes` page.
pub const MAX_BULK_NOTES: usize = 1_000;
pub const MAX_NOTES_PAGE: usize = 10_000;
/// A bulk body. The app sends ~2 MB batches, but a note's first part
/// carries its whole point set (16 B per point, base64): 64 MiB fits a note
/// of ~3M chunks (review L7: 16 MiB refused one of ~800k).
pub const MAX_BULK_BYTES: usize = 64 << 20;

#[derive(Clone)]
pub struct App {
    pub index: Arc<Index>,
    pub stats: Arc<Stats>,
    pub keys: Arc<Keys>,
    pub metrics_token: Arc<String>,
    pub writer: WriterBudget,
    pub tomb_ttl_s: u64,
    /// `KW_READ_ONLY`: no feed loop, so no writes either (review L6).
    pub read_only: bool,
    /// `KW_READ_GEN`: the generation `/health` and the `up` and `rebuilding`
    /// metrics report when the caller names none. The app's read setting
    /// (`:kwsearch_read_gen`) picks the generation each search reads.
    pub read_gen: i16,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SearchReq {
    #[serde(default = "one")]
    gen: i16,
    terms: Vec<u32>,
    limit: usize,
    /// Word pairs (index vnext): quoted-phrase and other adjacent pair term
    /// ids, each at its weight (`MAX_PAIR_WEIGHT` at most, 0 = off), at
    /// most `kwfeed::MAX_QUERY_PAIRS` together. The app owns the weights.
    #[serde(default)]
    pairs_quoted: Vec<u32>,
    #[serde(default)]
    pairs_adjacent: Vec<u32>,
    #[serde(default)]
    w_quoted: f32,
    #[serde(default)]
    w_adjacent: f32,
    /// Note-id filters: base64 of the concatenated raw 16-byte ids.
    #[serde(default)]
    include_b64: Option<String>,
    #[serde(default)]
    exclude_b64: Option<String>,
    /// Ranking knobs of a v2 generation (`shard::Rank`), sent by the app,
    /// which owns their values; absent means neutral. Out of `Rank`'s
    /// bounds, or sent to a v1 generation, is a bad request.
    #[serde(default)]
    m: Option<f32>,
    /// Unmerged body stretch (`Rank::m_body`). Valid on any generation, but
    /// the app sends it on gen 2 reads only (`Ranking.field_params/1`).
    #[serde(default)]
    m_body: Option<f32>,
}

fn one() -> i16 {
    1
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BulkReq {
    #[serde(default = "one")]
    gen: i16,
    /// Milliseconds since the app read the batch's rows (under the note
    /// locks), on its monotonic clock, as it sent the request. Ages only:
    /// the two hosts' wall clocks are never compared (review M3).
    age_ms: u64,
    notes: Vec<BulkNoteReq>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BulkNoteReq {
    vault: Uuid,
    note: Uuid,
    stamp: i64,
    xmax: u64,
    /// The note's full point set: base64 of the raw 16-byte ids.
    keep_b64: String,
    docs: Vec<BulkDocReq>,
    /// A later part of a split note (`BulkNote::cont`).
    #[serde(default)]
    cont: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BulkDocReq {
    point: Uuid,
    /// kwfeed codec, base64.
    terms_b64: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NotesReq {
    #[serde(default = "one")]
    gen: i16,
    #[serde(default)]
    after: Option<Uuid>,
    #[serde(default)]
    until: Option<Uuid>,
    limit: usize,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DigestReq {
    #[serde(default = "one")]
    gen: i16,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RebuiltReq {
    #[serde(default = "one")]
    gen: i16,
    epoch: String,
}

/// `?gen=N` on `/health`; anything else in the query is ignored, and a
/// malformed number reads as no generation named.
fn query_gen(uri: &axum::http::Uri) -> Option<i16> {
    uri.query()?
        .split('&')
        .find_map(|kv| kv.strip_prefix("gen="))?
        .parse()
        .ok()
}

fn ids_b64(s: &str) -> Option<Vec<Uuid>> {
    ids_b64_max(s, MAX_IDS)
}

fn ids_b64_max(s: &str, max: usize) -> Option<Vec<Uuid>> {
    let b = base64::engine::general_purpose::STANDARD.decode(s).ok()?;
    if !b.len().is_multiple_of(16) || b.len() / 16 > max {
        return None;
    }
    Some(
        b.chunks_exact(16)
            .map(|c| Uuid::from_slice(c).unwrap())
            .collect(),
    )
}

fn err(code: StatusCode, msg: &'static str) -> Response {
    (code, Json(json!({ "error": msg }))).into_response()
}

fn bearer(h: &HeaderMap) -> Option<&str> {
    h.get(header::AUTHORIZATION)?
        .to_str()
        .ok()?
        .strip_prefix("Bearer ")
}

/// Constant time, so a static token does not leak through timing.
fn same(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

async fn search(State(app): State<App>, h: HeaderMap, body: axum::body::Bytes) -> Response {
    let claims = bearer(&h).and_then(|t| app.keys.verify(t, now()));
    let Some(Claims::Search {
        u: user, v: vaults, ..
    }) = claims
    else {
        app.stats.unauthorized.fetch_add(1, Relaxed);
        return err(StatusCode::UNAUTHORIZED, "unauthorized");
    };
    if !app.stats.ready.load(Relaxed) {
        return err(StatusCode::SERVICE_UNAVAILABLE, "not_ready");
    }
    let Ok(r) = serde_json::from_slice::<SearchReq>(&body) else {
        return err(StatusCode::BAD_REQUEST, "bad_request");
    };
    let include = match r.include_b64.as_deref().map(ids_b64) {
        Some(None) => return err(StatusCode::BAD_REQUEST, "bad_request"),
        other => other.flatten(),
    };
    let exclude = match r.exclude_b64.as_deref().map(ids_b64) {
        Some(None) => return err(StatusCode::BAD_REQUEST, "bad_request"),
        other => other.flatten().unwrap_or_default(),
    };
    let pairs = r.pairs_quoted.len() + r.pairs_adjacent.len();
    let weight_ok = |w: f32| (0.0..=MAX_PAIR_WEIGHT).contains(&w);
    if vaults.is_empty()
        || r.limit == 0
        || r.limit > MAX_LIMIT
        || r.terms.len() + pairs > MAX_TERMS
        || pairs > kwfeed::MAX_QUERY_PAIRS
        || !weight_ok(r.w_quoted)
        || !weight_ok(r.w_adjacent)
    {
        return err(StatusCode::BAD_REQUEST, "bad_request");
    }
    let Some(gen) = app.index.gens.contains_key(&r.gen).then_some(r.gen) else {
        return err(StatusCode::BAD_REQUEST, "bad_request");
    };
    // A generation still loading (a new format built beside the served
    // one) answers not_ready on its own; the others serve as usual.
    if !app.index.serving(gen, &app.stats) {
        return err(StatusCode::SERVICE_UNAVAILABLE, "not_ready");
    }
    Stats::count(&app.stats.gen_searches, gen);
    let neutral = Rank::default();
    let rank = Rank {
        m: r.m.unwrap_or(neutral.m),
        m_body: r.m_body.unwrap_or(neutral.m_body),
    };
    if !rank.valid() || (r.m.is_some() && gen < kwfeed::V2_FROM_GEN) {
        return err(StatusCode::BAD_REQUEST, "bad_request");
    }
    if r.terms.is_empty() {
        return Json(json!({ "hits": [] })).into_response();
    }
    let index = app.index.clone();
    let res = tokio::task::spawn_blocking(move || {
        let pairs = Pairs {
            quoted: &r.pairs_quoted,
            adjacent: &r.pairs_adjacent,
            w_quoted: r.w_quoted,
            w_adjacent: r.w_adjacent,
        };
        index.gens[&gen].of(&user).search(
            &user,
            &vaults,
            SearchTerms::terms(&r.terms)
                .with_pairs(pairs)
                .with_rank(rank),
            include.as_deref(),
            &exclude,
            r.limit,
        )
    })
    .await;
    app.stats.searches.fetch_add(1, Relaxed);
    match res {
        Ok(Ok(hits)) => {
            let hits: Vec<_> = hits
                .iter()
                .map(|(p, s)| json!([p.to_string(), s]))
                .collect();
            Json(json!({ "hits": hits })).into_response()
        }
        _ => {
            app.stats.search_errors.fetch_add(1, Relaxed);
            err(StatusCode::INTERNAL_SERVER_ERROR, "internal")
        }
    }
}

fn bulk_user(app: &App, h: &HeaderMap) -> Option<Uuid> {
    match bearer(h).and_then(|t| app.keys.verify(t, now())) {
        Some(Claims::Bulk { u, .. }) => Some(u),
        _ => {
            app.stats.unauthorized.fetch_add(1, Relaxed);
            None
        }
    }
}

/// One user's bulk batch (backfill, reconcile). Accepted while the node is
/// rebuilding: it is how a rebuild happens. Ordering and tombstone checks
/// are per note in `Shard::bulk`; the age bound is here.
async fn bulk(State(app): State<App>, h: HeaderMap, body: axum::body::Bytes) -> Response {
    let Some(user) = bulk_user(&app, &h) else {
        return err(StatusCode::UNAUTHORIZED, "unauthorized");
    };
    if app.read_only {
        return err(StatusCode::FORBIDDEN, "read_only");
    }
    let Ok(r) = serde_json::from_slice::<BulkReq>(&body) else {
        return err(StatusCode::BAD_REQUEST, "bad_request");
    };
    let received = std::time::Instant::now();
    let now = now();
    if r.notes.len() > MAX_BULK_NOTES {
        return err(StatusCode::BAD_REQUEST, "bad_request");
    }
    let age_s = r.age_ms / 1000;
    // Re-asked under the shard lock, after any wait for it.
    let fresh = move || age_s + received.elapsed().as_secs() <= BULK_MAX_AGE_S;
    if !fresh() {
        return err(StatusCode::CONFLICT, "stale_batch");
    }
    if !app.index.gens.contains_key(&r.gen) {
        return err(StatusCode::BAD_REQUEST, "bad_request");
    }
    let b64 = base64::engine::general_purpose::STANDARD;
    let mut notes = Vec::with_capacity(r.notes.len());
    for n in r.notes {
        let Some(keep) = ids_b64_max(&n.keep_b64, usize::MAX) else {
            return err(StatusCode::BAD_REQUEST, "bad_request");
        };
        let mut docs = Vec::with_capacity(n.docs.len());
        for d in n.docs {
            let Ok(t) = b64.decode(d.terms_b64) else {
                return err(StatusCode::BAD_REQUEST, "bad_request");
            };
            docs.push((d.point, t));
        }
        notes.push(BulkNote {
            vault: n.vault,
            note: n.note,
            stamp: n.stamp,
            xmax: n.xmax,
            keep,
            docs,
            cont: n.cont,
        });
    }
    let index = app.index.clone();
    let stats = app.stats.clone();
    let ttl = app.tomb_ttl_s;
    let res = tokio::task::spawn_blocking(move || {
        let s = index.gens[&r.gen].of(&user);
        let Some(a) = s.bulk(&user, r.gen, &notes, app.writer, now, fresh)? else {
            return Ok(None);
        };
        let t = std::time::Instant::now();
        if s.commit_here(now, ttl)? {
            stats.commit_time.observe(t.elapsed());
        }
        Ok::<_, tantivy::TantivyError>(Some(a))
    })
    .await;
    match res {
        Ok(Ok(None)) => err(StatusCode::CONFLICT, "stale_batch"),
        Ok(Ok(Some(a))) => {
            app.stats.skipped_stale.fetch_add(a.skipped_stale, Relaxed);
            app.stats.skipped_tomb.fetch_add(a.skipped_tomb, Relaxed);
            app.stats
                .skipped_malformed
                .fetch_add(a.skipped_malformed, Relaxed);
            app.stats.bulk_notes.fetch_add(a.applied, Relaxed);
            Json(json!({
                "applied": a.applied,
                "stale": a.skipped_stale,
                "tomb": a.skipped_tomb,
                "malformed": a.skipped_malformed,
            }))
            .into_response()
        }
        _ => err(StatusCode::INTERNAL_SERVER_ERROR, "internal"),
    }
}

/// A user's indexed notes with their chunk doc counts, by note id, after
/// `after` (the reconcile's drift check and orphan pass).
async fn notes(State(app): State<App>, h: HeaderMap, body: axum::body::Bytes) -> Response {
    let Some(user) = bulk_user(&app, &h) else {
        return err(StatusCode::UNAUTHORIZED, "unauthorized");
    };
    let Ok(r) = serde_json::from_slice::<NotesReq>(&body) else {
        return err(StatusCode::BAD_REQUEST, "bad_request");
    };
    if r.limit == 0 || r.limit > MAX_NOTES_PAGE || !app.index.gens.contains_key(&r.gen) {
        return err(StatusCode::BAD_REQUEST, "bad_request");
    }
    let index = app.index.clone();
    let res = tokio::task::spawn_blocking(move || {
        index.gens[&r.gen]
            .of(&user)
            .note_digests(&user, r.after, r.until, r.limit)
    })
    .await;
    match res {
        Ok(Ok(list)) => {
            let notes: Vec<_> = list
                .iter()
                .map(|(n, v, c, d)| json!([n, v, c, d]))
                .collect();
            Json(json!({ "notes": notes })).into_response()
        }
        _ => err(StatusCode::INTERNAL_SERVER_ERROR, "internal"),
    }
}

/// The user's doc count and point digest (`Shard::user_digest`): the
/// reconcile's daily diff skips a user whose digest equals the app's.
async fn digest(State(app): State<App>, h: HeaderMap, body: axum::body::Bytes) -> Response {
    let Some(user) = bulk_user(&app, &h) else {
        return err(StatusCode::UNAUTHORIZED, "unauthorized");
    };
    let Ok(r) = serde_json::from_slice::<DigestReq>(&body) else {
        return err(StatusCode::BAD_REQUEST, "bad_request");
    };
    if !app.index.gens.contains_key(&r.gen) {
        return err(StatusCode::BAD_REQUEST, "bad_request");
    }
    let index = app.index.clone();
    let res =
        tokio::task::spawn_blocking(move || index.gens[&r.gen].of(&user).user_digest(&user)).await;
    match res {
        Ok(Ok((docs, sum))) => Json(json!({ "docs": docs, "sum": sum })).into_response(),
        _ => err(StatusCode::INTERNAL_SERVER_ERROR, "internal"),
    }
}

/// The app's reconcile loaded every user for `epoch`: the node may serve
/// once the feed is drained (ops token).
async fn rebuilt(State(app): State<App>, h: HeaderMap, body: axum::body::Bytes) -> Response {
    if !matches!(
        bearer(&h).and_then(|t| app.keys.verify(t, now())),
        Some(Claims::Ops { .. })
    ) {
        return err(StatusCode::UNAUTHORIZED, "unauthorized");
    }
    if app.read_only {
        return err(StatusCode::FORBIDDEN, "read_only");
    }
    let Ok(r) = serde_json::from_slice::<RebuiltReq>(&body) else {
        return err(StatusCode::BAD_REQUEST, "bad_request");
    };
    match app.index.finish_rebuild(r.gen, &r.epoch) {
        Ok(true) => {
            // The gap is over once every generation it reset has reloaded.
            if !app.index.any_rebuilding() {
                app.stats.gap.store(false, Relaxed);
            }
            Stats::count(&app.stats.gen_rebuilt, r.gen);
            eprintln!("gen {} epoch {} rebuilt", r.gen, r.epoch);
            Json(json!({ "ok": true })).into_response()
        }
        Ok(false) => err(StatusCode::CONFLICT, "other_epoch"),
        Err(_) => err(StatusCode::INTERNAL_SERVER_ERROR, "internal"),
    }
}

/// No auth, exactly two fields (F15). `up` is false while booting or
/// restoring, after a feed gap, and while the generation asked about
/// (`?gen=N`, default `KW_READ_GEN`) is loading. Per generation, so a new
/// generation loading beside the served one never flaps the health view.
async fn health(State(app): State<App>, uri: axum::http::Uri) -> Response {
    let up = app
        .index
        .serving(query_gen(&uri).unwrap_or(app.read_gen), &app.stats);
    let code = if up {
        StatusCode::OK
    } else {
        StatusCode::SERVICE_UNAVAILABLE
    };
    (code, Json(json!({ "up": up, "lag_s": app.stats.lag_s() }))).into_response()
}

/// The applied cursor, for the feed trim (ops token).
async fn cursor(State(app): State<App>, h: HeaderMap) -> Response {
    match bearer(&h).and_then(|t| app.keys.verify(t, now())) {
        Some(Claims::Ops { .. }) => {
            // `epoch` and `rebuilding` stay the lowest generation's (gen 1
            // while it is held), for apps from before per-generation epochs;
            // `gens` has every generation's.
            let gens: serde_json::Map<String, serde_json::Value> = app
                .index
                .gens
                .iter()
                .map(|(g, s)| {
                    let e = s.epoch();
                    (
                        g.to_string(),
                        json!({ "epoch": e.id, "rebuilding": e.rebuilding, "unwritten": e.unwritten }),
                    )
                })
                .collect();
            let first = app.index.gens.values().next().map(|s| s.epoch());
            Json(json!({
                "xid": app.stats.cursor_xid.load(Relaxed).to_string(),
                "seq": app.stats.cursor_seq.load(Relaxed),
                "epoch": first.as_ref().map(|e| e.id.clone()),
                "rebuilding": first.as_ref().map(|e| e.rebuilding),
                "gens": gens,
            }))
            .into_response()
        }
        _ => err(StatusCode::UNAUTHORIZED, "unauthorized"),
    }
}

async fn metrics(State(app): State<App>, h: HeaderMap) -> Response {
    let ok = bearer(&h).is_some_and(|t| same(t.as_bytes(), app.metrics_token.as_bytes()));
    if !ok {
        return err(StatusCode::UNAUTHORIZED, "unauthorized");
    }
    let index = app.index.clone();
    let stats = app.stats.clone();
    let read_gen = app.read_gen;
    let text =
        tokio::task::spawn_blocking(move || crate::metrics::render(&index, &stats, read_gen))
            .await
            .unwrap_or_default();
    ([(header::CONTENT_TYPE, "text/plain; version=0.0.4")], text).into_response()
}

/// Every request: its route, status and latency, and the in-flight gauge.
async fn track(
    State(app): State<App>,
    req: axum::extract::Request,
    next: axum::middleware::Next,
) -> Response {
    let route = crate::metrics::route(req.uri().path());
    let held = crate::metrics::InFlight::new(&app.stats.http, route);
    let res = next.run(req).await;
    held.finish(res.status().as_u16());
    res
}

pub fn router(app: App) -> Router {
    Router::new()
        .route("/search", post(search))
        .route("/health", get(health))
        .route("/cursor", get(cursor))
        .route("/metrics", get(metrics))
        .route("/notes", post(notes))
        .route("/digest", post(digest))
        .route("/rebuilt", post(rebuilt))
        .layer(axum::extract::DefaultBodyLimit::max(2 << 20))
        .route(
            "/bulk",
            post(bulk).layer(axum::extract::DefaultBodyLimit::max(MAX_BULK_BYTES)),
        )
        .layer(axum::middleware::from_fn_with_state(app.clone(), track))
        .with_state(app)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::row::Row;
    use axum::body::Body;
    use axum::http::Request;
    use tower::ServiceExt;

    const KEY: &str = "0123456789abcdef0123456789abcdef-current";
    const METRICS: &str = "metrics-token-0123456789abcdef0123456789";

    fn uid(n: u64) -> Uuid {
        Uuid::from_u64_pair(0x77, n)
    }

    fn app(dir: &std::path::Path) -> (App, Router) {
        app_gens(dir, &[1])
    }

    fn app_gens(dir: &std::path::Path, gens: &[i16]) -> (App, Router) {
        let index = Arc::new(Index::open(dir, gens, 32).unwrap());
        let a = App {
            index,
            stats: Arc::new(Stats::default()),
            keys: Arc::new(Keys::parse(KEY).unwrap()),
            metrics_token: Arc::new(METRICS.into()),
            writer: WriterBudget::MIN,
            tomb_ttl_s: 86_400,
            read_only: false,
            read_gen: 1,
        };
        (a.clone(), router(a))
    }

    /// The feed caught up and gen 1 loaded: what a node looks like once it
    /// serves (readiness is per generation: both are needed).
    fn serve(a: &App) {
        a.stats.ready.store(true, Relaxed);
        let e = a.index.epoch(1);
        assert!(a.index.finish_rebuild(1, &e.id).unwrap());
    }

    fn tok(p: serde_json::Value) -> String {
        let mut p = p;
        p["exp"] = json!(now() + 60);
        crate::token::sign(KEY.as_bytes(), &p.to_string())
    }

    async fn call(r: &Router, req: Request<Body>) -> (StatusCode, String) {
        let res = r.clone().oneshot(req).await.unwrap();
        let code = res.status();
        let b = axum::body::to_bytes(res.into_body(), 1 << 20)
            .await
            .unwrap();
        (code, String::from_utf8(b.to_vec()).unwrap())
    }

    fn search_req(token: Option<&str>, body: serde_json::Value) -> Request<Body> {
        let mut b = Request::post("/search").header("content-type", "application/json");
        if let Some(t) = token {
            b = b.header("authorization", format!("Bearer {t}"));
        }
        b.body(Body::from(body.to_string())).unwrap()
    }

    /// Two users in their own shards, one doc each on the same dim.
    fn seed(a: &App) -> (Uuid, Uuid, Uuid, Uuid) {
        let (ua, ub, va, vb) = (uid(1), uid(2), uid(3), uid(4));
        for (i, (u, v)) in [(ua, va), (ub, vb)].into_iter().enumerate() {
            let r = Row {
                seq: i as i64 + 1,
                xid: 1,
                xmax: 2,
                user: u,
                gen: 1,
                op: kwfeed::UPSERT,
                vault: Some(v),
                note: Some(uid(10 + i as u64)),
                point: Some(uid(20 + i as u64)),
                stamp: 1,
                terms: Some(kwfeed::pack([(7, 1)])),
                keep: None,
            };
            let s = a.index.gens[&1].of(&u);
            s.apply(&[&r], WriterBudget::MIN, now()).unwrap();
            s.commit((1, r.seq), 0, now(), 86_400).unwrap();
        }
        (ua, ub, va, vb)
    }

    #[tokio::test]
    async fn search_needs_a_token_and_takes_user_and_vaults_from_it() {
        let dir = crate::shard_tests::tmp();
        let (a, r) = app(dir.path());
        let (ua, ub, va, vb) = seed(&a);
        let body = json!({"terms": [7], "limit": 10});
        assert_eq!(
            call(&r, search_req(None, body.clone())).await.0,
            StatusCode::UNAUTHORIZED
        );
        let forged = crate::token::sign(
            b"another-key-0123456789abcdef0123456789",
            &json!({"s":"search","u":ua,"v":[va],"exp":now()+60}).to_string(),
        );
        assert_eq!(
            call(&r, search_req(Some(&forged), body.clone())).await.0,
            StatusCode::UNAUTHORIZED
        );
        let t = tok(json!({"s": "search", "u": ua, "v": [va]}));
        assert_eq!(
            call(&r, search_req(Some(&t), body.clone())).await.0,
            StatusCode::SERVICE_UNAVAILABLE
        );
        serve(&a);
        let (code, out) = call(&r, search_req(Some(&t), body.clone())).await;
        assert_eq!(code, StatusCode::OK);
        assert!(out.contains(&uid(20).to_string()) && !out.contains(&uid(21).to_string()));
        // A's token naming B's vault returns nothing; a body cannot name a user.
        let t = tok(json!({"s": "search", "u": ua, "v": [vb]}));
        assert_eq!(
            call(&r, search_req(Some(&t), body.clone())).await.1,
            r#"{"hits":[]}"#
        );
        let widened = json!({"terms": [7], "limit": 10, "user": ub, "vaults": [vb]});
        assert_eq!(
            call(&r, search_req(Some(&t), widened)).await.0,
            StatusCode::BAD_REQUEST
        );
        let ops = tok(json!({"s": "ops"}));
        assert_eq!(
            call(&r, search_req(Some(&ops), body)).await.0,
            StatusCode::UNAUTHORIZED
        );
    }

    #[tokio::test]
    async fn bad_requests_get_fixed_error_bodies() {
        let dir = crate::shard_tests::tmp();
        let (a, r) = app(dir.path());
        serve(&a);
        let t = tok(json!({"s": "search", "u": uid(1), "v": [uid(3)]}));
        for body in [
            json!({"terms": [1], "limit": 0}),
            json!({"terms": [1], "limit": 5000}),
            json!({"terms": [1], "limit": 5, "include_b64": "%%%"}),
            json!({"terms": [1], "limit": 5, "exclude_b64": "AAAA"}),
            json!({"terms": [1], "limit": 5, "gen": 2}),
            // Pairs: over the clause cap, a weight past the boost cap, or a
            // negative / non-number weight.
            json!({"terms": [1], "limit": 5, "pairs_adjacent": (0..17).collect::<Vec<u32>>(), "w_adjacent": 0.3}),
            json!({"terms": [1], "limit": 5, "pairs_quoted": [9], "pairs_adjacent": (0..8).collect::<Vec<u32>>(), "pairs_extra": [1]}),
            json!({"terms": [1], "limit": 5, "pairs_quoted": [9], "w_quoted": 4.5}),
            json!({"terms": [1], "limit": 5, "pairs_quoted": [9], "w_quoted": -1.0}),
            json!({"terms": [1], "limit": 5, "w_adjacent": "high"}),
        ] {
            assert_eq!(
                call(&r, search_req(Some(&t), body)).await,
                (StatusCode::BAD_REQUEST, r#"{"error":"bad_request"}"#.into())
            );
        }
        // At the caps exactly: accepted.
        let full = json!({"terms": [1], "limit": 5, "pairs_quoted": (0..8).collect::<Vec<u32>>(),
            "pairs_adjacent": (8..16).collect::<Vec<u32>>(), "w_quoted": 4.0, "w_adjacent": 0.0});
        assert_eq!(call(&r, search_req(Some(&t), full)).await.0, StatusCode::OK);
    }

    // Index vnext: the app's ranking knobs reach a v2 generation, bounded;
    // a v1 generation refuses the v2-field knobs rather than ignore them,
    // and takes the body stretch, which needs no field.
    #[tokio::test]
    async fn ranking_knobs_are_bounded_and_v2_only() {
        let dir = crate::shard_tests::tmp();
        let (a, r) = app_gens(dir.path(), &[1, 2]);
        serve(&a);
        let e2 = a.index.epoch(2);
        assert!(a.index.finish_rebuild(2, &e2.id).unwrap());
        let t = tok(json!({"s": "search", "u": uid(1), "v": [uid(3)]}));
        let ok = (StatusCode::OK, r#"{"hits":[]}"#.to_string());
        let bad = (
            StatusCode::BAD_REQUEST,
            r#"{"error":"bad_request"}"#.to_string(),
        );
        for (body, want) in [
            (json!({"terms": [1], "limit": 5, "gen": 2, "m": 1.3}), &ok),
            (json!({"terms": [1], "limit": 5, "gen": 2}), &ok),
            (json!({"terms": [1], "limit": 5, "gen": 2, "m": 0.5}), &bad),
            (json!({"terms": [1], "limit": 5, "gen": 2, "m": 9.0}), &bad),
            (json!({"terms": [1], "limit": 5, "gen": 1, "m": 1.3}), &bad),
            (json!({"terms": [1], "limit": 5, "gen": 1}), &ok),
            (
                json!({"terms": [1], "limit": 5, "gen": 1, "m_body": 2.0}),
                &ok,
            ),
            (
                json!({"terms": [1], "limit": 5, "gen": 2, "m_body": 2.0}),
                &ok,
            ),
            (
                json!({"terms": [1], "limit": 5, "gen": 1, "m_body": 0.9}),
                &bad,
            ),
            (
                json!({"terms": [1], "limit": 5, "gen": 1, "m_body": 4.5}),
                &bad,
            ),
        ] {
            let what = body.to_string();
            assert_eq!(&call(&r, search_req(Some(&t), body)).await, want, "{what}");
        }
    }

    // F15: /health holds exactly two fields; /metrics needs its token and
    // labels by shard, never by user; /cursor needs an ops token.
    #[tokio::test]
    async fn health_metrics_and_cursor_surfaces() {
        let dir = crate::shard_tests::tmp();
        let (a, r) = app(dir.path());
        let (ua, ..) = seed(&a);
        let (code, body) = call(&r, Request::get("/health").body(Body::empty()).unwrap()).await;
        assert_eq!(code, StatusCode::SERVICE_UNAVAILABLE);
        let v: serde_json::Value = serde_json::from_str(&body).unwrap();
        assert_eq!(
            v.as_object().unwrap().keys().collect::<Vec<_>>(),
            ["lag_s", "up"]
        );
        let get = |path: &str, t: Option<&str>| {
            let mut b = Request::get(path);
            if let Some(t) = t {
                b = b.header("authorization", format!("Bearer {t}"));
            }
            b.body(Body::empty()).unwrap()
        };
        assert_eq!(
            call(&r, get("/metrics", None)).await.0,
            StatusCode::UNAUTHORIZED
        );
        assert_eq!(
            call(&r, get("/metrics", Some("wrong"))).await.0,
            StatusCode::UNAUTHORIZED
        );
        let (code, text) = call(&r, get("/metrics", Some(METRICS))).await;
        assert_eq!(code, StatusCode::OK);
        assert!(text.contains("kwsearch_shard_segments{gen=\"1\",shard=\""));
        for u in [ua.to_string(), ua.simple().to_string()] {
            assert!(!text.contains(&u), "a metric names a user");
        }
        assert_eq!(
            call(&r, get("/cursor", Some(METRICS))).await.0,
            StatusCode::UNAUTHORIZED
        );
        let search = tok(json!({"s": "search", "u": ua, "v": []}));
        assert_eq!(
            call(&r, get("/cursor", Some(&search))).await.0,
            StatusCode::UNAUTHORIZED
        );
        a.stats.cursor_xid.store(42, Relaxed);
        a.stats.cursor_seq.store(7, Relaxed);
        let ops = tok(json!({"s": "ops"}));
        let v: serde_json::Value =
            serde_json::from_str(&call(&r, get("/cursor", Some(&ops))).await.1).unwrap();
        assert_eq!(
            (v["xid"].as_str(), v["seq"].as_u64()),
            (Some("42"), Some(7))
        );
        assert_eq!(v["epoch"].as_str(), Some(a.index.epoch(1).id.as_str()));
        assert_eq!(
            v["rebuilding"],
            json!(true),
            "a new index starts rebuilding"
        );
    }

    /// The value of one series line, `name` with its labels as written.
    fn sample(text: &str, name: &str) -> Option<f64> {
        text.lines()
            .find_map(|l| l.strip_prefix(name)?.strip_prefix(' ')?.parse().ok())
    }

    // The node reports what an operator needs without shell access: docs,
    // bytes on disk, request rates, codes and latency by route, epoch, and
    // the process, cgroup and host it runs in. Every series still names no
    // user, and each HELP appears once (a valid exposition).
    #[tokio::test]
    async fn metrics_report_docs_disk_requests_and_process() {
        let dir = crate::shard_tests::tmp();
        let (a, r) = app(dir.path());
        let (ua, _, va, _) = seed(&a);
        let t = tok(json!({"s": "search", "u": ua, "v": [va]}));
        let body = json!({"terms": [7], "limit": 10});
        // Not ready: a 503, then served: a 200.
        assert_eq!(
            call(&r, search_req(Some(&t), body.clone())).await.0,
            StatusCode::SERVICE_UNAVAILABLE
        );
        serve(&a);
        assert_eq!(call(&r, search_req(Some(&t), body)).await.0, StatusCode::OK);
        let metrics = || {
            Request::get("/metrics")
                .header("authorization", format!("Bearer {METRICS}"))
                .body(Body::empty())
                .unwrap()
        };
        let (code, text) = call(&r, metrics()).await;
        assert_eq!(code, StatusCode::OK);
        let v = |name: &str| sample(&text, name).unwrap_or_else(|| panic!("no {name}\n{text}"));
        assert_eq!(v("kwsearch_docs{gen=\"1\"}"), 2.0);
        assert!(v("kwsearch_index_bytes") > 0.0);
        assert_eq!(
            v("kwsearch_http_requests_total{route=\"search\",code=\"503\"}"),
            1.0
        );
        assert_eq!(
            v("kwsearch_http_requests_total{route=\"search\",code=\"200\"}"),
            1.0
        );
        assert_eq!(
            v("kwsearch_http_request_seconds_bucket{route=\"search\",le=\"+Inf\"}"),
            2.0
        );
        assert_eq!(
            v("kwsearch_http_request_seconds_count{route=\"search\"}"),
            2.0
        );
        // The scrape in flight is the one being answered.
        assert_eq!(v("kwsearch_http_in_flight"), 1.0);
        let epoch = u64::from_str_radix(&a.index.epoch(1).id, 16).unwrap() / 1_000_000_000;
        assert_eq!(v("kwsearch_epoch_started_seconds"), epoch as f64);
        assert!(v("kwsearch_disk_size_bytes") >= v("kwsearch_disk_avail_bytes"));
        assert!(v("kwsearch_disk_inodes") > 0.0);
        assert!(v("kwsearch_process_open_fds") > 0.0);
        assert!(v("kwsearch_host_memory_bytes") > 0.0);
        assert!(text.contains("kwsearch_host_cpu_seconds_total{mode=\"idle\"}"));
        assert!(text.contains("# TYPE kwsearch_commit_seconds histogram"));
        // seed() committed straight on the shards, outside the timed paths.
        assert_eq!(v("kwsearch_commit_seconds_count"), 0.0);
        // The earlier scrape is now counted under its own route.
        let (_, text) = call(&r, metrics()).await;
        assert_eq!(
            sample(
                &text,
                "kwsearch_http_requests_total{route=\"metrics\",code=\"200\"}"
            ),
            Some(1.0)
        );
        let mut helps: Vec<&str> = text.lines().filter(|l| l.starts_with("# HELP ")).collect();
        let n = helps.len();
        helps.sort();
        helps.dedup();
        assert_eq!(helps.len(), n, "a metric family is declared twice");
        for u in [ua.to_string(), ua.simple().to_string(), va.to_string()] {
            assert!(!text.contains(&u), "a metric names a user or vault");
        }
    }

    // A path outside the API is counted as `other`, so a scanner cannot
    // grow the label set.
    #[tokio::test]
    async fn unknown_paths_share_one_route_label() {
        let dir = crate::shard_tests::tmp();
        let (a, r) = app(dir.path());
        for p in ["/nope", "/search/x", "/.env"] {
            assert_eq!(
                call(&r, Request::get(p).body(Body::empty()).unwrap())
                    .await
                    .0,
                StatusCode::NOT_FOUND
            );
        }
        let text = crate::metrics::render(&a.index, &a.stats, a.read_gen);
        assert_eq!(
            sample(
                &text,
                "kwsearch_http_requests_total{route=\"other\",code=\"404\"}"
            ),
            Some(3.0)
        );
        assert!(!text.contains("nope") && !text.contains(".env"));
    }

    // RUSTSEC-2026-0650: with serde_json's `raw_value` feature (on in this
    // binary through axum's `json`), an object keyed
    // "$serde_json::private::RawValue" made `Value` re-parse its string with
    // a fresh depth counter, so nesting them bypassed the 128-level limit and
    // overflowed the stack. Before 1.0.157 this aborts the test binary; from
    // 1.0.157 both payloads are a plain error. The payload is the advisory's.
    #[test]
    fn nested_raw_value_cannot_overflow_the_stack() {
        fn payload(layers: usize) -> String {
            let mut nested = "1".to_string();
            for _ in 0..layers {
                let text = format!("{}{nested}{}", "[".repeat(120), "]".repeat(120))
                    .replace('\\', "\\u005c")
                    .replace('"', "\\u0022");
                nested = format!(r#"{{"$serde_json::private::RawValue":"{text}"}}"#);
            }
            nested
        }
        // A small stack so 400 layers (48k levels, 1.7 MB) overflow it for
        // sure on the old parser; the fixed one never recurses that deep.
        let errs = std::thread::Builder::new()
            .stack_size(512 * 1024)
            .spawn(|| {
                [2, 400].map(|n| serde_json::from_str::<serde_json::Value>(&payload(n)).is_err())
            })
            .unwrap()
            .join()
            .unwrap();
        assert_eq!(errs, [true, true]);
    }

    fn post(path: &str, token: &str, body: serde_json::Value) -> Request<Body> {
        Request::post(path)
            .header("content-type", "application/json")
            .header("authorization", format!("Bearer {token}"))
            .body(Body::from(body.to_string()))
            .unwrap()
    }

    fn b64(bytes: &[u8]) -> String {
        base64::engine::general_purpose::STANDARD.encode(bytes)
    }

    fn bulk_body(age_ms: u64, vault: Uuid, note: Uuid, point: Uuid) -> serde_json::Value {
        json!({"age_ms": age_ms, "notes": [{
            "vault": vault, "note": note, "stamp": 1, "xmax": 2,
            "keep_b64": b64(point.as_bytes()),
            "docs": [{"point": point, "terms_b64": b64(&kwfeed::pack([(7, 1)]))}]
        }]})
    }

    // Task 5: the batch age bound, and the tenant from the bulk token only.
    #[tokio::test]
    async fn bulk_takes_the_user_from_its_token_and_refuses_old_batches() {
        let dir = crate::shard_tests::tmp();
        let (a, r) = app(dir.path());
        serve(&a);
        let (ua, va, note, point) = (uid(1), uid(3), uid(10), uid(20));
        let body = bulk_body(1_000, va, note, point);
        let search = tok(json!({"s": "search", "u": ua, "v": [va]}));
        assert_eq!(
            call(&r, post("/bulk", &search, body.clone())).await.0,
            StatusCode::UNAUTHORIZED,
            "a search token cannot write"
        );
        let bulk = tok(json!({"s": "bulk", "u": ua}));
        let old = bulk_body((BULK_MAX_AGE_S + 1) * 1000, va, note, point);
        assert_eq!(
            call(&r, post("/bulk", &bulk, old)).await,
            (StatusCode::CONFLICT, r#"{"error":"stale_batch"}"#.into())
        );
        let mut widened = body.clone();
        widened["user"] = json!(uid(2));
        assert_eq!(
            call(&r, post("/bulk", &bulk, widened)).await.0,
            StatusCode::BAD_REQUEST
        );
        let (code, out) = call(&r, post("/bulk", &bulk, body)).await;
        assert_eq!(code, StatusCode::OK);
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(&out).unwrap()["applied"],
            1
        );
        let t = tok(json!({"s": "search", "u": ua, "v": [va]}));
        let (_, hits) = call(&r, search_req(Some(&t), json!({"terms": [7], "limit": 5}))).await;
        assert!(hits.contains(&point.to_string()));
        // Each note: id, vault, doc count, point digest (the reconcile's
        // checksum, `point_digest`).
        let d = crate::shard::point_digest(&point);
        let (_, listed) = call(&r, post("/notes", &bulk, json!({"limit": 10}))).await;
        assert_eq!(listed, format!(r#"{{"notes":[["{note}","{va}",1,{d}]]}}"#));
        let (_, digest) = call(&r, post("/digest", &bulk, json!({}))).await;
        assert_eq!(digest, format!(r#"{{"docs":1,"sum":{d}}}"#));
        let other = tok(json!({"s": "bulk", "u": uid(2)}));
        let (_, listed) = call(&r, post("/notes", &other, json!({"limit": 10}))).await;
        assert_eq!(
            listed, r#"{"notes":[]}"#,
            "another user's token lists nothing of A's"
        );
        let (_, digest) = call(&r, post("/digest", &other, json!({}))).await;
        assert_eq!(digest, r#"{"docs":0,"sum":0}"#, "nor digests them");
        assert_eq!(
            call(&r, post("/digest", &search, json!({}))).await.0,
            StatusCode::UNAUTHORIZED,
            "a search token cannot read digests"
        );
    }

    // A new index (or one after a feed gap) is rebuilding until the app says
    // it loaded THIS epoch; an older epoch's claim is refused.
    #[tokio::test]
    async fn rebuilt_clears_only_the_current_epoch() {
        let dir = crate::shard_tests::tmp();
        let (a, r) = app(dir.path());
        let ops = tok(json!({"s": "ops"}));
        let e = a.index.epoch(1);
        assert!(e.rebuilding);
        assert_eq!(
            call(&r, post("/rebuilt", &ops, json!({"epoch": "stale"})))
                .await
                .0,
            StatusCode::CONFLICT
        );
        let bulk = tok(json!({"s": "bulk", "u": uid(1)}));
        assert_eq!(
            call(&r, post("/rebuilt", &bulk, json!({"epoch": e.id})))
                .await
                .0,
            StatusCode::UNAUTHORIZED
        );
        assert_eq!(
            call(&r, post("/rebuilt", &ops, json!({"epoch": e.id})))
                .await
                .0,
            StatusCode::OK
        );
        assert!(!a.index.epoch(1).rebuilding);
        // Persisted: a restart keeps the epoch and its state.
        let reopened = Index::open(dir.path(), &[1], 32).unwrap();
        assert_eq!(reopened.epoch(1), a.index.epoch(1));
        // A gap starts a new epoch, rebuilding again.
        let next = a.index.begin_rebuild().unwrap();
        assert!(next[0].1.rebuilding && next[0].1.id != e.id);
    }

    fn body_of(out: &str) -> serde_json::Value {
        serde_json::from_str(out).unwrap()
    }

    // A new format loads as gen 2 beside the served gen 1. Searches on gen 1
    // keep answering (no 503) and /health stays up for the read generation;
    // only gen 2 answers not_ready until its own /rebuilt. With one epoch
    // for the whole index (before), gen 2 shared gen 1's loaded state and
    // served an empty index as loaded.
    #[tokio::test]
    async fn a_search_during_a_gen2_build_reads_gen1_with_no_503() {
        let dir = crate::shard_tests::tmp();
        let (a, r) = app_gens(dir.path(), &[1, 2]);
        let (ua, _, va, _) = seed(&a);
        serve(&a);
        assert!(a.index.epoch(2).rebuilding);
        let t = tok(json!({"s": "search", "u": ua, "v": [va]}));
        let (code, out) = call(
            &r,
            search_req(Some(&t), json!({"gen": 1, "terms": [7], "limit": 5})),
        )
        .await;
        assert_eq!(code, StatusCode::OK);
        assert!(out.contains(&uid(20).to_string()));
        assert_eq!(
            call(
                &r,
                search_req(Some(&t), json!({"gen": 2, "terms": [7], "limit": 5}))
            )
            .await,
            (
                StatusCode::SERVICE_UNAVAILABLE,
                r#"{"error":"not_ready"}"#.into()
            )
        );
        let get = |p: &str| Request::get(p).body(Body::empty()).unwrap();
        assert_eq!(call(&r, get("/health")).await.0, StatusCode::OK);
        assert_eq!(call(&r, get("/health?gen=1")).await.0, StatusCode::OK);
        assert_eq!(
            call(&r, get("/health?gen=2")).await.0,
            StatusCode::SERVICE_UNAVAILABLE
        );
        let ops = tok(json!({"s": "ops"}));
        let cur = Request::get("/cursor")
            .header("authorization", format!("Bearer {ops}"))
            .body(Body::empty())
            .unwrap();
        let v = body_of(&call(&r, cur).await.1);
        assert_eq!(v["rebuilding"], false, "gen 1 (the legacy field) is served");
        assert_eq!(v["gens"]["1"]["rebuilding"], false);
        assert_eq!(v["gens"]["2"]["rebuilding"], true);
        assert_eq!(v["gens"]["2"]["epoch"], a.index.epoch(2).id);
        let m = Request::get("/metrics")
            .header("authorization", format!("Bearer {METRICS}"))
            .body(Body::empty())
            .unwrap();
        let text = call(&r, m).await.1;
        assert_eq!(sample(&text, "kwsearch_up"), Some(1.0));
        assert_eq!(sample(&text, "kwsearch_rebuilding"), Some(0.0));
        assert_eq!(
            sample(&text, "kwsearch_gen_rebuilding{gen=\"2\"}"),
            Some(1.0)
        );
        assert_eq!(
            sample(&text, "kwsearch_gen_searches_total{gen=\"1\"}"),
            Some(1.0)
        );
    }

    // Writes made while gen 2 loads reach it through the feed (the app
    // writes one row per generation in `:kwsearch_write_gens`, in the
    // chunk-row transaction). The walk's batch for the same note, read
    // before the edit, lands after it and is refused as stale, so the edit
    // survives; once gen 2 is rebuilt and reads switch to it, the edit is
    // what it serves.
    #[tokio::test]
    async fn a_write_mid_build_is_in_gen2_after_the_switch() {
        let dir = crate::shard_tests::tmp();
        let (a, r) = app_gens(dir.path(), &[1, 2]);
        serve(&a);
        let (ua, va, note, before, after) = (uid(1), uid(3), uid(10), uid(20), uid(21));
        let mut rows = Vec::new();
        for gen in [1, 2] {
            let base = Row {
                xid: 5,
                xmax: 6,
                user: ua,
                gen,
                vault: Some(va),
                note: Some(note),
                stamp: 2,
                ..Row::default()
            };
            rows.push(Row {
                seq: rows.len() as i64 + 1,
                op: kwfeed::DELETE_NOTE_EXCEPT,
                keep: Some(vec![after]),
                ..base.clone()
            });
            rows.push(Row {
                seq: rows.len() as i64 + 1,
                op: kwfeed::UPSERT,
                point: Some(after),
                terms: Some(crate::shard_tests::col(gen, &[(8, 1)])),
                ..base
            });
        }
        let cfg = feed_cfg();
        crate::feed::apply_round(&a.index, &cfg, &a.stats, &rows, (5, 4), 0, 0);

        let bulk = tok(json!({"s": "bulk", "u": ua}));
        let mut walk = bulk_body(1_000, va, note, before);
        walk["gen"] = json!(2);
        walk["notes"][0]["docs"][0]["terms_b64"] =
            json!(b64(&crate::shard_tests::col(2, &[(7, 1)])));
        let (code, out) = call(&r, post("/bulk", &bulk, walk)).await;
        assert_eq!(code, StatusCode::OK);
        assert_eq!(
            body_of(&out)["stale"],
            1,
            "the walk's older read undid the edit"
        );

        let ops = tok(json!({"s": "ops"}));
        let e = a.index.epoch(2);
        assert_eq!(
            call(&r, post("/rebuilt", &ops, json!({"gen": 2, "epoch": e.id})))
                .await
                .0,
            StatusCode::OK
        );
        assert!(!a.index.epoch(2).rebuilding);
        let t = tok(json!({"s": "search", "u": ua, "v": [va]}));
        for gen in [1, 2] {
            let (code, hits) = call(
                &r,
                search_req(Some(&t), json!({"gen": gen, "terms": [8], "limit": 5})),
            )
            .await;
            assert_eq!(code, StatusCode::OK);
            assert!(hits.contains(&after.to_string()), "gen {gen} lost the edit");
            let (_, old) = call(
                &r,
                search_req(Some(&t), json!({"gen": gen, "terms": [7], "limit": 5})),
            )
            .await;
            assert!(!old.contains(&before.to_string()));
        }
        // A /rebuilt for gen 2's epoch never touches gen 1's, and a gen 1
        // claim with gen 2's id is refused.
        assert_eq!(
            call(&r, post("/rebuilt", &ops, json!({"gen": 1, "epoch": e.id})))
                .await
                .0,
            StatusCode::CONFLICT
        );
    }

    /// The feed loop's settings, for tests that apply a round directly.
    fn feed_cfg() -> crate::feed::Cfg {
        crate::feed::Cfg {
            url: String::new(),
            password: None,
            ca_file: "/nonexistent".into(),
            batch: 1,
            window: 1,
            max_window: 1,
            round: std::time::Duration::from_secs(1),
            writer: WriterBudget::MIN,
            writer_idle: std::time::Duration::from_secs(30),
            tomb_ttl_s: 86_400,
            purge_after_s: 86_400,
            stop: Default::default(),
        }
    }

    /// One feed transaction (`xid`) writing `point` with `term` into each
    /// of `gens`, as the app's per-generation fan-out does.
    fn txn(xid: u64, gens: &[i16], user: Uuid, vault: Uuid, point: Uuid, term: u32) -> Vec<Row> {
        gens.iter()
            .enumerate()
            .map(|(i, g)| Row {
                seq: xid as i64 * 10 + i as i64,
                xid,
                xmax: xid + 1,
                user,
                gen: *g,
                op: kwfeed::UPSERT,
                vault: Some(vault),
                note: Some(point),
                point: Some(point),
                stamp: xid as i64,
                terms: Some(crate::shard_tests::col(*g, &[(term, 1)])),
                keep: None,
            })
            .collect()
    }

    /// Applies one round the way the feed loop does.
    fn round(a: &App, rows: &[Row], drained: bool) {
        let last = rows.last().map_or((0, 0), |r| (r.xid, r.seq));
        crate::feed::apply_round(&a.index, &feed_cfg(), &a.stats, rows, last, 0, 0);
        a.index.check_writes(rows, drained).unwrap();
    }

    // The app drops gen 1 from `:kwsearch_write_gens`, a note is written
    // (gen 2 only), then gen 1 is added back and read. Gen 1 missed that
    // write, so it must not serve its old, finished epoch: it leaves
    // service at the first transaction that skips it, refuses /rebuilt
    // while unwritten, and once written again needs a fresh load (a new
    // epoch) before it answers. Before, it served the stale index until the
    // daily repair walk.
    #[tokio::test]
    async fn a_gen_dropped_from_writes_and_added_back_never_serves_stale() {
        let dir = crate::shard_tests::tmp();
        let (a, r) = app_gens(dir.path(), &[1, 2]);
        serve(&a);
        let e2 = a.index.epoch(2);
        assert!(a.index.finish_rebuild(2, &e2.id).unwrap());
        let (ua, va) = (uid(1), uid(3));
        let t = tok(json!({"s": "search", "u": ua, "v": [va]}));
        let search = |gen: i16, term: u32| {
            search_req(Some(&t), json!({"gen": gen, "terms": [term], "limit": 5}))
        };
        round(&a, &txn(5, &[1, 2], ua, va, uid(20), 7), true);
        assert_eq!(call(&r, search(1, 7)).await.0, StatusCode::OK);
        let served = a.index.epoch(1);

        // Dropped: the next write lands in gen 2 alone.
        round(&a, &txn(6, &[2], ua, va, uid(21), 8), true);
        let e = a.index.epoch(1);
        assert!(e.rebuilding && e.unwritten && e.id != served.id);
        assert_eq!(
            call(&r, search(1, 8)).await,
            (
                StatusCode::SERVICE_UNAVAILABLE,
                r#"{"error":"not_ready"}"#.into()
            ),
            "gen 1 served after missing a write"
        );
        assert!(!a.index.epoch(2).rebuilding, "gen 2 was written: it serves");
        let ops = tok(json!({"s": "ops"}));
        assert_eq!(
            call(&r, post("/rebuilt", &ops, json!({"gen": 1, "epoch": e.id})))
                .await
                .0,
            StatusCode::CONFLICT,
            "an unwritten gen was loaded"
        );

        // Added back: written again, it needs a fresh load first.
        round(&a, &txn(7, &[1, 2], ua, va, uid(22), 9), true);
        let back = a.index.epoch(1);
        assert!(back.rebuilding && !back.unwritten && back.id != e.id);
        assert_eq!(
            call(&r, search(1, 9)).await.0,
            StatusCode::SERVICE_UNAVAILABLE
        );
        // Held across a restart.
        drop((a, r));
        let reopened = Index::open(dir.path(), &[1, 2], 32).unwrap();
        assert_eq!(reopened.epoch(1), back);
        drop(reopened);
        let (a, r) = app_gens(dir.path(), &[1, 2]);
        a.stats.ready.store(true, Relaxed);
        assert_eq!(
            call(
                &r,
                post("/rebuilt", &ops, json!({"gen": 1, "epoch": back.id}))
            )
            .await
            .0,
            StatusCode::OK
        );
        assert_eq!(call(&r, search(1, 9)).await.0, StatusCode::OK);
    }

    // A round can end inside a transaction: the app's rows for gen 1 in
    // one round and its gen 2 rows in the next. That is not a missed write,
    // so neither generation leaves service; the cut transaction is judged
    // once its rows are all read, across a restart too.
    #[tokio::test]
    async fn a_transaction_cut_between_rounds_is_not_a_missed_write() {
        let dir = crate::shard_tests::tmp();
        let (a, _r) = app_gens(dir.path(), &[1, 2]);
        serve(&a);
        let e2 = a.index.epoch(2);
        assert!(a.index.finish_rebuild(2, &e2.id).unwrap());
        let (e1, e2) = (a.index.epoch(1), a.index.epoch(2));
        let (ua, va) = (uid(1), uid(3));
        let rows = txn(5, &[1, 2], ua, va, uid(20), 7);
        round(&a, &rows[..1], false);
        a.index.save_round((5, rows[0].seq)).unwrap();
        drop((a, _r));
        let (a, _r) = app_gens(dir.path(), &[1, 2]);
        round(&a, &rows[1..], true);
        assert_eq!((a.index.epoch(1), a.index.epoch(2)), (e1.clone(), e2));
        // A complete transaction that skips gen 2 still takes it out.
        round(&a, &txn(6, &[1], ua, va, uid(21), 8), true);
        assert!(a.index.epoch(2).unwritten);
        assert_eq!(a.index.epoch(1), e1);
    }

    // `save_round` writes `held` (with the carry) before `round`. A crash
    // between the two leaves the carry of the newer cursor beside the older
    // `round` file. Replaying the whole cut round with that carry judged
    // first, as if its transaction were complete, took gen 2 out of service
    // for a missed write it never had (and a full reload to come back). The
    // restart resumes at the `held` cursor instead, the carry's own.
    #[tokio::test]
    async fn a_carry_ahead_of_the_round_cursor_is_not_judged() {
        let dir = crate::shard_tests::tmp();
        let (a, _r) = app_gens(dir.path(), &[1, 2]);
        serve(&a);
        let e2 = a.index.epoch(2);
        assert!(a.index.finish_rebuild(2, &e2.id).unwrap());
        let (ua, va) = (uid(1), uid(3));
        let t3 = txn(3, &[1, 2], ua, va, uid(20), 7);
        round(&a, &t3, true);
        let before = (3, t3[1].seq);
        a.index.save_round(before).unwrap();
        let (e1, e2) = (a.index.epoch(1), a.index.epoch(2));
        // One round: all of txn 4, then txn 5 cut after its gen 1 row.
        let (t4, t5) = (
            txn(4, &[1, 2], ua, va, uid(21), 8),
            txn(5, &[1, 2], ua, va, uid(22), 9),
        );
        let cut: Vec<Row> = t4.iter().chain(&t5[..1]).cloned().collect();
        round(&a, &cut, false);
        a.index.save_round((5, t5[0].seq)).unwrap();
        // The crash: `held` saved, `round` not.
        std::fs::write(
            dir.path().join("round"),
            serde_json::to_string(&before).unwrap(),
        )
        .unwrap();
        drop((a, _r));
        let (a, _r) = app_gens(dir.path(), &[1, 2]);
        let replay: Vec<Row> = t4.iter().chain(&t5).cloned().collect();
        round(&a, &after_resume(&a, &replay), true);
        assert_eq!((a.index.epoch(1), a.index.epoch(2)), (e1, e2));
    }

    /// One feed transaction (`xid`) with a row in every shard of each of
    /// `gens`: a round holding it commits every shard at its end cursor.
    fn txn_every_shard(xid: u64, gens: &[i16]) -> Vec<Row> {
        let mut users: Vec<Option<Uuid>> = vec![None; crate::shard::SHARDS];
        let mut n = 1_000;
        while users.iter().any(Option::is_none) {
            let u = uid(n);
            users[crate::shard::shard_of(&u)].get_or_insert(u);
            n += 1;
        }
        let mut rows: Vec<Row> = users
            .into_iter()
            .flatten()
            .enumerate()
            .flat_map(|(i, u)| txn(xid, gens, u, uid(3), uid(50_000 + i as u64), 7))
            .collect();
        for (i, r) in rows.iter_mut().enumerate() {
            r.seq = xid as i64 * 10_000 + i as i64;
        }
        rows
    }

    /// The rows a restart replays: those above `Index::resume`, as `run`
    /// reads them.
    fn after_resume(a: &App, rows: &[Row]) -> Vec<Row> {
        let c = a.index.resume();
        rows.iter()
            .filter(|r| (r.xid, r.seq) > c)
            .cloned()
            .collect()
    }

    // The same crash (`held` saved, `round` not) after a round that
    // committed every shard: the shard cursors, not the stale `round` file,
    // set the resume point, so the cut transaction's start is not replayed.
    // Its carry must be judged with the rest of its rows, else gen 1 reads
    // as skipped and leaves service for a write it never missed.
    #[tokio::test]
    async fn a_carry_at_the_shard_cursor_survives_a_stale_round_file() {
        let dir = crate::shard_tests::tmp();
        let (a, _r) = app_gens(dir.path(), &[1, 2]);
        serve(&a);
        let e2 = a.index.epoch(2);
        assert!(a.index.finish_rebuild(2, &e2.id).unwrap());
        let (ua, va) = (uid(1), uid(3));
        let t3 = txn(3, &[1, 2], ua, va, uid(20), 7);
        round(&a, &t3, true);
        let before = (3, t3[1].seq);
        a.index.save_round(before).unwrap();
        let (e1, e2) = (a.index.epoch(1), a.index.epoch(2));
        let t4 = txn_every_shard(4, &[1, 2]);
        let t5 = txn(5, &[1, 2], ua, va, uid(22), 9);
        let cut: Vec<Row> = t4.iter().chain(&t5[..1]).cloned().collect();
        round(&a, &cut, false);
        let at = (5, t5[0].seq);
        a.index.save_round(at).unwrap();
        std::fs::write(
            dir.path().join("round"),
            serde_json::to_string(&before).unwrap(),
        )
        .unwrap();
        drop((a, _r));
        let (a, _r) = app_gens(dir.path(), &[1, 2]);
        assert_eq!(a.index.resume(), at);
        let all: Vec<Row> = t4.iter().chain(&t5).cloned().collect();
        round(&a, &after_resume(&a, &all), true);
        assert_eq!((a.index.epoch(1), a.index.epoch(2)), (e1, e2));
    }

    // The worse side of that crash: the cut round ended right after a
    // whole transaction that skipped gen 2 (dropped from write_gens), then
    // gen 2 was added back. Dropping the carry would never judge it, and
    // gen 2 would serve without that write under its finished epoch.
    #[tokio::test]
    async fn a_carry_that_skipped_a_gen_is_judged_after_a_stale_round_file() {
        let dir = crate::shard_tests::tmp();
        let (a, _r) = app_gens(dir.path(), &[1, 2]);
        serve(&a);
        let e2 = a.index.epoch(2);
        assert!(a.index.finish_rebuild(2, &e2.id).unwrap());
        let (ua, va) = (uid(1), uid(3));
        let t3 = txn(3, &[1, 2], ua, va, uid(20), 7);
        round(&a, &t3, true);
        let before = (3, t3[1].seq);
        a.index.save_round(before).unwrap();
        let e2 = a.index.epoch(2);
        let t4 = txn_every_shard(4, &[1, 2]);
        let t5 = txn(5, &[1], ua, va, uid(22), 9);
        let cut: Vec<Row> = t4.iter().chain(&t5).cloned().collect();
        round(&a, &cut, false);
        a.index.save_round((5, t5[0].seq)).unwrap();
        std::fs::write(
            dir.path().join("round"),
            serde_json::to_string(&before).unwrap(),
        )
        .unwrap();
        drop((a, _r));
        let (a, _r) = app_gens(dir.path(), &[1, 2]);
        let t6 = txn(6, &[1, 2], ua, va, uid(23), 10);
        let all: Vec<Row> = cut.iter().chain(&t6).cloned().collect();
        round(&a, &after_resume(&a, &all), true);
        assert_ne!(a.index.epoch(2), e2);
        assert!(a.index.epoch(2).rebuilding);
    }

    // A restart before the restarted feed saves a round (the database is
    // down, or a second crash) must keep the carry too: the first open
    // saved `held` with the stale `round` cursor beside the carry of the
    // newer one, so the second open dropped it and the transaction that
    // skipped gen 2 was never judged.
    #[tokio::test]
    async fn a_carry_survives_a_second_restart_before_a_round() {
        let dir = crate::shard_tests::tmp();
        let (a, _r) = app_gens(dir.path(), &[1, 2]);
        serve(&a);
        let e2 = a.index.epoch(2);
        assert!(a.index.finish_rebuild(2, &e2.id).unwrap());
        let (ua, va) = (uid(1), uid(3));
        let t3 = txn(3, &[1, 2], ua, va, uid(20), 7);
        round(&a, &t3, true);
        let before = (3, t3[1].seq);
        a.index.save_round(before).unwrap();
        let e2 = a.index.epoch(2);
        let t4 = txn_every_shard(4, &[1, 2]);
        let t5 = txn(5, &[1], ua, va, uid(22), 9);
        let cut: Vec<Row> = t4.iter().chain(&t5).cloned().collect();
        round(&a, &cut, false);
        a.index.save_round((5, t5[0].seq)).unwrap();
        std::fs::write(
            dir.path().join("round"),
            serde_json::to_string(&before).unwrap(),
        )
        .unwrap();
        drop((a, _r));
        drop(Index::open(dir.path(), &[1, 2], 32).unwrap());
        let (a, _r) = app_gens(dir.path(), &[1, 2]);
        let t6 = txn(6, &[1, 2], ua, va, uid(23), 10);
        let all: Vec<Row> = cut.iter().chain(&t6).cloned().collect();
        round(&a, &after_resume(&a, &all), true);
        assert_ne!(a.index.epoch(2), e2);
        assert!(a.index.epoch(2).rebuilding);
    }

    // A crash after a round committed every shard and judged its
    // transactions, but before `held` saved its carry: the shard cursors
    // are past the cut transaction's start, the carry is lost, and resuming
    // there judged the transaction's tail (gen 2 rows) alone, so gen 1 left
    // service for a write it never missed. The feed must resume where
    // `held` says, replaying the round (each shard skips what it has).
    #[tokio::test]
    async fn a_crash_before_held_replays_a_round_that_committed_every_shard() {
        let dir = crate::shard_tests::tmp();
        let (a, _r) = app_gens(dir.path(), &[1, 2]);
        serve(&a);
        let e2 = a.index.epoch(2);
        assert!(a.index.finish_rebuild(2, &e2.id).unwrap());
        let (ua, va) = (uid(1), uid(3));
        let t3 = txn(3, &[1, 2], ua, va, uid(20), 7);
        round(&a, &t3, true);
        let before = (3, t3[1].seq);
        a.index.save_round(before).unwrap();
        let (e1, e2) = (a.index.epoch(1), a.index.epoch(2));
        let t4 = txn_every_shard(4, &[1, 2]);
        let t5 = txn(5, &[1, 2], ua, va, uid(22), 9);
        let cut: Vec<Row> = t4.iter().chain(&t5[..1]).cloned().collect();
        round(&a, &cut, false);
        // The crash: no `save_round`.
        drop((a, _r));
        let (a, _r) = app_gens(dir.path(), &[1, 2]);
        assert_eq!(a.index.resume(), before);
        let all: Vec<Row> = t4.iter().chain(&t5).cloned().collect();
        round(&a, &after_resume(&a, &all), true);
        assert_eq!((a.index.epoch(1), a.index.epoch(2)), (e1, e2));
    }

    // The worse side: the crash comes before the round's transactions are
    // judged at all, and one of them skipped gen 2. Resuming at the shard
    // cursors never read it again, so gen 2 kept serving without it.
    #[tokio::test]
    async fn a_crash_before_judging_a_round_that_committed_every_shard_still_judges_it() {
        let dir = crate::shard_tests::tmp();
        let (a, _r) = app_gens(dir.path(), &[1, 2]);
        serve(&a);
        let e2 = a.index.epoch(2);
        assert!(a.index.finish_rebuild(2, &e2.id).unwrap());
        let (ua, va) = (uid(1), uid(3));
        let t3 = txn(3, &[1, 2], ua, va, uid(20), 7);
        round(&a, &t3, true);
        a.index.save_round((3, t3[1].seq)).unwrap();
        let e2 = a.index.epoch(2);
        let t4 = txn_every_shard(4, &[1, 2]);
        let t5 = txn(5, &[1], ua, va, uid(22), 9);
        let t6 = txn(6, &[1, 2], ua, va, uid(23), 10);
        let cut: Vec<Row> = t4.iter().chain(&t5).chain(&t6[..1]).cloned().collect();
        let last = (6, t6[0].seq);
        crate::feed::apply_round(&a.index, &feed_cfg(), &a.stats, &cut, last, 0, 0);
        // The crash: shards committed, nothing judged or saved.
        drop((a, _r));
        let (a, _r) = app_gens(dir.path(), &[1, 2]);
        let all: Vec<Row> = cut.iter().chain(&t6[1..]).cloned().collect();
        round(&a, &after_resume(&a, &all), true);
        assert_ne!(a.index.epoch(2), e2);
        assert!(a.index.epoch(2).rebuilding);
    }

    // A stop (SIGTERM) in a round leaves it between two shards: what is not
    // committed yet stays with the feed, and the next start replays it.
    #[tokio::test]
    async fn a_stopped_round_is_replayed_by_the_next_start() {
        let dir = crate::shard_tests::tmp();
        let (a, _r) = app(dir.path());
        let before = a.index.resume();
        let rows = txn_every_shard(4, &[1]);
        let last = rows.last().map(|r| (r.xid, r.seq)).unwrap();
        let cfg = feed_cfg();
        cfg.stop.set();
        assert!(!crate::feed::apply_round(
            &a.index, &cfg, &a.stats, &rows, last, 0, 0
        ));
        assert_eq!(a.stats.commits.load(Relaxed), 0);
        drop((a, _r));
        let (a, _r) = app(dir.path());
        assert_eq!(a.index.resume(), before);
        round(&a, &after_resume(&a, &rows), true);
        let docs: u64 = a.index.all().map(|s| s.live_docs()).sum();
        assert_eq!(docs, rows.len() as u64);
    }

    // The same stop landing halfway: held here at shard `CUT` by its lock.
    // No shard's cursor may be ahead of its docs, and the resume point stays
    // put, so the next start applies the rest without a new epoch.
    #[test]
    fn a_round_stopped_halfway_is_finished_by_the_next_start() {
        const CUT: usize = 4;
        let gens = [1, 2];
        let dir = crate::shard_tests::tmp();
        let (a, r) = app_gens(dir.path(), &gens);
        for g in gens {
            assert!(a.index.finish_rebuild(g, &a.index.epoch(g).id).unwrap());
        }
        let epochs = gens.map(|g| a.index.epoch(g));
        let before = a.index.resume();
        let rows = txn_every_shard(4, &gens);
        let last = rows.last().map(|r| (r.xid, r.seq)).unwrap();
        let cfg = feed_cfg();
        let finished = std::thread::scope(|s| {
            let cut = a.index.gens[&1].shards[CUT].state.lock().unwrap();
            let round =
                s.spawn(|| crate::feed::apply_round(&a.index, &cfg, &a.stats, &rows, last, 0, 0));
            while a.stats.commits.load(Relaxed) < CUT as u64 && !round.is_finished() {
                std::thread::sleep(std::time::Duration::from_millis(1));
            }
            cfg.stop.set();
            drop(cut);
            round.join().unwrap()
        });
        assert!(!finished);
        // The held shard may still commit; no later one starts.
        let commits = a.stats.commits.load(Relaxed);
        assert!((CUT as u64..=CUT as u64 + 1).contains(&commits));
        drop((a, r));

        let (a, _r) = app_gens(dir.path(), &gens);
        assert_eq!(a.index.resume(), before);
        for s in a.index.all() {
            assert_eq!(s.live_docs(), u64::from(s.cursor() == last));
        }
        let kept: u64 = a.index.all().map(|s| s.live_docs()).sum();
        assert_eq!(kept, commits);
        round(&a, &after_resume(&a, &rows), true);
        assert!(a.index.all().all(|s| s.live_docs() == 1));
        assert_eq!(gens.map(|g| a.index.epoch(g)), epochs);
    }
}

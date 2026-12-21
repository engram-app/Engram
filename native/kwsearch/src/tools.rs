//! Integration harness (subcommands of the binary): schema, workload
//! generators, verify, bench, the xid test, the restore test. Run against a
//! THROWAWAY Postgres only (`native/kwsearch/it/`).

use crate::pool::WriterPool;
use crate::shard::{fnv, shard_of, Shard, SHARDS};
use crate::{env, env_n};
use base64::Engine;
use postgres::{Client, GenericClient, NoTls, Transaction};
use rand::rngs::StdRng;
use rand::{Rng, SeedableRng};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};
use uuid::Uuid;

pub fn run(cmd: &str, args: &[String]) {
    match cmd {
        "schema" => schema(),
        "gen" => gen(),
        "burst" => burst(),
        "load-eval" => load_eval(),
        "synth" => synth(args),
        "verify" => verify(),
        "bench" => bench(args),
        "xidtest" => xidtest(),
        "du" => du(),
        "token" => println!("{}", token(&args.join(" "))),
        "load" => load(),
        "xtenant" => xtenant(&args[0]),
        "reconcile" => reconcile(),
        "stats" => {
            let u: Uuid = args[0].parse().unwrap();
            let (n, t) = Shard::open(&shard_dir(shard_of(&u)), WriterPool::unbounded())
                .unwrap()
                .user_stats(&u);
            println!("{n} {t}");
        }
        _ => panic!("unknown command {cmd}"),
    }
}

fn db() -> Client {
    Client::connect(&env("KW_SUPER_URL", ""), NoTls).expect("connect KW_SUPER_URL")
}

/// Signs a token with the first key of KW_TOKEN_KEYS_FILE. `args` is the
/// payload JSON without `exp` ("ops" alone means `{"s":"ops"}`).
/// KW_TOKEN_EXP_IN: seconds from now to `exp` (default 120; negative for an
/// expired token, `none` for no `exp` at all; the fuzz test).
fn token(payload: &str) -> String {
    let keys = std::fs::read_to_string(env("KW_TOKEN_KEYS_FILE", "/secrets/tokenkeys")).unwrap();
    let key = keys.lines().next().unwrap().trim();
    let mut p: Value = if payload.trim() == "ops" {
        json!({"s": "ops"})
    } else {
        serde_json::from_str(payload).unwrap()
    };
    match env("KW_TOKEN_EXP_IN", "120").as_str() {
        "none" => {}
        d => p["exp"] = json!((crate::feed::now() as i64 + d.parse::<i64>().unwrap()).max(0)),
    }
    crate::token::sign(key.as_bytes(), &p.to_string())
}

/// The feed tables as the Elixir migration creates them, the reader role,
/// and the generator's truth tables (what the index must equal at the end).
/// The role password here is plaintext on purpose: harness only, throwaway
/// database (the app creates the real role through the SCRAM path, F13).
fn schema() {
    let feed_pw = std::fs::read_to_string(env("KW_FEED_PW_FILE", "/secrets/feedpw")).unwrap();
    let mut c = db();
    c.batch_execute(
        "CREATE TABLE IF NOT EXISTS keyword_feed (
           seq bigserial PRIMARY KEY,
           xid xid8 NOT NULL DEFAULT pg_current_xact_id(),
           inserted_at timestamptz NOT NULL DEFAULT now(),
           user_id uuid NOT NULL,
           index_set smallint NOT NULL DEFAULT 1,
           op smallint NOT NULL,
           vault_id uuid, note_id uuid, point_id uuid,
           stamp bigint NOT NULL DEFAULT 0,
           terms bytea,
           keep uuid[]);
         CREATE INDEX IF NOT EXISTS keyword_feed_xid_seq ON keyword_feed (xid, seq);
         ALTER TABLE keyword_feed ENABLE ROW LEVEL SECURITY;
         ALTER TABLE keyword_feed FORCE ROW LEVEL SECURITY;
         CREATE TABLE IF NOT EXISTS keyword_deletions (
           seq bigserial PRIMARY KEY,
           xid xid8 NOT NULL DEFAULT pg_current_xact_id(),
           inserted_at timestamptz NOT NULL DEFAULT now(),
           user_id uuid NOT NULL, op smallint NOT NULL, vault_id uuid, note_id uuid);
         ALTER TABLE keyword_deletions ENABLE ROW LEVEL SECURITY;
         ALTER TABLE keyword_deletions FORCE ROW LEVEL SECURITY;
         CREATE TABLE IF NOT EXISTS keyword_feed_horizon (
           id smallint PRIMARY KEY CHECK (id = 1), xid xid8 NOT NULL, seq bigint NOT NULL,
           updated_at timestamptz NOT NULL DEFAULT now());
         INSERT INTO keyword_feed_horizon (id, xid, seq) VALUES (1, '0', 0) ON CONFLICT (id) DO NOTHING;
         CREATE TABLE IF NOT EXISTS truth_users (user_id uuid PRIMARY KEY, dead bool NOT NULL DEFAULT false);
         CREATE TABLE IF NOT EXISTS truth_vaults (vault_id uuid PRIMARY KEY, user_id uuid NOT NULL, dead bool NOT NULL DEFAULT false);
         CREATE TABLE IF NOT EXISTS truth_notes (note_id uuid PRIMARY KEY, user_id uuid NOT NULL, vault_id uuid NOT NULL, stamp bigint NOT NULL);
         CREATE TABLE IF NOT EXISTS truth_chunks (point_id uuid PRIMARY KEY, user_id uuid NOT NULL, vault_id uuid NOT NULL,
           note_id uuid NOT NULL, terms bytea NOT NULL);
         CREATE INDEX IF NOT EXISTS truth_chunks_note ON truth_chunks (note_id);
         CREATE INDEX IF NOT EXISTS truth_chunks_vault ON truth_chunks (vault_id);
         CREATE INDEX IF NOT EXISTS truth_chunks_user ON truth_chunks (user_id);",
    )
    .unwrap();
    let exists = c
        .query_opt(
            "SELECT 1 FROM pg_roles WHERE rolname = 'kwsearch_feed'",
            &[],
        )
        .unwrap()
        .is_some();
    if !exists {
        c.batch_execute("CREATE ROLE kwsearch_feed NOINHERIT LOGIN CONNECTION LIMIT 4")
            .unwrap();
    }
    c.batch_execute(&format!(
        "ALTER ROLE kwsearch_feed PASSWORD '{}'",
        feed_pw.trim().replace('\'', "''")
    ))
    .unwrap();
    c.batch_execute(
        "ALTER ROLE kwsearch_feed SET statement_timeout = '30s';
         GRANT USAGE ON SCHEMA public TO kwsearch_feed;
         GRANT SELECT ON keyword_feed, keyword_deletions, keyword_feed_horizon TO kwsearch_feed;
         DROP POLICY IF EXISTS kwsearch_feed_read ON keyword_feed;
         CREATE POLICY kwsearch_feed_read ON keyword_feed FOR SELECT TO kwsearch_feed USING (true);
         DROP POLICY IF EXISTS kwsearch_feed_read ON keyword_deletions;
         CREATE POLICY kwsearch_feed_read ON keyword_deletions FOR SELECT TO kwsearch_feed USING (true);",
    )
    .unwrap();
    println!("schema ok");
}

#[allow(clippy::too_many_arguments)]
fn insert_feed(
    t: &mut Transaction,
    user: &Uuid,
    op: i16,
    vault: Option<&Uuid>,
    note: Option<&Uuid>,
    point: Option<&Uuid>,
    stamp: i64,
    terms: Option<&[u8]>,
) {
    t.execute(
        "INSERT INTO keyword_feed (user_id, op, vault_id, note_id, point_id, stamp, terms) VALUES ($1,$2,$3,$4,$5,$6,$7)",
        &[user, &op, &vault, &note, &point, &stamp, &terms],
    )
    .unwrap();
}

/// The durable deletion log row, in the same transaction as the feed row.
fn insert_deletion(
    t: &mut Transaction,
    user: &Uuid,
    op: i16,
    vault: Option<&Uuid>,
    note: Option<&Uuid>,
) {
    t.execute(
        "INSERT INTO keyword_deletions (user_id, op, vault_id, note_id) VALUES ($1,$2,$3,$4)",
        &[user, &op, &vault, &note],
    )
    .unwrap();
}

/// The note's full point set after this pass (op DELETE_NOTE_EXCEPT),
/// written FIRST in every note-scoped transaction.
fn insert_except(
    t: &mut Transaction,
    user: &Uuid,
    vault: &Uuid,
    note: &Uuid,
    stamp: i64,
    keep: &[Uuid],
) {
    t.execute(
        "INSERT INTO keyword_feed (user_id, op, vault_id, note_id, stamp, keep) VALUES ($1,$2,$3,$4,$5,$6)",
        &[user, &kwfeed::DELETE_NOTE_EXCEPT, vault, note, &stamp, &keep],
    )
    .unwrap();
}

/// A live user in the truth tables (gen seeds every tenant, burst under
/// KW_TRUTH=1).
fn insert_truth_user(c: &mut impl GenericClient, user: &Uuid) {
    c.execute(
        "INSERT INTO truth_users VALUES ($1) ON CONFLICT DO NOTHING",
        &[user],
    )
    .unwrap();
}

/// `n` fresh chunks of a note: (content-derived point id, packed terms).
fn new_chunks(rng: &mut StdRng, user: &Uuid, note: &Uuid, n: usize) -> Vec<(Uuid, Vec<u8>)> {
    (0..n)
        .map(|_| {
            let ts = terms(rng, user);
            (point_id(note, &ts), ts)
        })
        .collect()
}

/// One new chunk as the app writes it: its UPSERT feed row, plus its truth
/// row when `truth` (gen always, burst under KW_TRUTH=1).
fn insert_chunk(
    t: &mut Transaction,
    user: &Uuid,
    vault: &Uuid,
    note: &Uuid,
    chunk: &(Uuid, Vec<u8>),
    stamp: i64,
    truth: bool,
) {
    let (point, ts) = chunk;
    if truth {
        insert_truth_chunk(t, user, vault, note, chunk);
    }
    insert_feed(
        t,
        user,
        kwfeed::UPSERT,
        Some(vault),
        Some(note),
        Some(point),
        stamp,
        Some(ts),
    );
}

/// A chunk's truth row only (what the index must hold at the end).
fn insert_truth_chunk(
    t: &mut Transaction,
    user: &Uuid,
    vault: &Uuid,
    note: &Uuid,
    chunk: &(Uuid, Vec<u8>),
) {
    t.execute(
        "INSERT INTO truth_chunks VALUES ($1,$2,$3,$4,$5) ON CONFLICT (point_id) DO NOTHING",
        &[&chunk.0, user, vault, note, &chunk.1],
    )
    .unwrap();
}

/// Content-derived point id (prod: UUIDv5 over note, fingerprint, ordinal).
fn point_id(note: &Uuid, terms: &[u8]) -> Uuid {
    Uuid::from_u64_pair(
        fnv(&[note.as_bytes().as_slice(), terms].concat()),
        fnv(terms),
    )
}

/// A chunk's terms: 20-120 distinct ids from the user's own (HMAC-like)
/// dim space, Zipf-ish ranks, counts 1-3.
fn terms(rng: &mut StdRng, user: &Uuid) -> Vec<u8> {
    let n = rng.random_range(20..120);
    kwfeed::pack((0..n).map(|_| (gen_dim(rng, user), rng.random_range(1..4))))
}

/// One term id of the gen workload's per-user dim space (Zipf-ish rank).
fn gen_dim(rng: &mut StdRng, user: &Uuid) -> u32 {
    let rank = (rng.random::<f64>().powi(3) * 50_000.0) as u64;
    fnv(&[user.as_bytes().as_slice(), &rank.to_le_bytes()].concat()) as u32
}

fn tenant(i: usize, seed: u64) -> (Uuid, [Uuid; 2]) {
    let u = Uuid::from_u64_pair(seed, i as u64);
    (
        u,
        [
            Uuid::from_u64_pair(seed ^ 1, i as u64),
            Uuid::from_u64_pair(seed ^ 2, i as u64),
        ],
    )
}

/// Random edit/delete workload over KW_TENANTS tenants on KW_THREADS
/// connections for KW_SECS seconds, writing truth rows, feed rows and
/// deletion-log rows in ONE transaction each (the transactional outbox).
fn gen() {
    let tenants = env_n("KW_TENANTS", 200);
    let threads = env_n("KW_THREADS", 8);
    let secs = env_n("KW_SECS", 60) as u64;
    let seed = env_n("KW_SEED", 1) as u64;
    // KW_OPS: stop after this many ops per thread (deterministic with one thread).
    let max_ops = env_n("KW_OPS", 0) as u64;
    let mut c = db();
    for i in 0..tenants {
        let (u, vs) = tenant(i, seed);
        insert_truth_user(&mut c, &u);
        for v in vs {
            c.execute(
                "INSERT INTO truth_vaults VALUES ($1,$2) ON CONFLICT DO NOTHING",
                &[&v, &u],
            )
            .unwrap();
        }
    }
    let end = Instant::now() + Duration::from_secs(secs);
    let hs: Vec<_> = (0..threads)
        .map(|th| {
            std::thread::spawn(move || {
                let mut rng = StdRng::seed_from_u64(seed * 1000 + th as u64);
                let mut c = db();
                let mut n = [0u64; 5];
                let mut done = 0u64;
                while Instant::now() < end && (max_ops == 0 || done < max_ops) {
                    done += 1;
                    let (u, vs) = tenant(rng.random_range(0..tenants), seed);
                    let v = vs[rng.random_range(0..2)];
                    let note = Uuid::from_u64_pair(fnv(v.as_bytes()), rng.random_range(0..40));
                    let kind = match rng.random_range(0..1000) {
                        0..820 => 0,
                        820..960 => 1,
                        960..997 => 2,
                        997..999 => 3,
                        _ => 4,
                    };
                    if one_op(&mut c, &mut rng, kind, &u, &v, &note) {
                        n[kind] += 1;
                    }
                }
                n
            })
        })
        .collect();
    let mut tot = [0u64; 5];
    for h in hs {
        for (t, x) in tot.iter_mut().zip(h.join().unwrap()) {
            *t += x;
        }
    }
    println!(
        "{}",
        json!({"edits": tot[0], "note_deletes": tot[1], "point_deletes": tot[2], "vault_deletes": tot[3], "user_deletes": tot[4]})
    );
}

/// One transaction. Returns false if the user or vault is already dead.
fn one_op(c: &mut Client, rng: &mut StdRng, kind: usize, u: &Uuid, v: &Uuid, note: &Uuid) -> bool {
    let mut t = c.transaction().unwrap();
    let lock = if kind >= 3 { "FOR UPDATE" } else { "FOR SHARE" };
    let udead: bool = t
        .query_one(
            &format!("SELECT dead FROM truth_users WHERE user_id=$1 {lock}"),
            &[u],
        )
        .unwrap()
        .get(0);
    let vdead: bool = t
        .query_one(
            &format!("SELECT dead FROM truth_vaults WHERE vault_id=$1 {lock}"),
            &[v],
        )
        .unwrap()
        .get(0);
    if udead || vdead {
        return false;
    }
    match kind {
        3 => {
            t.execute("UPDATE truth_vaults SET dead=true WHERE vault_id=$1", &[v])
                .unwrap();
            t.execute("DELETE FROM truth_chunks WHERE vault_id=$1", &[v])
                .unwrap();
            insert_feed(
                &mut t,
                u,
                kwfeed::DELETE_VAULT,
                Some(v),
                None,
                None,
                0,
                None,
            );
            insert_deletion(&mut t, u, kwfeed::DELETE_VAULT, Some(v), None);
        }
        4 => {
            t.execute("UPDATE truth_users SET dead=true WHERE user_id=$1", &[u])
                .unwrap();
            t.execute("DELETE FROM truth_chunks WHERE user_id=$1", &[u])
                .unwrap();
            insert_feed(&mut t, u, kwfeed::DELETE_USER, None, None, None, 0, None);
            insert_deletion(&mut t, u, kwfeed::DELETE_USER, None, None);
        }
        _ => {
            // Per-note monotonic stamp under the note's row lock.
            let stamp: i64 = t
                .query_one(
                    "INSERT INTO truth_notes VALUES ($1,$2,$3,1) ON CONFLICT (note_id)
                     DO UPDATE SET stamp = truth_notes.stamp + 1 RETURNING stamp",
                    &[note, u, v],
                )
                .unwrap()
                .get(0);
            let have: Vec<Uuid> = t
                .query(
                    "SELECT point_id FROM truth_chunks WHERE note_id=$1",
                    &[note],
                )
                .unwrap()
                .iter()
                .map(|r| r.get(0))
                .collect();
            match kind {
                1 => {
                    t.execute("DELETE FROM truth_chunks WHERE note_id=$1", &[note])
                        .unwrap();
                    insert_feed(
                        &mut t,
                        u,
                        kwfeed::DELETE_NOTE,
                        Some(v),
                        Some(note),
                        None,
                        stamp,
                        None,
                    );
                    insert_deletion(&mut t, u, kwfeed::DELETE_NOTE, Some(v), Some(note));
                }
                2 => {
                    let (gone, keep): (Vec<Uuid>, Vec<Uuid>) =
                        have.iter().partition(|_| rng.random_bool(0.5));
                    insert_except(&mut t, u, v, note, stamp, &keep);
                    for p in &gone {
                        t.execute("DELETE FROM truth_chunks WHERE point_id=$1", &[p])
                            .unwrap();
                        insert_feed(
                            &mut t,
                            u,
                            kwfeed::DELETE_POINTS,
                            Some(v),
                            Some(note),
                            Some(p),
                            stamp,
                            None,
                        );
                    }
                }
                _ => {
                    // Edit: keep some chunks (no row of their own, like an
                    // unchanged chunk keeping its point id), drop some, add 1-4.
                    let (gone, mut keep): (Vec<Uuid>, Vec<Uuid>) =
                        have.iter().partition(|_| rng.random_bool(0.4));
                    // i32 draw, as before the helper: same stream per seed.
                    let n: i32 = rng.random_range(1..5);
                    let new = new_chunks(rng, u, note, n as usize);
                    keep.extend(new.iter().map(|n| n.0));
                    insert_except(&mut t, u, v, note, stamp, &keep);
                    for p in &gone {
                        t.execute("DELETE FROM truth_chunks WHERE point_id=$1", &[p])
                            .unwrap();
                    }
                    for chunk in &new {
                        insert_chunk(&mut t, u, v, note, chunk, stamp, true);
                    }
                }
            }
        }
    }
    t.commit().unwrap();
    true
}

/// Write burst: KW_TENANTS tenants x KW_CHUNKS chunk upserts (notes of 4
/// chunks), one transaction per tenant, on KW_THREADS connections. Feed rows
/// only. KW_TRUTH=1 writes each note as the app does (its keep-set row
/// first, so one more feed row per note) plus truth rows, so `verify` can
/// check the index afterwards. KW_FEED=0 (with KW_TRUTH=1) writes the truth
/// rows only: data for a rebuild through /bulk (rebuildrate).
fn burst() {
    let tenants = env_n("KW_TENANTS", 20_000);
    let chunks = env_n("KW_CHUNKS", 20);
    let threads = env_n("KW_THREADS", 8);
    let seed = env_n("KW_SEED", 7) as u64;
    let truth = env("KW_TRUTH", "0") == "1";
    let feed = env("KW_FEED", "1") == "1";
    let t0 = Instant::now();
    let hs: Vec<_> = (0..threads)
        .map(|th| {
            std::thread::spawn(move || {
                let mut rng = StdRng::seed_from_u64(seed + th as u64);
                let mut c = db();
                for i in (th..tenants).step_by(threads) {
                    let (u, vs) = tenant(i, seed << 8);
                    let mut t = c.transaction().unwrap();
                    if truth {
                        insert_truth_user(&mut t, &u);
                    }
                    for first in (0..chunks).step_by(4) {
                        let note = Uuid::from_u64_pair(fnv(u.as_bytes()), (first / 4) as u64);
                        let docs = new_chunks(&mut rng, &u, &note, chunks.min(first + 4) - first);
                        if !feed {
                            for chunk in &docs {
                                insert_truth_chunk(&mut t, &u, &vs[0], &note, chunk);
                            }
                            continue;
                        }
                        if truth {
                            let keep: Vec<Uuid> = docs.iter().map(|d| d.0).collect();
                            insert_except(&mut t, &u, &vs[0], &note, 1, &keep);
                        }
                        for chunk in &docs {
                            insert_chunk(&mut t, &u, &vs[0], &note, chunk, 1, truth);
                        }
                    }
                    t.commit().unwrap();
                }
            })
        })
        .collect();
    hs.into_iter().for_each(|h| h.join().unwrap());
    let rows = tenants * chunks * feed as usize
        + if truth && feed {
            tenants * chunks.div_ceil(4)
        } else {
            0
        };
    println!(
        "{}",
        json!({"tenants": tenants, "chunks": tenants * chunks, "rows": rows, "truth": truth,
               "secs": t0.elapsed().as_secs_f64()})
    );
}

/// The keyword bench's corpus (`corpus.jsonl`: dims + tf per chunk) as the
/// eval tenant, KW_REPS copies, plus KW_FILLERS filler tenants placed in the
/// SAME shard, each a KW_FILLER_CHUNKS sample of the corpus re-keyed per
/// tenant (term ids remapped by a per-tenant hash, as a different HMAC key
/// would). KW_TRUTH=1 also writes truth rows, so `verify` can check the
/// index afterwards (mixed, bigtenant). KW_SHORT_FILLER=<n>: the first
/// filler (the one `bench` searches as with KW_BENCH_FILLER=1) instead
/// holds n chunks cut to their 8 most common terms at tf 1, a short-doc
/// tenant among long ones: the worst case for the Block-WAND bound's slack
/// (Engram#3028).
fn load_eval() {
    let corpus = env("KW_CORPUS", "/secrets/corpus.jsonl");
    let reps = env_n("KW_REPS", 1);
    let fillers = env_n("KW_FILLERS", 0);
    let filler_chunks = env_n("KW_FILLER_CHUNKS", 800);
    let short = env_n("KW_SHORT_FILLER", 0);
    let truth = env("KW_TRUTH", "0") == "1";
    let user: Uuid = env("KW_EVAL_USER", "00000000-0000-4000-8000-00000000e7a1")
        .parse()
        .unwrap();
    let vault = Uuid::from_u64_pair(fnv(user.as_bytes()), 0);
    let rows = parse_corpus(&std::fs::read_to_string(&corpus).unwrap());
    let mut c = db();
    let t0 = Instant::now();
    let write = |c: &mut Client,
                 u: &Uuid,
                 v: &Uuid,
                 docs: &mut dyn Iterator<Item = (Uuid, Uuid, Vec<u8>)>| {
        let mut t = c.transaction().unwrap();
        if truth {
            insert_truth_user(&mut t, u);
            t.execute(
                "INSERT INTO truth_vaults VALUES ($1,$2) ON CONFLICT DO NOTHING",
                &[v, u],
            )
            .unwrap();
        }
        let mut n = 0;
        for (note, point, terms) in docs {
            if truth {
                insert_truth_chunk(&mut t, u, v, &note, &(point, terms.clone()));
            }
            insert_feed(
                &mut t,
                u,
                kwfeed::UPSERT,
                Some(v),
                Some(&note),
                Some(&point),
                1,
                Some(&terms),
            );
            n += 1;
            if n % 5000 == 0 {
                t.commit().unwrap();
                t = c.transaction().unwrap();
            }
        }
        t.commit().unwrap();
    };
    for rep in 0..reps as u64 {
        let mut it = rows.iter().map(|(id, note, terms)| {
            (
                Uuid::from_u64_pair(0xe7a1, (rep << 32) | note),
                Uuid::from_u64_pair(rep, *id),
                terms.clone(),
            )
        });
        write(&mut c, &user, &vault, &mut it);
    }
    let mut df: HashMap<u32, u32> = HashMap::new();
    if short > 0 {
        for (_, _, terms) in &rows {
            for (t, _) in kwfeed::unpack(terms).unwrap() {
                *df.entry(t).or_insert(0) += 1;
            }
        }
    }
    let target = shard_of(&user);
    let mut rng = StdRng::seed_from_u64(11);
    let mut placed = 0;
    let mut i = 0u64;
    while placed < fillers {
        i += 1;
        let u = Uuid::from_u64_pair(0xf111, i);
        if shard_of(&u) != target {
            continue;
        }
        placed += 1;
        let v = Uuid::from_u64_pair(fnv(u.as_bytes()), 0);
        let cut = placed == 1 && short > 0;
        let n = if cut { short } else { filler_chunks };
        let mut it = (0..n).map(|_| {
            let (_, note, terms) = &rows[rng.random_range(0..rows.len())];
            let mut terms = kwfeed::unpack(terms).unwrap();
            if cut {
                terms.sort_by_key(|(t, _)| std::cmp::Reverse((df[t], *t)));
                terms.truncate(8);
                terms.iter_mut().for_each(|p| p.1 = 1);
            }
            let remapped = terms.into_iter().map(|(t, n)| {
                (
                    fnv(&[u.as_bytes().as_slice(), &t.to_le_bytes()].concat()) as u32,
                    n,
                )
            });
            (
                Uuid::from_u64_pair(i, *note),
                Uuid::from_u128(rand::random()),
                kwfeed::pack(remapped),
            )
        });
        write(&mut c, &u, &v, &mut it);
    }
    println!(
        "{}",
        json!({"eval_user": user, "vault": vault, "shard": target, "chunks": rows.len() * reps,
                          "fillers": fillers, "secs": t0.elapsed().as_secs_f64()})
    );
}

/// A corpus chunk: (chunk id, note number, packed terms).
type CorpusRow = (u64, u64, Vec<u8>);
/// A bench query: (qid, set, term ids).
type Query = (String, String, Vec<u32>);

/// `corpus.jsonl`: one chunk per line, {"id", "note", "terms", "tf"}
/// (term ids and their counts, same order) -> (id, note, packed terms).
fn parse_corpus(text: &str) -> Vec<CorpusRow> {
    text.lines()
        .map(|l| {
            let v: Value = serde_json::from_str(l).unwrap();
            let terms = v["terms"]
                .as_array()
                .unwrap()
                .iter()
                .map(|x| x.as_u64().unwrap() as u32);
            let tf = v["tf"]
                .as_array()
                .unwrap()
                .iter()
                .map(|x| x.as_u64().unwrap() as u32);
            (
                v["id"].as_u64().unwrap(),
                v["note"].as_u64().unwrap(),
                kwfeed::pack(terms.zip(tf)),
            )
        })
        .collect()
}

/// queries.json = {"queries": [{"qid", "set", "terms"}]} -> (qid, set, terms).
fn parse_queries(qs: &Value) -> Vec<Query> {
    qs["queries"]
        .as_array()
        .unwrap()
        .iter()
        .map(|q| {
            (
                q["qid"].as_str().unwrap().into(),
                q["set"].as_str().unwrap_or("q").into(),
                q["terms"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|t| t.as_u64().unwrap() as u32)
                    .collect(),
            )
        })
        .collect()
}

/// Synthetic stand-in for the keyword bench's corpus and queries (the POC
/// machine's files are gone). Seeded, so every run gets the same bytes.
struct Synth {
    chunks: usize,
    notes: u64,
    vocab: u64,
    queries: usize,
    seed: u64,
}

impl Synth {
    fn from_env() -> Self {
        Synth {
            chunks: env_n("KW_SYNTH_CHUNKS", 30_000),
            // bench() picks filter note ids below KW_NOTES: same default.
            notes: env_n("KW_NOTES", 2219) as u64,
            vocab: env_n("KW_SYNTH_VOCAB", 200_000) as u64,
            queries: env_n("KW_SYNTH_QUERIES", 1000),
            seed: env_n("KW_SYNTH_SEED", 42) as u64,
        }
    }

    /// A term id for a frequency rank: a bijection on u32 (odd multiplier),
    /// so ids look hashed (like HMAC dims) and never collide.
    fn term(rank: u64) -> u32 {
        (rank as u32).wrapping_mul(0x9E37_79B1)
    }

    /// A Zipf (s = 1) rank in 0..vocab: P(rank < r) ~ ln(r) / ln(vocab).
    fn zipf(&self, rng: &mut StdRng) -> u64 {
        ((self.vocab as f64).powf(rng.random::<f64>()) as u64)
            .saturating_sub(1)
            .min(self.vocab - 1)
    }

    /// A rank drawn log-uniformly from lo..hi.
    fn log_uniform(rng: &mut StdRng, lo: u64, hi: u64) -> u64 {
        let (a, b) = ((lo as f64).ln(), (hi as f64).ln());
        ((a + rng.random::<f64>() * (b - a)).exp() as u64).clamp(lo, hi - 1)
    }

    /// Distinct terms per chunk: log-normal, mean ~172, capped at 1,150.
    fn chunk_len(rng: &mut StdRng) -> usize {
        // Box-Muller; sigma 0.8, mu = ln(172) - sigma^2 / 2.
        let (u1, u2): (f64, f64) = (rng.random::<f64>().max(1e-12), rng.random());
        let z = (-2.0 * u1.ln()).sqrt() * (2.0 * std::f64::consts::PI * u2).cos();
        let mu = 172f64.ln() - 0.32;
        ((mu + 0.8 * z).exp().round() as usize).clamp(1, 1150)
    }

    /// One JSON line per chunk; chunk i belongs to note i * notes / chunks,
    /// so every note gets chunks when chunks >= notes.
    fn corpus(&self, out: &mut impl std::io::Write) -> std::io::Result<()> {
        let mut rng = StdRng::seed_from_u64(self.seed);
        for id in 0..self.chunks as u64 {
            let note = id * self.notes / self.chunks.max(1) as u64;
            let n = Self::chunk_len(&mut rng).min(self.vocab as usize);
            let mut ranks = HashSet::with_capacity(n);
            while ranks.len() < n {
                ranks.insert(self.zipf(&mut rng));
            }
            let mut ranks: Vec<u64> = ranks.into_iter().collect();
            ranks.sort_unstable();
            let terms: Vec<u32> = ranks.iter().map(|r| Self::term(*r)).collect();
            // tf 1-4, mostly 1.
            let tf: Vec<u32> = (0..n)
                .map(|_| 1 + (rng.random::<f64>().powi(3) * 4.0) as u32)
                .collect();
            serde_json::to_writer(
                &mut *out,
                &json!({"id": id, "note": note, "terms": terms, "tf": tf}),
            )?;
            out.write_all(b"\n")?;
        }
        Ok(())
    }

    /// 1-6 distinct terms per query, mostly frequent-to-mid ranks (5 to
    /// 20k), one term in seven rare (20k to vocab).
    fn queries(&self) -> Value {
        let mut rng = StdRng::seed_from_u64(self.seed ^ 0x5eed);
        let mid = 20_000.min(self.vocab / 2).max(6);
        let qs: Vec<Value> = (0..self.queries)
            .map(|i| {
                let len = match rng.random_range(0..100) {
                    0..15 => 1,
                    15..45 => 2,
                    45..70 => 3,
                    70..85 => 4,
                    85..95 => 5,
                    _ => 6,
                };
                let mut ranks = Vec::with_capacity(len);
                while ranks.len() < len {
                    let r = if rng.random_range(0..7) == 0 {
                        Self::log_uniform(&mut rng, mid, self.vocab)
                    } else {
                        Self::log_uniform(&mut rng, 5, mid)
                    };
                    if !ranks.contains(&r) {
                        ranks.push(r);
                    }
                }
                let terms: Vec<u32> = ranks.into_iter().map(Self::term).collect();
                json!({"qid": format!("s{i}"), "set": "synth", "terms": terms})
            })
            .collect();
        json!({ "queries": qs })
    }
}

/// `synth <corpus.jsonl> <queries.json>`: KW_SYNTH_CHUNKS (30k), KW_NOTES
/// (2219), KW_SYNTH_VOCAB (200k), KW_SYNTH_QUERIES (1,000), KW_SYNTH_SEED.
fn synth(args: &[String]) {
    let s = Synth::from_env();
    let t0 = Instant::now();
    let mut f = std::io::BufWriter::new(std::fs::File::create(&args[0]).unwrap());
    s.corpus(&mut f).unwrap();
    std::io::Write::flush(&mut f).unwrap();
    std::fs::write(&args[1], s.queries().to_string()).unwrap();
    println!(
        "{}",
        json!({"chunks": s.chunks, "notes": s.notes, "vocab": s.vocab, "queries": s.queries,
               "seed": s.seed, "secs": t0.elapsed().as_secs_f64()})
    );
}

fn shard_dir(i: usize) -> PathBuf {
    PathBuf::from(env("KW_DATA", "/data/kw"))
        .join("g1")
        .join(format!("s{i:03}"))
}

/// Index (all shards, read from disk) vs truth_chunks: same live point set,
/// same terms per point (fnv of the packed column), no point twice, and
/// every user's maintained stats equal to a scan of its live docs.
fn verify() {
    let mut seen: HashMap<Uuid, u64> = HashMap::new();
    let mut dups = 0;
    let mut stats_off = 0;
    let mut c = db();
    let users: Vec<Uuid> = c
        .query("SELECT user_id FROM truth_users", &[])
        .unwrap()
        .iter()
        .map(|r| r.get(0))
        .collect();
    let truth_stats: HashMap<Uuid, (u64, u64)> = c
        .query("SELECT user_id, terms FROM truth_chunks", &[])
        .unwrap()
        .iter()
        .fold(HashMap::new(), |mut m, r| {
            let len: u64 = kwfeed::unpack(r.get::<_, &[u8]>(1))
                .unwrap()
                .iter()
                .map(|p| p.1 as u64)
                .sum();
            let e = m.entry(r.get(0)).or_insert((0, 0));
            // A doc with no terms is not in the user's stats (`Shard::add`).
            e.0 += (len > 0) as u64;
            e.1 += len;
            m
        });
    // Every shard of a generation has one layout; its crc is the one to
    // compare against (`F::crc_of`).
    let mut layout = None;
    for i in 0..SHARDS {
        let s = Shard::open(&shard_dir(i), WriterPool::unbounded()).unwrap();
        layout = Some(s.f);
        for (p, _len, crc) in s.dump() {
            if seen.insert(p, crc).is_some() {
                dups += 1;
            }
        }
        for u in users.iter().filter(|u| shard_of(u) == i) {
            if s.user_stats(u) != truth_stats.get(u).copied().unwrap_or_default() {
                stats_off += 1;
            }
        }
    }
    let truth: HashMap<Uuid, u64> = c
        .query("SELECT point_id, terms FROM truth_chunks", &[])
        .unwrap()
        .iter()
        .map(|r| {
            let col = r.get::<_, &[u8]>(1);
            (r.get(0), layout.map_or_else(|| fnv(col), |f| f.crc_of(col)))
        })
        .collect();
    let missing = truth.keys().filter(|p| !seen.contains_key(p)).count();
    let extra = seen.keys().filter(|p| !truth.contains_key(p)).count();
    eprintln!(
        "missing sample: {:?}",
        truth
            .keys()
            .filter(|p| !seen.contains_key(p))
            .take(3)
            .collect::<Vec<_>>()
    );
    eprintln!(
        "extra sample: {:?}",
        seen.keys()
            .filter(|p| !truth.contains_key(p))
            .take(3)
            .collect::<Vec<_>>()
    );
    let stale = truth
        .iter()
        .filter(|(p, crc)| seen.get(p).is_some_and(|c| c != *crc))
        .count();
    println!(
        "{}",
        json!({"truth": truth.len(), "index": seen.len(), "missing": missing, "extra": extra,
                          "stale_content": stale, "duplicates": dups, "users": users.len(), "stats_mismatch": stats_off})
    );
    if missing + extra + stale + dups + stats_off > 0 {
        std::process::exit(1);
    }
}

/// Bytes on disk per shard directory and doc counts, for the size figure.
fn du() {
    let p = shard_dir(env_n("KW_SHARD", 0));
    let mut by: HashMap<String, u64> = HashMap::new();
    for e in std::fs::read_dir(&p).unwrap() {
        let e = e.unwrap();
        let name = e.file_name().into_string().unwrap();
        let ext = name.rsplit('.').next().unwrap_or("").to_string();
        *by.entry(ext).or_default() += e.metadata().unwrap().len();
    }
    let s = Shard::open(&p, WriterPool::unbounded()).unwrap();
    let searcher = s.reader.searcher();
    let docs: u64 = searcher
        .segment_readers()
        .iter()
        .map(|r| r.num_docs() as u64)
        .sum();
    println!(
        "{}",
        json!({"bytes": by, "total": by.values().sum::<u64>(), "alive_docs": docs, "segments": searcher.segment_readers().len()})
    );
}

/// HTTPS client trusting KW_CA_FILE (the service's own test CA).
fn agent() -> ureq::Agent {
    let roots = crate::pem::root_store(Path::new(&env("KW_CA_FILE", "/secrets/ca.crt"))).unwrap();
    let tls = rustls::ClientConfig::builder_with_provider(Arc::new(
        rustls::crypto::ring::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .unwrap()
    .with_root_certificates(roots)
    .with_no_client_auth();
    ureq::AgentBuilder::new().tls_config(Arc::new(tls)).build()
}

fn search_token(user: &Uuid, vaults: &[Uuid]) -> String {
    token(&json!({"s": "search", "u": user, "v": vaults}).to_string())
}

fn post(agent: &ureq::Agent, url: &str, tok: &str, body: &str) -> Value {
    match req(agent, &format!("{url}/search"), tok, body) {
        (200, v) => v,
        (code, v) => panic!("search failed: {code} {v}"),
    }
}

/// POST `body` to `url` with a bearer token: (status, JSON body or Null).
/// Never panics: a transport error (server down, reset) is status 0.
fn req(agent: &ureq::Agent, url: &str, tok: &str, body: &str) -> (u16, Value) {
    let r = agent
        .post(url)
        .set("authorization", &format!("Bearer {tok}"))
        .set("content-type", "application/json")
        .timeout(Duration::from_secs(30))
        .send_string(body);
    let resp = match r {
        Ok(r) => r,
        Err(ureq::Error::Status(_, r)) => r,
        Err(_) => return (0, Value::Null),
    };
    let code = resp.status();
    let v = resp
        .into_string()
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or(Value::Null);
    (code, v)
}

fn pct(xs: &mut [f64]) -> Value {
    xs.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let at = |q: f64| xs[((xs.len() as f64 * q) as usize).min(xs.len() - 1)];
    json!({"n": xs.len(), "p50": (at(0.5) * 100.0).round() / 100.0, "p95": (at(0.95) * 100.0).round() / 100.0,
           "p99": (at(0.99) * 100.0).round() / 100.0, "max": (xs[xs.len() - 1] * 100.0).round() / 100.0})
}

/// `bench <queries.json> <mode> <out.json>`; queries.json = {"queries":
/// [{"qid", "set", "terms"}]}. Modes: quality (every query once, top 40,
/// run file in the keyword bench's format), warm (KW_PASSES passes,
/// client-side ms over keep-alive HTTPS), cold (KW_N queries once, run right
/// after a restart with the page cache evicted). Filters: KW_INCLUDE /
/// KW_EXCLUDE = number of note ids, sent base64. KW_WARMUP (1) unrecorded
/// warm passes first; KW_BENCH_FILLER=1 searches as a small filler tenant.
fn bench(args: &[String]) {
    let qs: Value = serde_json::from_str(&std::fs::read_to_string(&args[0]).unwrap()).unwrap();
    let mode = args[1].as_str();
    let url = env("KW_URL", "https://kwsearch:7700");
    let eval_user: Uuid = env("KW_EVAL_USER", "00000000-0000-4000-8000-00000000e7a1")
        .parse()
        .unwrap();
    // KW_BENCH_FILLER=1: search as the first filler tenant load-eval placed
    // in the eval tenant's shard (a small vault next to the big one); its
    // term ids are the corpus ids re-keyed per tenant, as load-eval wrote.
    let filler = env_n("KW_BENCH_FILLER", 0) == 1;
    let user = if filler {
        let target = shard_of(&eval_user);
        (1u64..)
            .map(|i| Uuid::from_u64_pair(0xf111, i))
            .find(|u| shard_of(u) == target)
            .unwrap()
    } else {
        eval_user
    };
    let vault = Uuid::from_u64_pair(fnv(user.as_bytes()), 0);
    let reps = env_n("KW_REPS", 1) as u64;
    let notes = env_n("KW_NOTES", 2219) as u64;
    let mut rng = StdRng::seed_from_u64(3);
    let mut pick = |n: usize| -> Vec<Uuid> {
        let mut s = HashSet::new();
        while s.len() < n {
            s.insert(Uuid::from_u64_pair(
                0xe7a1,
                (rng.random_range(0..reps.max(1)) << 32) | rng.random_range(0..notes),
            ));
        }
        s.into_iter().collect()
    };
    let (inc, exc) = (pick(env_n("KW_INCLUDE", 0)), pick(env_n("KW_EXCLUDE", 0)));
    let enc = |ids: &[Uuid]| {
        base64::engine::general_purpose::STANDARD
            .encode(ids.iter().flat_map(|u| *u.as_bytes()).collect::<Vec<u8>>())
    };
    let mut base = json!({"limit": env_n("KW_LIMIT", 40)});
    if !inc.is_empty() {
        base["include_b64"] = json!(enc(&inc));
    }
    if !exc.is_empty() {
        base["exclude_b64"] = json!(enc(&exc));
    }
    let agent = agent();
    let tok = search_token(&user, &[vault]);
    let all = parse_queries(&qs);
    let body = |terms: &[u32]| {
        let mut b = base.clone();
        let terms: Vec<u32> = if filler {
            terms
                .iter()
                .map(|t| fnv(&[user.as_bytes().as_slice(), &t.to_le_bytes()].concat()) as u32)
                .collect()
        } else {
            terms.to_vec()
        };
        b["terms"] = json!(terms);
        b.to_string()
    };
    let out = match mode {
        "quality" => {
            let runs: serde_json::Map<String, Value> = all
                .iter()
                .map(|(qid, _, terms)| {
                    let r = post(&agent, &url, &tok, &body(terms));
                    let ids: Vec<u64> = r["hits"]
                        .as_array()
                        .unwrap()
                        .iter()
                        .map(|h| {
                            h[0].as_str()
                                .unwrap()
                                .parse::<Uuid>()
                                .unwrap()
                                .as_u64_pair()
                                .1
                        })
                        .collect();
                    (qid.clone(), json!(ids))
                })
                .collect();
            json!({"unit": "chunk", "runs": runs})
        }
        "warm" | "cold" => {
            let passes = if mode == "warm" {
                env_n("KW_PASSES", 3)
            } else {
                1
            };
            let n = if mode == "cold" {
                env_n("KW_N", 60)
            } else {
                all.len()
            };
            let mut ms_all: Vec<f64> = Vec::new();
            // Search tokens live 120 s; a filtered warm run takes longer
            // (FastRaid: 401 on the third filter set). Re-sign every 60 s,
            // outside the timed call.
            let (mut tok, mut signed) = (tok, Instant::now());
            // KW_WARMUP unrecorded passes first (warm mode only, default 1).
            let warmup = if mode == "warm" {
                env_n("KW_WARMUP", 1)
            } else {
                0
            };
            for pass in 0..warmup + passes {
                for (_, _, terms) in all.iter().skip(env_n("KW_SKIP", 0)).take(n) {
                    if signed.elapsed() > Duration::from_secs(60) {
                        (tok, signed) = (search_token(&user, &[vault]), Instant::now());
                    }
                    let b = body(terms);
                    let t = Instant::now();
                    post(&agent, &url, &tok, &b);
                    if pass >= warmup {
                        ms_all.push(t.elapsed().as_secs_f64() * 1e3);
                    }
                }
            }
            json!({"mode": mode, "include": inc.len(), "exclude": exc.len(), "lat_ms": pct(&mut ms_all), "samples": ms_all})
        }
        _ => panic!("mode"),
    };
    std::fs::write(&args[2], serde_json::to_string_pretty(&out).unwrap()).unwrap();
    if mode != "quality" {
        let mut o = out.clone();
        o.as_object_mut().unwrap().remove("samples");
        println!("{o}");
    }
}

/// A search target: (user, the token's vaults, query term ids).
type Target = (Uuid, Vec<Uuid>, Vec<u32>);

/// Search load at a steady rate (mixed, soak): KW_QPS searches a second
/// (open loop: a slow answer does not lower the rate) until the file KW_STOP
/// exists or KW_SECS pass. KW_LOAD=eval asks the eval tenant the synth
/// queries (KW_QUERIES); KW_LOAD=gen asks random gen tenants (KW_TENANTS,
/// KW_SEED) for 1-3 of their own dims. Prints the count per HTTP status
/// (0 = no answer: server down or reset) and the latency of the 200s,
/// client side over keep-alive HTTPS, body read included.
fn load() {
    let url = env("KW_URL", "https://kwsearch:7700");
    let qps = env_n("KW_QPS", 20).max(1);
    let secs = env_n("KW_SECS", 0) as u64;
    let stop = env("KW_STOP", "");
    let mut rng = StdRng::seed_from_u64(0x10ad);
    let mut next: Box<dyn FnMut(&mut StdRng) -> Target> = match env("KW_LOAD", "eval").as_str() {
        "eval" => {
            let qs: Value = serde_json::from_str(
                &std::fs::read_to_string(env("KW_QUERIES", "/work/synth/queries.json")).unwrap(),
            )
            .unwrap();
            let all = parse_queries(&qs);
            let user: Uuid = env("KW_EVAL_USER", "00000000-0000-4000-8000-00000000e7a1")
                .parse()
                .unwrap();
            let vault = Uuid::from_u64_pair(fnv(user.as_bytes()), 0);
            let mut i = 0;
            Box::new(move |_: &mut StdRng| {
                i += 1;
                (user, vec![vault], all[i % all.len()].2.clone())
            })
        }
        "gen" => {
            let tenants = env_n("KW_TENANTS", 200);
            let seed = env_n("KW_SEED", 1) as u64;
            Box::new(move |rng: &mut StdRng| {
                let (u, vs) = tenant(rng.random_range(0..tenants), seed);
                let n = rng.random_range(1..4);
                let terms = (0..n).map(|_| gen_dim(rng, &u)).collect();
                (u, vs.to_vec(), terms)
            })
        }
        other => panic!("KW_LOAD {other}: eval or gen"),
    };
    let agent = agent();
    let gap = Duration::from_secs_f64(1.0 / qps as f64);
    let t0 = Instant::now();
    let mut codes: std::collections::BTreeMap<u16, u64> = Default::default();
    let mut ms: Vec<f64> = Vec::new();
    for k in 0u32.. {
        if (secs > 0 && t0.elapsed().as_secs() >= secs)
            || (!stop.is_empty() && Path::new(&stop).exists())
        {
            break;
        }
        if let Some(w) = (t0 + gap * k).checked_duration_since(Instant::now()) {
            std::thread::sleep(w);
        }
        let (u, vs, terms) = next(&mut rng);
        let tok = search_token(&u, &vs);
        let body = json!({"terms": terms, "limit": 40}).to_string();
        let t = Instant::now();
        let (code, _) = req(&agent, &format!("{url}/search"), &tok, &body);
        if code == 200 {
            ms.push(t.elapsed().as_secs_f64() * 1e3);
        }
        *codes.entry(code).or_default() += 1;
    }
    let lat = if ms.is_empty() {
        Value::Null
    } else {
        pct(&mut ms)
    };
    println!(
        "{}",
        json!({"qps": qps, "secs": t0.elapsed().as_secs(), "codes": codes, "lat_ms": lat})
    );
}

/// The cross-tenant users: (user, vault, note ids).
fn xt_user(i: u64) -> (Uuid, Uuid, Vec<Uuid>) {
    let u = Uuid::from_u64_pair(0x7e57_0000, i);
    let v = Uuid::from_u64_pair(0x7e58_0000, i);
    let notes = (0..3)
        .map(|n| Uuid::from_u64_pair(0x7e59_0000 ^ i, n))
        .collect();
    (u, v, notes)
}

/// Term ids EVERY cross-tenant chunk holds (two users of one shard sharing
/// HMAC dims, as task 4c says they do).
const XT_TERMS: [u32; 3] = [1, 2, 3];

fn b64_ids(ids: &[Uuid]) -> String {
    base64::engine::general_purpose::STANDARD
        .encode(ids.iter().flat_map(|u| *u.as_bytes()).collect::<Vec<u8>>())
}

/// Point ids in a search answer.
fn hit_ids(v: &Value) -> Vec<Uuid> {
    v["hits"]
        .as_array()
        .map(|a| {
            a.iter()
                .filter_map(|h| h[0].as_str()?.parse().ok())
                .collect()
        })
        .unwrap_or_default()
}

/// Cross-tenant probe (fuzz). `xtenant seed`: KW_XT_USERS users (600, so
/// many share a shard), each with one vault and 3 notes of 4 chunks; every
/// chunk holds XT_TERMS plus a term of its own. Feed and truth rows, one
/// transaction per user. `xtenant probe`, once the feed is drained: per user
/// A and a shard-mate B (another user when A has none), every way to reach
/// B's data with A's tokens must return only A's own points:
///   own      A's token, A's vault: exactly A's 12 points
///   vault    A's token naming B's vault: nothing
///   both     A's token naming both vaults: only A's points
///   include  A's token, B's note ids as the include filter: nothing
///   notes    A's bulk token, /notes: exactly A's 3 notes
///   bulk     (first 20 users) A's bulk token writes a doc under B's vault
///            AND note id at a high stamp: B's search and /notes are
///            unchanged, A sees the doc only under A's own token, and B's
///            own later pass of that note (lower stamp) still applies
/// Prints the counts; exits 1 on any leak or short answer.
fn xtenant(step: &str) {
    let n = env_n("KW_XT_USERS", 600) as u64;
    let users: Vec<_> = (0..n).map(xt_user).collect();
    let chunk = |note: &Uuid, c: u32| {
        let ts = kwfeed::pack(XT_TERMS.iter().map(|t| (*t, 1)).chain([(1000 + c, 1)]));
        (point_id(note, &ts), ts)
    };
    if step == "seed" {
        let mut c = db();
        for (u, v, notes) in &users {
            let mut t = c.transaction().unwrap();
            insert_truth_user(&mut t, u);
            t.execute(
                "INSERT INTO truth_vaults VALUES ($1,$2) ON CONFLICT DO NOTHING",
                &[v, u],
            )
            .unwrap();
            for (k, note) in notes.iter().enumerate() {
                let docs: Vec<_> = (0..4).map(|j| chunk(note, (k * 4 + j) as u32)).collect();
                let keep: Vec<Uuid> = docs.iter().map(|d| d.0).collect();
                insert_except(&mut t, u, v, note, 1, &keep);
                for d in &docs {
                    insert_chunk(&mut t, u, v, note, d, 1, true);
                }
            }
            t.commit().unwrap();
        }
        println!("{}", json!({"seeded": n}));
        return;
    }
    assert_eq!(step, "probe", "xtenant seed|probe");
    let url = env("KW_URL", "https://kwsearch:7700");
    let agent = agent();
    let mut c = db();
    // Owner of every point, from truth.
    let ids: Vec<Uuid> = users.iter().map(|x| x.0).collect();
    let mut own: HashMap<Uuid, HashSet<Uuid>> = HashMap::new();
    for r in c
        .query(
            "SELECT point_id, user_id FROM truth_chunks WHERE user_id = ANY($1)",
            &[&ids],
        )
        .unwrap()
    {
        own.entry(r.get(1)).or_default().insert(r.get(0));
    }
    let search = |u: &Uuid, vs: &[Uuid], extra: Value| {
        let mut b = json!({"terms": XT_TERMS, "limit": 4096});
        if let Value::Object(m) = extra {
            b.as_object_mut().unwrap().extend(m);
        }
        req(
            &agent,
            &format!("{url}/search"),
            &search_token(u, vs),
            &b.to_string(),
        )
    };
    let bulk_tok = |u: &Uuid| token(&json!({"s": "bulk", "u": u}).to_string());
    let notes_of = |u: &Uuid| -> (u16, HashSet<Uuid>) {
        let (code, v) = req(
            &agent,
            &format!("{url}/notes"),
            &bulk_tok(u),
            r#"{"limit":10000}"#,
        );
        let set = v["notes"]
            .as_array()
            .map(|a| {
                a.iter()
                    .filter_map(|n| n[0].as_str()?.parse().ok())
                    .collect()
            })
            .unwrap_or_default();
        (code, set)
    };
    let mut leaks: Vec<String> = Vec::new();
    let mut short = 0u64;
    let mut checks = 0u64;
    let mut mates = 0u64;
    let empty = HashSet::new();
    let foreign = |a: &Uuid, hits: &[Uuid], own: &HashMap<Uuid, HashSet<Uuid>>| {
        hits.iter()
            .filter(|p| !own.get(a).unwrap_or(&empty).contains(p))
            .count()
    };
    for (i, (a, va, na)) in users.iter().enumerate() {
        let mate = (1..n as usize)
            .map(|d| (i + d) % n as usize)
            .find(|j| shard_of(&users[*j].0) == shard_of(a));
        mates += mate.is_some() as u64;
        let j = mate.unwrap_or((i + 1) % n as usize);
        let (b, vb, nb) = &users[j];
        let mine = own.get(a).cloned().unwrap_or_default();
        let probes: [(&str, Vec<Uuid>, Value); 4] = [
            ("own", vec![*va], json!({})),
            ("vault", vec![*vb], json!({})),
            ("both", vec![*va, *vb], json!({})),
            ("include", vec![*va], json!({"include_b64": b64_ids(nb)})),
        ];
        for (name, vs, extra) in probes {
            checks += 1;
            let (code, v) = search(a, &vs, extra);
            let hits = hit_ids(&v);
            let bad = foreign(a, &hits, &own);
            if code != 200 || bad > 0 {
                leaks.push(format!(
                    "{name} user {i} mate {j}: status {code}, {bad} foreign hits"
                ));
            }
            let want = matches!(name, "own" | "both");
            if want && hits.iter().collect::<HashSet<_>>() != mine.iter().collect::<HashSet<_>>() {
                short += 1;
            }
            if !want && !hits.is_empty() && bad == 0 {
                leaks.push(format!(
                    "{name} user {i}: {} hits on a filter naming only B",
                    hits.len()
                ));
            }
        }
        checks += 1;
        let (code, listed) = notes_of(a);
        if code != 200 || listed != na.iter().copied().collect::<HashSet<_>>() {
            leaks.push(format!("notes user {i}: status {code}, listed {listed:?}"));
        }
        if i < 20 {
            checks += 1;
            let before_b = hit_ids(&search(b, &[*vb], json!({})).1);
            let (_, notes_b) = notes_of(b);
            let p = Uuid::from_u64_pair(0x7e5a_0000, i as u64);
            let ts = kwfeed::pack(XT_TERMS.iter().map(|t| (*t, 1)));
            let xmax: String = c
                .query_one("SELECT pg_snapshot_xmax(pg_current_snapshot())::text", &[])
                .unwrap()
                .get(0);
            let body = json!({"age_ms": 0, "notes": [{
                "vault": vb, "note": nb[0], "stamp": 1_000_000, "xmax": xmax.parse::<u64>().unwrap(),
                "keep_b64": b64_ids(&[p]),
                "docs": [{"point": p, "terms_b64": base64::engine::general_purpose::STANDARD.encode(&ts)}]}]});
            let (code, v) = req(
                &agent,
                &format!("{url}/bulk"),
                &bulk_tok(a),
                &body.to_string(),
            );
            if code != 200 {
                leaks.push(format!(
                    "bulk user {i}: forged write refused with {code} {v}"
                ));
            }
            let after_b = hit_ids(&search(b, &[*vb], json!({})).1);
            let (_, notes_b2) = notes_of(b);
            if after_b.iter().collect::<HashSet<_>>() != before_b.iter().collect::<HashSet<_>>()
                || notes_b2 != notes_b
            {
                leaks.push(format!(
                    "bulk user {i} into mate {j}: B's search {} -> {} hits, notes {} -> {}",
                    before_b.len(),
                    after_b.len(),
                    notes_b.len(),
                    notes_b2.len()
                ));
            }
            let seen_a = hit_ids(&search(a, &[*vb], json!({})).1);
            if seen_a != vec![p] {
                leaks.push(format!(
                    "bulk user {i}: A's doc under A's token naming B's vault: {seen_a:?}"
                ));
            }
            // B re-sends its own note at stamp 2: A's stamp 1,000,000 on the
            // same note id must not mark it stale (markers are per tenant).
            let docs: Vec<_> = (0..4).map(|k| chunk(&nb[0], k)).collect();
            let keep: Vec<Uuid> = docs.iter().map(|d| d.0).collect();
            let body = json!({"age_ms": 0, "notes": [{
                "vault": vb, "note": nb[0], "stamp": 2, "xmax": xmax.parse::<u64>().unwrap(),
                "keep_b64": b64_ids(&keep),
                "docs": docs.iter().map(|(p, ts)| json!({"point": p,
                        "terms_b64": base64::engine::general_purpose::STANDARD.encode(ts)})).collect::<Vec<_>>()}]});
            let (code, v) = req(
                &agent,
                &format!("{url}/bulk"),
                &bulk_tok(b),
                &body.to_string(),
            );
            if code != 200 || v["applied"].as_u64() != Some(1) {
                leaks.push(format!(
                    "bulk user {i}: B's own pass after A's forged one: {code} {v}"
                ));
            }
        }
    }
    println!(
        "{}",
        json!({"users": n, "shard_mates": mates, "checks": checks, "leaks": leaks.len(),
               "short": short, "leak_sample": leaks.iter().take(5).collect::<Vec<_>>()})
    );
    if !leaks.is_empty() || short > 0 {
        std::process::exit(1);
    }
}

/// The app's reconcile, harness side (upgrade): every live truth user's
/// notes pushed through POST /bulk with the user's bulk token, like
/// `Engram.Workers.ReconcileKeywordIndex` on a full walk. One snapshot per
/// user (its xmax rides along, `age_ms` measured from the read); batches of
/// up to 500 notes, each a whole pass: its full point set and its docs, at
/// the note's truth stamp. Prints totals; exits 1 if a batch is refused.
fn reconcile() {
    let url = env("KW_URL", "https://kwsearch:7700");
    let agent = agent();
    let mut c = db();
    let users: Vec<Uuid> = c
        .query("SELECT user_id FROM truth_users WHERE NOT dead", &[])
        .unwrap()
        .iter()
        .map(|r| r.get(0))
        .collect();
    let b64 = base64::engine::general_purpose::STANDARD;
    let (mut notes_sent, mut refused, mut docs, mut bytes) = (0u64, 0u64, 0u64, 0u64);
    let t0 = Instant::now();
    let mut tot: HashMap<&str, u64> = HashMap::new();
    for u in &users {
        let mut t = c
            .build_transaction()
            .isolation_level(postgres::IsolationLevel::RepeatableRead)
            .start()
            .unwrap();
        let read_at = Instant::now();
        let xmax: String = t
            .query_one("SELECT pg_snapshot_xmax(pg_current_snapshot())::text", &[])
            .unwrap()
            .get(0);
        let rows = t
            .query(
                "SELECT c.note_id, c.vault_id, coalesce(n.stamp, 1), c.point_id, c.terms
                 FROM truth_chunks c LEFT JOIN truth_notes n USING (note_id)
                 WHERE c.user_id = $1 ORDER BY c.note_id",
                &[u],
            )
            .unwrap();
        t.commit().unwrap();
        let mut notes: Vec<Value> = Vec::new();
        let mut at = 0;
        while at < rows.len() {
            let note: Uuid = rows[at].get(0);
            let end = rows[at..]
                .iter()
                .position(|r| r.get::<_, Uuid>(0) != note)
                .map_or(rows.len(), |k| at + k);
            let part = &rows[at..end];
            docs += part.len() as u64;
            bytes += part
                .iter()
                .map(|r| r.get::<_, &[u8]>(4).len() as u64)
                .sum::<u64>();
            let keep: Vec<Uuid> = part.iter().map(|r| r.get(3)).collect();
            notes.push(json!({
                "vault": part[0].get::<_, Uuid>(1), "note": note, "stamp": part[0].get::<_, i64>(2),
                "xmax": xmax.parse::<u64>().unwrap(), "keep_b64": b64_ids(&keep),
                "docs": part.iter().map(|r| json!({"point": r.get::<_, Uuid>(3),
                        "terms_b64": b64.encode(r.get::<_, &[u8]>(4))})).collect::<Vec<_>>(),
            }));
            at = end;
        }
        for batch in notes.chunks(500) {
            let body = json!({"age_ms": read_at.elapsed().as_millis() as u64, "notes": batch});
            let tok = token(&json!({"s": "bulk", "u": u}).to_string());
            match req(&agent, &format!("{url}/bulk"), &tok, &body.to_string()) {
                (200, v) => {
                    for k in ["applied", "stale", "tomb", "malformed"] {
                        *tot.entry(k).or_default() += v[k].as_u64().unwrap_or(0);
                    }
                }
                (code, v) => {
                    refused += 1;
                    eprintln!("reconcile: user {u} batch refused: {code} {v}");
                }
            }
            notes_sent += batch.len() as u64;
        }
    }
    let secs = t0.elapsed().as_secs_f64();
    println!(
        "{}",
        json!({"users": users.len(), "notes": notes_sent, "docs": docs, "term_mb": bytes as f64 / 1e6,
               "secs": (secs * 10.0).round() / 10.0, "docs_per_s": (docs as f64 / secs).round(),
               "mb_per_s": ((bytes as f64 / 1e6 / secs) * 100.0).round() / 100.0,
               "refused": refused, "result": tot})
    );
    if refused > 0 {
        std::process::exit(1);
    }
}

fn search_ids(
    agent: &ureq::Agent,
    url: &str,
    user: &Uuid,
    vault: &Uuid,
    terms: &[u32],
) -> Vec<Uuid> {
    let r = post(
        agent,
        url,
        &search_token(user, &[*vault]),
        &json!({"terms": terms, "limit": 100}).to_string(),
    );
    r["hits"]
        .as_array()
        .unwrap()
        .iter()
        .map(|h| h[0].as_str().unwrap().parse().unwrap())
        .collect()
}

fn wait_rounds() {
    std::thread::sleep(Duration::from_millis(env_n("KW_WAIT_MS", 2500) as u64));
}

/// (1) A lower xid committing after a higher one is still applied, and the
/// reader holds its cursor below the open transaction meanwhile. (2) A late
/// upsert (higher xid, committed BEFORE a delete_user / delete_vault with a
/// lower xid) never resurrects docs: the tombstone drops it. (3, with
/// KW_LATE_USER after a restart) tombstones survived the restart.
/// (4) `pg_current_xact_id()` inside a savepoint returns the top-level xid.
fn xidtest() {
    let url = env("KW_URL", "https://kwsearch:7700");
    let agent = agent();
    let run = Uuid::from_u128(rand::random()).as_u64_pair().0;
    let terms = |u: &Uuid| kwfeed::pack([(fnv(u.as_bytes()) as u32, 2)]);
    let term = |u: &Uuid| vec![fnv(u.as_bytes()) as u32];
    let mut report = serde_json::Map::new();

    if let Ok(u) = std::env::var("KW_LATE_USER") {
        let u: Uuid = u.parse().unwrap();
        let (hi, lo) = u.as_u64_pair();
        let (v, n, p) = (
            Uuid::from_u64_pair(hi, lo + 1),
            Uuid::from_u64_pair(hi, lo + 2),
            Uuid::from_u64_pair(hi, lo + 9),
        );
        let mut c = db();
        let mut t = c.transaction().unwrap();
        insert_feed(
            &mut t,
            &u,
            kwfeed::UPSERT,
            Some(&v),
            Some(&n),
            Some(&p),
            9,
            Some(&terms(&u)),
        );
        t.commit().unwrap();
        wait_rounds();
        let after = search_ids(&agent, &url, &u, &v, &term(&u));
        println!(
            "{}",
            json!({"upsert_after_restart_for_deleted_user": u, "visible": after.len(), "pass": after.is_empty()})
        );
        std::process::exit(if after.is_empty() { 0 } else { 1 });
    }

    let (u, v, n) = (
        Uuid::from_u64_pair(run, 1),
        Uuid::from_u64_pair(run, 2),
        Uuid::from_u64_pair(run, 3),
    );
    let (pa, pb) = (Uuid::from_u64_pair(run, 10), Uuid::from_u64_pair(run, 11));
    let (mut ca, mut cb, mut probe) = (db(), db(), db());
    let mut ta = ca.transaction().unwrap();
    insert_feed(
        &mut ta,
        &u,
        kwfeed::UPSERT,
        Some(&v),
        Some(&n),
        Some(&pa),
        1,
        Some(&terms(&u)),
    );
    let seq_a: i64 = ta
        .query_one(
            "SELECT max(seq) FROM keyword_feed WHERE point_id=$1",
            &[&pa],
        )
        .unwrap()
        .get(0);
    let mut tb = cb.transaction().unwrap();
    insert_feed(
        &mut tb,
        &u,
        kwfeed::UPSERT,
        Some(&v),
        Some(&n),
        Some(&pb),
        1,
        Some(&terms(&u)),
    );
    let seq_b: i64 = tb
        .query_one(
            "SELECT max(seq) FROM keyword_feed WHERE point_id=$1",
            &[&pb],
        )
        .unwrap()
        .get(0);
    tb.commit().unwrap();
    wait_rounds();
    let mid = search_ids(&agent, &url, &u, &v, &term(&u));
    let naive_max: i64 = probe
        .query_one("SELECT max(seq) FROM keyword_feed", &[])
        .unwrap()
        .get(0);
    ta.commit().unwrap();
    wait_rounds();
    let after = search_ids(&agent, &url, &u, &v, &term(&u));
    let ok1 =
        !mid.contains(&pb) && !mid.contains(&pa) && after.contains(&pa) && after.contains(&pb);
    report.insert(
        "lower_xid_commits_later".into(),
        json!({"seq_a": seq_a, "seq_b": seq_b,
        "naive_skips_a": naive_max >= seq_b && seq_a < seq_b, "visible_while_a_open": mid.len(),
        "visible_after_a_commits": after.len(), "pass": ok1}),
    );

    let mut ok2 = true;
    for (label, op) in [
        ("delete_user", kwfeed::DELETE_USER),
        ("delete_vault", kwfeed::DELETE_VAULT),
    ] {
        let k = if op == kwfeed::DELETE_USER { 100 } else { 200 };
        let (u, v, n) = (
            Uuid::from_u64_pair(run, k),
            Uuid::from_u64_pair(run, k + 1),
            Uuid::from_u64_pair(run, k + 2),
        );
        let (p0, late) = (
            Uuid::from_u64_pair(run, k + 3),
            Uuid::from_u64_pair(run, k + 4),
        );
        let mut c0 = db();
        let mut t0 = c0.transaction().unwrap();
        insert_feed(
            &mut t0,
            &u,
            kwfeed::UPSERT,
            Some(&v),
            Some(&n),
            Some(&p0),
            1,
            Some(&terms(&u)),
        );
        t0.commit().unwrap();
        wait_rounds();
        let before = search_ids(&agent, &url, &u, &v, &term(&u));
        let (mut cc, mut cd) = (db(), db());
        let mut tc = cc.transaction().unwrap();
        let xid_c: String = tc
            .query_one("SELECT pg_current_xact_id()::text", &[])
            .unwrap()
            .get(0);
        let mut td = cd.transaction().unwrap();
        insert_feed(
            &mut td,
            &u,
            kwfeed::UPSERT,
            Some(&v),
            Some(&n),
            Some(&late),
            2,
            Some(&terms(&u)),
        );
        let xid_d: String = td
            .query_one("SELECT pg_current_xact_id()::text", &[])
            .unwrap()
            .get(0);
        td.commit().unwrap();
        insert_feed(
            &mut tc,
            &u,
            op,
            Some(&v).filter(|_| op == kwfeed::DELETE_VAULT),
            None,
            None,
            0,
            None,
        );
        tc.commit().unwrap();
        wait_rounds();
        let after = search_ids(&agent, &url, &u, &v, &term(&u));
        let ok = before == vec![p0]
            && after.is_empty()
            && xid_c.parse::<u64>().unwrap() < xid_d.parse::<u64>().unwrap();
        ok2 &= ok;
        report.insert(
            label.into(),
            json!({"before": before.len(), "after": after.len(), "pass": ok, "user": u}),
        );
    }

    // (4) Nested `with_tenant` transactions are savepoints; the feed row's
    // xid default must be the top-level xid, or commit-safe reads break.
    let mut c = db();
    let mut t = c.transaction().unwrap();
    let top: String = t
        .query_one("SELECT pg_current_xact_id()::text", &[])
        .unwrap()
        .get(0);
    let mut sp = t.transaction().unwrap();
    let inner: String = sp
        .query_one("SELECT pg_current_xact_id()::text", &[])
        .unwrap()
        .get(0);
    sp.commit().unwrap();
    t.rollback().unwrap();
    let ok4 = top == inner;
    report.insert("savepoint_xid_is_top_level".into(), json!({"pass": ok4}));

    report.insert("pass".into(), json!(ok1 && ok2 && ok4));
    println!("{}", Value::Object(report));
    if !(ok1 && ok2 && ok4) {
        std::process::exit(1);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn small() -> Synth {
        Synth {
            chunks: 3000,
            notes: 2219,
            vocab: 200_000,
            queries: 1000,
            seed: 42,
        }
    }

    /// Writes both files and reads them back exactly as load_eval and
    /// bench do (read_to_string, then the shared parsers).
    fn round_trip(s: &Synth) -> (String, Vec<CorpusRow>, Vec<Query>) {
        let dir = tempfile::tempdir().unwrap();
        let (c, q) = (
            dir.path().join("corpus.jsonl"),
            dir.path().join("queries.json"),
        );
        let mut f = std::fs::File::create(&c).unwrap();
        s.corpus(&mut f).unwrap();
        std::fs::write(&q, s.queries().to_string()).unwrap();
        let text = std::fs::read_to_string(&c).unwrap();
        let rows = parse_corpus(&text);
        let qs: Value = serde_json::from_str(&std::fs::read_to_string(&q).unwrap()).unwrap();
        (text, rows, parse_queries(&qs))
    }

    #[test]
    fn synth_corpus_round_trips_through_load_eval_parsing() {
        let s = small();
        let (text, rows, _) = round_trip(&s);
        assert_eq!(rows.len(), s.chunks);
        let mut lens = Vec::new();
        let mut notes = HashSet::new();
        for ((line, (id, note, packed)), want_id) in text.lines().zip(&rows).zip(0u64..) {
            assert_eq!(*id, want_id);
            assert!(*note < s.notes, "note {note} >= KW_NOTES");
            notes.insert(*note);
            let v: Value = serde_json::from_str(line).unwrap();
            let pairs = kwfeed::unpack(packed).unwrap();
            // Distinct ids: packing merged nothing, and the counts survived.
            assert_eq!(pairs.len(), v["terms"].as_array().unwrap().len());
            assert!(pairs.iter().all(|p| (1..=4).contains(&p.1)));
            let want: u64 = v["tf"]
                .as_array()
                .unwrap()
                .iter()
                .map(|x| x.as_u64().unwrap())
                .sum();
            assert_eq!(pairs.iter().map(|p| p.1 as u64).sum::<u64>(), want);
            lens.push(pairs.len());
        }
        // chunks >= notes: every note has chunks.
        assert_eq!(notes.len() as u64, s.notes);
        let mean = lens.iter().sum::<usize>() as f64 / lens.len() as f64;
        assert!(
            (150.0..195.0).contains(&mean),
            "mean terms per chunk {mean}"
        );
        assert!(lens.iter().all(|n| (1..=1150).contains(n)));
        assert!(*lens.iter().max().unwrap() > 600, "no long chunks");
    }

    #[test]
    fn synth_queries_round_trip_through_bench_parsing() {
        let s = small();
        let (_, rows, qs) = round_trip(&s);
        assert_eq!(qs.len(), 1000);
        let indexed: HashSet<u32> = rows
            .iter()
            .flat_map(|r| kwfeed::unpack(&r.2).unwrap().into_iter().map(|p| p.0))
            .collect();
        let mut hit = 0;
        for (i, (qid, set, terms)) in qs.iter().enumerate() {
            assert_eq!(qid, &format!("s{i}"));
            assert_eq!(set, "synth");
            assert!((1..=6).contains(&terms.len()));
            assert_eq!(terms.iter().collect::<HashSet<_>>().len(), terms.len());
            hit += terms.iter().any(|t| indexed.contains(t)) as usize;
        }
        // Mostly frequent-to-mid terms: nearly every query matches something.
        assert!(
            hit > 950,
            "only {hit} of 1000 queries share a term with the corpus"
        );
    }

    #[test]
    fn synth_is_deterministic_and_seeded() {
        let (a, _, qa) = round_trip(&small());
        let (b, _, qb) = round_trip(&small());
        assert_eq!(a, b);
        assert_eq!(qa, qb);
        let (c, _, _) = round_trip(&Synth {
            seed: 43,
            ..small()
        });
        assert_ne!(a, c);
    }
}

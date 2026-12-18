//! Commit-safe `keyword_feed` reader and the writer loop.
//!
//! A bigserial is not commit-ordered: seq 101 can commit after 102. So each
//! read takes xmin of a fresh snapshot and reads only rows with xid < xmin
//! (every such transaction has finished; no new row can get a lower xid),
//! ordered by (xid, seq). Ops are idempotent, so at-least-once is enough.
//!
//! The connection is TLS only, verified against the configured CA bundle
//! and the server's host name (security F6: `verify-full`).

use crate::budget::WriterBudget;
use crate::pool::WriterPool;
use crate::row::Row;
use crate::shard::{
    format_of, shard_of, Format, Shard, GEN_SCHEMA_VERSION, REKEY_SETTLE_S, SCHEMA_VERSION, SHARDS,
};
use postgres::config::SslMode;
use postgres::Client;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering::Relaxed};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use uuid::Uuid;

/// Heap a round's rows may hold (`row_bytes`). The row window alone let a
/// catch-up round of 200k big chunks (~1.6 KiB of terms each) hold ~300
/// MiB under a 700 MiB cap.
pub const MAX_ROUND_BYTES: usize = 64 << 20;

/// Heap one read row holds: its terms, its keep set, and the struct.
fn row_bytes(r: &Row) -> usize {
    std::mem::size_of::<Row>()
        + r.terms.as_ref().map_or(0, |t| t.len())
        + r.keep.as_ref().map_or(0, |k| k.len() * 16)
}

/// The next round's row window: doubled (up to `max`) after a full round,
/// kept after one cut by `MAX_ROUND_BYTES` (still a backlog), back to
/// `base` once the backlog is gone.
fn next_window(window: usize, rows: usize, bytes: usize, base: usize, max: usize) -> usize {
    if rows >= window {
        (window * 2).min(max)
    } else if bytes >= MAX_ROUND_BYTES {
        window
    } else {
        base
    }
}

pub fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs()
}

const SNAPSHOT: &str =
    "SELECT pg_snapshot_xmin(s)::text, pg_snapshot_xmax(s)::text FROM pg_current_snapshot() s";

// The read lives in its own file so an Elixir test can run the exact text
// in CI (test/engram/keyword_store/tantivy_feed_read_sql_test.exs).
// `xid::text` is aliased there: unaliased, the output column is named `xid`
// and `ORDER BY xid` sorts by that TEXT ("1000" < "883") while the WHERE
// compares the real xid8, so the cursor skipped rows for good once xids
// crossed a digit-count boundary.
const READ: &str = include_str!("../sql/read.sql");

const HORIZON: &str = "SELECT xid::text AS xid_text, seq FROM keyword_feed_horizon WHERE id = 1";

const DELETIONS: &str = "SELECT xid::text AS xid_text, user_id, op, vault_id, note_id
  FROM keyword_deletions WHERE xid >= $1::text::xid8 ORDER BY xid, seq";

/// One read: the rows, the snapshot's xmin (every row below it that exists
/// is visible) and whether the read came back short (feed drained to xmin).
pub struct Read {
    pub rows: Vec<Row>,
    pub xmin: u64,
    pub drained: bool,
}

pub fn read(db: &mut Client, cursor: (u64, i64), limit: i64) -> Result<Read, postgres::Error> {
    let snap = db.query_one(SNAPSHOT, &[])?;
    let xmin: String = snap.get(0);
    let xmax: u64 = snap.get::<_, String>(1).parse().unwrap_or(u64::MAX);
    let rows = db.query(READ, &[&cursor.0.to_string(), &cursor.1, &xmin, &limit])?;
    let drained = (rows.len() as i64) < limit;
    let rows = rows
        .iter()
        .map(|r| Row {
            seq: r.get(0),
            xid: r.get::<_, String>(1).parse().unwrap_or(0),
            xmax,
            user: r.get(2),
            gen: r.get(3),
            op: r.get(4),
            vault: r.get(5),
            note: r.get(6),
            point: r.get(7),
            stamp: r.get(8),
            terms: r.get(9),
            keep: r.get(10),
        })
        .collect();
    Ok(Read {
        rows,
        xmin: xmin.parse().unwrap_or(0),
        drained,
    })
}

/// TLS connection to the feed database.
pub fn connect(url: &str, password: Option<&str>, ca_file: &Path) -> Result<Client, String> {
    let roots = crate::pem::root_store(ca_file).map_err(|e| format!("CA bundle: {e}"))?;
    let tls = rustls::ClientConfig::builder_with_provider(Arc::new(
        rustls::crypto::ring::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .map_err(|e| e.to_string())?
    .with_root_certificates(roots)
    .with_no_client_auth();
    let mut cfg: postgres::Config = url.parse().map_err(|e: postgres::Error| e.to_string())?;
    // Whatever the URL says: TLS or no connection.
    cfg.ssl_mode(SslMode::Require);
    if let Some(p) = password {
        cfg.password(p);
    }
    cfg.connect(tokio_postgres_rustls::MakeRustlsConnect::new(tls))
        .map_err(|e| e.to_string())
}

/// One generation's 256 shards (generation = index set: the 1x chunk set
/// now, the 2x one beside it in P3).
pub struct Shards {
    pub shards: Vec<Arc<Shard>>,
    pub format: Format,
}

impl Shards {
    pub fn open(dir: &Path, pool: &Arc<WriterPool>, format: Format) -> tantivy::Result<Shards> {
        if format == Format::V2 {
            check_gen_schema(dir)?;
        }
        let shards = (0..SHARDS)
            .map(|i| {
                let s = Arc::new(Shard::open_as(
                    &dir.join(format!("s{i:03}")),
                    pool.clone(),
                    format,
                )?);
                pool.register(&s);
                Ok::<_, tantivy::TantivyError>(s)
            })
            .collect::<tantivy::Result<_>>()?;
        Ok(Shards { shards, format })
    }

    pub fn of(&self, user: &Uuid) -> &Shard {
        &self.shards[shard_of(user)]
    }
}

/// Which copy of the index this is. A new epoch starts with an empty index
/// and after a feed gap: either way rows the feed no longer holds are
/// missing, so the node is `rebuilding` (not ready) until the app's
/// reconcile has pushed every user through the bulk endpoint for THIS epoch
/// and said so (`POST /rebuilt`). The app keys its "loaded" state by epoch,
/// so a new epoch is a full reload with no operator step.
#[derive(serde::Serialize, serde::Deserialize, Clone, Debug, PartialEq)]
pub struct Epoch {
    pub id: String,
    pub rebuilding: bool,
}

pub struct Index {
    pub dir: PathBuf,
    pub gens: BTreeMap<i16, Shards>,
    pub epoch: Mutex<Epoch>,
    /// At most `max_writers` (`KW_MAX_WRITERS`) shard writers open at once,
    /// over every generation and every path that writes.
    pub pool: Arc<WriterPool>,
}

impl Index {
    pub fn open(dir: &Path, gens: &[i16], max_writers: usize) -> tantivy::Result<Index> {
        check_schema(dir)?;
        let pool = WriterPool::new(max_writers);
        let gens = gens
            .iter()
            .map(|g| {
                let shards = Shards::open(&dir.join(format!("g{g}")), &pool, format_of(*g))?;
                Ok((*g, shards))
            })
            .collect::<tantivy::Result<_>>()?;
        let epoch = match std::fs::read_to_string(dir.join("epoch")) {
            Ok(s) => serde_json::from_str(&s).map_err(|e| {
                tantivy::TantivyError::InvalidArgument(format!("unreadable epoch file: {e}"))
            })?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                let e = new_epoch();
                save_epoch(dir, &e)?;
                e
            }
            Err(e) => return Err(e.into()),
        };
        Ok(Index {
            dir: dir.to_path_buf(),
            gens,
            epoch: Mutex::new(epoch),
            pool,
        })
    }

    pub fn epoch(&self) -> Epoch {
        self.epoch.lock().unwrap().clone()
    }

    /// A feed gap: data is missing, so a new epoch, rebuilding.
    pub fn begin_rebuild(&self) -> std::io::Result<Epoch> {
        let mut e = self.epoch.lock().unwrap();
        let next = new_epoch();
        save_epoch(&self.dir, &next)?;
        *e = next.clone();
        Ok(next)
    }

    /// The reconcile finished a full load of `id`. False when `id` is not
    /// the current epoch (a load that began before a newer gap).
    pub fn finish_rebuild(&self, id: &str) -> std::io::Result<bool> {
        let mut e = self.epoch.lock().unwrap();
        if e.id != id {
            return Ok(false);
        }
        let done = Epoch {
            id: e.id.clone(),
            rebuilding: false,
        };
        save_epoch(&self.dir, &done)?;
        *e = done;
        Ok(true)
    }

    pub fn all(&self) -> impl Iterator<Item = &Shard> {
        self.gens
            .values()
            .flat_map(|s| s.shards.iter().map(|s| &**s))
    }

    /// Where a restart resumes: the lowest committed shard cursor, or the
    /// `round` file (written after every fully committed round) when higher.
    pub fn resume(&self) -> (u64, i64) {
        let low = self.all().map(|s| s.cursor()).min().unwrap_or_default();
        std::fs::read_to_string(self.dir.join("round"))
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .map_or(low, |r: (u64, i64)| r.max(low))
    }

    pub fn save_round(&self, cursor: (u64, i64)) -> std::io::Result<()> {
        save_file(&self.dir, "round", &serde_json::to_string(&cursor).unwrap())
    }
}

/// An index written under another `SCHEMA_VERSION` (or before the version
/// file existed) is dropped: its shard dirs, epoch and round go, so the open
/// starts a new, rebuilding epoch and the reconcile reloads it. Only those
/// known entries are removed. The version file is written last, so a crash
/// mid-reset resets again on the next start.
fn check_schema(dir: &Path) -> std::io::Result<()> {
    let want = SCHEMA_VERSION.to_string();
    match std::fs::read_to_string(dir.join("schema")) {
        Ok(v) if v.trim() == want => return Ok(()),
        Ok(_) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(e),
    }
    std::fs::create_dir_all(dir)?;
    for entry in std::fs::read_dir(dir)? {
        let entry = entry?;
        let name = entry.file_name();
        let name = name.to_string_lossy();
        let gen_dir = name
            .strip_prefix('g')
            .is_some_and(|g| g.parse::<i16>().is_ok());
        if gen_dir && entry.file_type()?.is_dir() {
            eprintln!("kwsearch: dropping {name}: index schema is not v{want}");
            std::fs::remove_dir_all(entry.path())?;
        } else if name == "epoch" || name == "round" {
            std::fs::remove_file(entry.path())?;
        }
    }
    save_file(dir, "schema", &want)
}

/// A v2 generation dir written under another `GEN_SCHEMA_VERSION` (or
/// none) loses its shard dirs, and only those: the root `schema` file and
/// every other generation are untouched, so a binary from before v2 rolled
/// back onto this index still finds root `schema` at `SCHEMA_VERSION` and
/// keeps generation 1. The version file is written last, as in
/// `check_schema`. A reset generation is empty until it is reloaded.
pub(crate) fn check_gen_schema(dir: &Path) -> std::io::Result<()> {
    let want = GEN_SCHEMA_VERSION.to_string();
    match std::fs::read_to_string(dir.join("schema")) {
        Ok(v) if v.trim() == want => return Ok(()),
        Ok(_) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(e),
    }
    std::fs::create_dir_all(dir)?;
    for entry in std::fs::read_dir(dir)? {
        let entry = entry?;
        let name = entry.file_name();
        let name = name.to_string_lossy();
        let shard_dir = name.strip_prefix('s').is_some_and(|i| i.parse::<u16>().is_ok());
        if shard_dir && entry.file_type()?.is_dir() {
            std::fs::remove_dir_all(entry.path())?;
        }
    }
    eprintln!("kwsearch: {dir:?} reset: generation schema is not v{want}");
    save_file(dir, "schema", &want)
}

fn new_epoch() -> Epoch {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    Epoch {
        id: format!("{nanos:x}"),
        rebuilding: true,
    }
}

fn save_epoch(dir: &Path, e: &Epoch) -> std::io::Result<()> {
    std::fs::create_dir_all(dir)?;
    save_file(dir, "epoch", &serde_json::to_string(e).unwrap())
}

/// Write-then-rename, fsynced: a crash leaves the old file or the new one.
fn save_file(dir: &Path, name: &str, body: &str) -> std::io::Result<()> {
    let tmp = dir.join(format!("{name}.tmp"));
    std::fs::write(&tmp, body)?;
    std::fs::File::open(&tmp)?.sync_all()?;
    std::fs::rename(tmp, dir.join(name))
}

#[derive(Default)]
pub struct Stats {
    /// Boot restore done and no feed gap: /search may answer.
    pub ready: AtomicBool,
    /// The feed trim deleted rows this node never applied (max age): the
    /// index is missing data until a rebuild.
    pub gap: AtomicBool,
    pub cursor_xid: AtomicU64,
    pub cursor_seq: AtomicU64,
    /// Unix seconds the feed was last read to its end.
    pub drained_at: AtomicU64,
    pub rows: AtomicU64,
    pub rounds: AtomicU64,
    pub commits: AtomicU64,
    pub writers_open: AtomicU64,
    pub skipped_stale: AtomicU64,
    pub filled_stale: AtomicU64,
    pub skipped_tomb: AtomicU64,
    pub skipped_gen: AtomicU64,
    pub skipped_malformed: AtomicU64,
    pub purges: AtomicU64,
    pub restored_deletes: AtomicU64,
    pub searches: AtomicU64,
    pub search_errors: AtomicU64,
    pub unauthorized: AtomicU64,
    pub window: AtomicU64,
    /// Notes applied through POST /bulk.
    pub bulk_notes: AtomicU64,
    /// Shard commits that wrote (feed and bulk), and purge merges.
    pub commit_time: crate::metrics::Hist,
    pub purge_time: crate::metrics::Hist,
    /// Requests by route and status, latency, in flight.
    pub http: crate::metrics::Http,
}

impl Stats {
    pub fn lag_s(&self) -> u64 {
        now().saturating_sub(self.drained_at.load(Relaxed))
    }
}

pub struct Cfg {
    pub url: String,
    pub password: Option<String>,
    pub ca_file: PathBuf,
    pub batch: i64,
    /// Rows per round when caught up; doubles under backlog up to `max_window`.
    pub window: usize,
    pub max_window: usize,
    pub round: Duration,
    pub writer: WriterBudget,
    pub writer_idle: Duration,
    pub tomb_ttl_s: u64,
    /// Force-merge a shard whose oldest unpurged delete is older than this.
    pub purge_after_s: u64,
}

fn connect_retry(cfg: &Cfg) -> Client {
    loop {
        match connect(&cfg.url, cfg.password.as_deref(), &cfg.ca_file) {
            Ok(c) => return c,
            Err(e) => {
                eprintln!("feed connect failed: {e}");
                std::thread::sleep(Duration::from_secs(2));
            }
        }
    }
}

/// Applies the durable deletion log when the feed has a gap for this node
/// (rows it never applied were trimmed: a node restored from a snapshot, or
/// one that fell past the maximum feed age). Without it a restored snapshot
/// would serve docs deleted after it was taken (R3 "Failures"). Every delete
/// at or above a shard's cursor xid is applied as a hard delete.
///
/// Only on a gap, never on a normal restart: the log has no note stamps, so
/// replaying a note delete could remove a newer pass of the note that took a
/// lower xid and is already applied. On a gap the node stays down until a
/// rebuild re-creates every live doc, so deleting too much is harmless and
/// deleting too little is what this prevents.
pub fn restore(db: &mut Client, index: &Index, cfg: &Cfg, stats: &Stats) -> Result<u64, String> {
    let low = index.all().map(|s| s.cursor().0).min().unwrap_or(0);
    let rows = db
        .query(DELETIONS, &[&low.to_string()])
        .map_err(|e| e.to_string())?;
    let now = now();
    let mut n = 0;
    for r in rows {
        let xid: u64 = r.get::<_, String>(0).parse().unwrap_or(0);
        let user: Uuid = r.get(1);
        let (op, vault, note): (i16, Option<Uuid>, Option<Uuid>) = (r.get(2), r.get(3), r.get(4));
        for shards in index.gens.values() {
            let s = shards.of(&user);
            if xid >= s.cursor().0
                && s.apply_deletion(op, &user, vault, note, cfg.writer, now)
                    .map_err(|e| e.to_string())?
            {
                n += 1;
            }
        }
    }
    for s in index.all() {
        let c = s.cursor();
        if s.commit(c, 0, now, cfg.tomb_ttl_s)
            .map_err(|e| e.to_string())?
        {
            s.purge(cfg.writer).map_err(|e| e.to_string())?;
            s.commit(c, 0, now, cfg.tomb_ttl_s)
                .map_err(|e| e.to_string())?;
            s.close_writer();
        }
    }
    stats.restored_deletes.store(n, Relaxed);
    Ok(n)
}

/// The writer loop: boot restore, then rounds forever. Never returns; any
/// error panics, and `main` turns a panic here into a process exit so the
/// supervisor restarts it and /health cannot report a frozen index as up.
///
/// One round: read up to `window` rows or until the feed is drained or
/// `round` elapses, then walk the shards in order: apply that shard's rows,
/// commit it with the round's end cursor (the writer pool caps how many
/// stay open, `pool`). A crash at any point
/// leaves each shard at its last commit; the next start replays from
/// `resume()` and each shard skips what it already has.
pub fn run(index: Arc<Index>, cfg: Cfg, stats: Arc<Stats>) -> ! {
    let mut db = connect_retry(&cfg);
    let mut cursor = index.resume();
    eprintln!("feed resume at {cursor:?}");
    // Serve only once the horizon is known: a restored node must not answer
    // before its gap is detected.
    loop {
        match check_horizon(&mut db, &index, &cfg, cursor, &stats) {
            Some(c) => {
                cursor = c;
                break;
            }
            None => {
                std::thread::sleep(Duration::from_secs(2));
                db = connect_retry(&cfg);
            }
        }
    }
    // Not ready yet: a node restored from a snapshot still inside the feed
    // window must replay up to the feed head (its deletes included) before
    // it answers a search. `ready` goes up after the first drained round.
    // Test hooks: abort (no cleanup, like kill -9) after this many shard
    // commits; panic in the loop after this many rounds.
    let crash_at: u64 = crate::env("KW_CRASH_AFTER_COMMITS", "0")
        .parse()
        .unwrap_or(0);
    let panic_at: u64 = crate::env("KW_PANIC_AFTER_ROUNDS", "0")
        .parse()
        .unwrap_or(0);
    let mut window = cfg.window;
    let mut last_purge_check = Instant::now();
    loop {
        let start = Instant::now();
        let mut rows: Vec<Row> = Vec::new();
        let mut watermark = cursor.0;
        let mut drained = false;
        let mut bytes = 0;
        while start.elapsed() < cfg.round && rows.len() < window && bytes < MAX_ROUND_BYTES {
            let r = match read(&mut db, cursor, cfg.batch) {
                Ok(r) => r,
                Err(e) => {
                    eprintln!("feed read failed: {e}");
                    db = connect_retry(&cfg);
                    break;
                }
            };
            if let Some(last) = r.rows.last() {
                cursor = (last.xid, last.seq);
            }
            watermark = if r.drained { r.xmin } else { cursor.0 };
            bytes += r.rows.iter().map(row_bytes).sum::<usize>();
            rows.extend(r.rows);
            if r.drained {
                drained = true;
                break;
            }
        }
        // Grow rounds under backlog: shard commits (~70 ms each) bound
        // catch-up, so fewer, bigger rounds drain a burst about twice as fast.
        window = next_window(window, rows.len(), bytes, cfg.window, cfg.max_window);
        stats.window.store(window as u64, Relaxed);
        apply_round(&index, &cfg, &stats, &rows, cursor, watermark, crash_at);
        index.save_round(cursor).expect("save round cursor");
        stats.cursor_xid.store(cursor.0, Relaxed);
        stats.cursor_seq.store(cursor.1.max(0) as u64, Relaxed);
        stats.rows.fetch_add(rows.len() as u64, Relaxed);
        let n = stats.rounds.fetch_add(1, Relaxed) + 1;
        if drained {
            stats.drained_at.store(now(), Relaxed);
            if !index.epoch().rebuilding && !stats.ready.swap(true, Relaxed) {
                eprintln!("feed caught up: serving");
            }
        }
        if let Some(c) = check_horizon(&mut db, &index, &cfg, cursor, &stats) {
            cursor = c;
        }
        if last_purge_check.elapsed() > Duration::from_secs(60) {
            purge_old(&index, &cfg, &stats);
            last_purge_check = Instant::now();
        }
        close_idle(&index, &cfg, &stats);
        if panic_at > 0 && n >= panic_at {
            panic!("KW_PANIC_AFTER_ROUNDS test hook");
        }
        if rows.is_empty() {
            std::thread::sleep(Duration::from_millis(200));
        }
    }
}

fn apply_round(
    index: &Index,
    cfg: &Cfg,
    stats: &Stats,
    rows: &[Row],
    cursor: (u64, i64),
    watermark: u64,
    crash_at: u64,
) {
    let now = now();
    for (gen, shards) in &index.gens {
        let mut by: Vec<Vec<&Row>> = vec![Vec::new(); SHARDS];
        for r in rows.iter().filter(|r| r.gen == *gen) {
            by[shard_of(&r.user)].push(r);
        }
        for (i, rs) in by.iter().enumerate() {
            let shard = &shards.shards[i];
            if !rs.is_empty() {
                let a = shard.apply(rs, cfg.writer, now).expect("apply");
                stats.skipped_stale.fetch_add(a.skipped_stale, Relaxed);
                stats.filled_stale.fetch_add(a.filled_stale, Relaxed);
                stats.skipped_tomb.fetch_add(a.skipped_tomb, Relaxed);
                stats
                    .skipped_malformed
                    .fetch_add(a.skipped_malformed, Relaxed);
            }
            let t = Instant::now();
            if shard
                .commit(cursor, watermark, now, cfg.tomb_ttl_s)
                .expect("commit")
            {
                stats.commit_time.observe(t.elapsed());
                let n = stats.commits.fetch_add(1, Relaxed) + 1;
                if n == crash_at {
                    eprintln!(
                        "KW_CRASH_AFTER_COMMITS: abort after commit {n} (gen {gen} shard {i})"
                    );
                    std::process::abort();
                }
            }
            // delete_user / delete_vault: their docs leave the disk now (F1).
            // Whatever `commit` returned: a bulk `commit_here` may already
            // have committed this round's rows, leaving nothing dirty here
            // (review L1).
            let t = Instant::now();
            if shard.state.lock().unwrap().purge_now && shard.purge(cfg.writer).expect("purge") {
                shard
                    .commit(cursor, watermark, now, cfg.tomb_ttl_s)
                    .expect("commit after purge");
                stats.purge_time.observe(t.elapsed());
                stats.purges.fetch_add(1, Relaxed);
            }
        }
    }
    let known = |r: &&Row| index.gens.contains_key(&r.gen);
    stats
        .skipped_gen
        .fetch_add(rows.iter().filter(|r| !known(r)).count() as u64, Relaxed);
}

/// Scheduled purge: any shard whose oldest unpurged delete is older than
/// `purge_after_s` is force-merged (F1: deleted docs leave the disk within
/// that bound even when the merge policy never picks their segment).
/// Also any shard whose last re-keyed upsert is `REKEY_SETTLE_S` old: a DEK
/// rotation's old-key docs leave the disk once its re-key settles (F5).
pub fn purge_old(index: &Index, cfg: &Cfg, stats: &Stats) {
    let cutoff = now().saturating_sub(cfg.purge_after_s);
    let rekeyed = now().saturating_sub(REKEY_SETTLE_S);
    for s in index.all() {
        let due = s.first_delete_at().is_some_and(|t| t <= cutoff)
            || s.rekey_at().is_some_and(|t| t <= rekeyed);
        let t = Instant::now();
        if due && s.purge(cfg.writer).expect("purge") {
            let c = s.cursor();
            s.commit(c, 0, now(), cfg.tomb_ttl_s)
                .expect("commit after purge");
            stats.purge_time.observe(t.elapsed());
            stats.purges.fetch_add(1, Relaxed);
            s.close_writer();
        }
    }
}

/// A trim horizon above our cursor means rows are gone that this node never
/// applied: apply the deletion log, start a new epoch (not serving until the
/// app's reload posts `/rebuilt`), and move the cursor up to the horizon and
/// persist it. Rows at or below it are gone anyway and the reload covers
/// them; without the move an idle feed (no row above the horizon to carry
/// the cursor past it) re-detected the same gap after every `/rebuilt` and
/// looped through full reloads (review M5). Returns the cursor to continue
/// from, or None when the horizon could not be read (try next round).
fn check_horizon(
    db: &mut Client,
    index: &Index,
    cfg: &Cfg,
    cursor: (u64, i64),
    stats: &Stats,
) -> Option<(u64, i64)> {
    let h = match db.query_opt(HORIZON, &[]) {
        Ok(Some(r)) => (
            r.get::<_, String>(0).parse().unwrap_or(0),
            r.get::<_, i64>(1),
        ),
        // The migration seeds the row; a missing one means the table was
        // tampered with, so gap detection cannot be trusted (review #10).
        Ok(None) => {
            eprintln!("feed horizon row missing: not serving");
            stats.ready.store(false, Relaxed);
            return None;
        }
        Err(e) => {
            eprintln!("feed horizon read failed: {e}");
            return None;
        }
    };
    if h <= cursor {
        return Some(cursor);
    }
    stats.gap.store(true, Relaxed);
    stats.ready.store(false, Relaxed);
    let e = index.begin_rebuild().expect("save epoch");
    eprintln!(
        "feed gap: rows up to {h:?} were trimmed before this node applied them; rebuilding as epoch {}",
        e.id
    );
    let n = restore(db, index, cfg, stats).expect("deletion log restore");
    eprintln!("{n} deletion-log deletes applied");
    index.save_round(h).expect("save round cursor");
    Some(h)
}

fn close_idle(index: &Index, cfg: &Cfg, stats: &Stats) {
    let mut closed = false;
    for s in index.all() {
        let idle = s
            .state
            .lock()
            .unwrap()
            .writer
            .as_ref()
            .is_some_and(|w| w.used.elapsed() > cfg.writer_idle);
        if idle {
            closed |= s.close_writer();
        }
    }
    if closed {
        crate::trim_heap();
    }
    stats.writers_open.store(index.pool.open() as u64, Relaxed);
}

#[cfg(test)]
mod tests {
    use super::*;

    // A catch-up of big chunks (~1.7 KiB each) stops at MAX_ROUND_BYTES at
    // ~37k rows, under a 40k window. Resetting to the 20k base there made
    // rounds alternate 20k, 37k, 20k: ~30% more rounds, each committing
    // every shard it touched (~70 ms a shard).
    #[test]
    fn a_round_cut_by_the_byte_cap_keeps_its_window() {
        assert_eq!(
            next_window(40_000, 37_000, MAX_ROUND_BYTES, 20_000, 200_000),
            40_000
        );
        assert_eq!(next_window(40_000, 40_000, 0, 20_000, 200_000), 80_000);
        assert_eq!(next_window(40_000, 5, 1_000, 20_000, 200_000), 20_000);
    }
}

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
use crate::shard::{schema_version, shard_of, Shard, REKEY_SETTLE_S, SHARDS};
use crate::stop::Stop;
use postgres::config::SslMode;
use postgres::Client;
use std::collections::{BTreeMap, BTreeSet};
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

/// One generation's 256 shards. A generation is one index set: gen 1 is the
/// served format today, a new format builds beside it as gen 2 (P3's 2x
/// chunk set becomes gen 3). Each has its own schema version and its own
/// epoch, so a generation that is loading never takes another off the air:
/// the old one keeps serving and keeps applying the feed while the new one
/// fills, and the app moves reads with one setting (`:kwsearch_read_gen`).
pub struct Shards {
    pub shards: Vec<Arc<Shard>>,
    /// Where this generation's `schema` and `epoch` files live (`state_dir`).
    state: PathBuf,
    epoch: Mutex<Epoch>,
}

impl Shards {
    pub fn open(dir: &Path, gen: i16, pool: &Arc<WriterPool>) -> tantivy::Result<Shards> {
        let g = gen_dir(dir, gen);
        let shards = (0..SHARDS)
            .map(|i| {
                let s = Arc::new(Shard::open_gen(
                    &g.join(format!("s{i:03}")),
                    gen,
                    pool.clone(),
                )?);
                pool.register(&s);
                Ok::<_, tantivy::TantivyError>(s)
            })
            .collect::<tantivy::Result<_>>()?;
        let state = state_dir(dir, gen);
        let epoch = Mutex::new(load_epoch(&state)?);
        Ok(Shards {
            shards,
            state,
            epoch,
        })
    }

    pub fn of(&self, user: &Uuid) -> &Shard {
        &self.shards[shard_of(user)]
    }

    pub fn epoch(&self) -> Epoch {
        self.epoch.lock().unwrap().clone()
    }

    fn begin_rebuild(&self) -> std::io::Result<Epoch> {
        self.next_epoch(false)
    }

    /// A new rebuilding epoch; `unwritten`: the app is not writing this
    /// generation right now (`Epoch::unwritten`).
    fn next_epoch(&self, unwritten: bool) -> std::io::Result<Epoch> {
        let mut e = self.epoch.lock().unwrap();
        let next = Epoch {
            unwritten,
            ..new_epoch()
        };
        save_epoch(&self.state, &next)?;
        *e = next.clone();
        Ok(next)
    }

    /// A feed transaction wrote other generations but not this one: the
    /// app stopped writing it (dropped from `:kwsearch_write_gens`). Its
    /// index goes stale from here, so it leaves service now, as a new
    /// rebuilding epoch marked unwritten; nothing loads it while it stays so.
    /// True when this changed the epoch.
    fn missed_write(&self) -> std::io::Result<bool> {
        if self.epoch().unwritten {
            return Ok(false);
        }
        self.next_epoch(true).map(|_| true)
    }

    /// A feed transaction wrote this generation again after it went
    /// unwritten: a new epoch, so the reconcile's load starts after writes
    /// resumed and a walk that ran while they were skipped never counts.
    fn resumed_write(&self) -> std::io::Result<bool> {
        if !self.epoch().unwritten {
            return Ok(false);
        }
        self.next_epoch(false).map(|_| true)
    }

    fn finish_rebuild(&self, id: &str) -> std::io::Result<bool> {
        let mut e = self.epoch.lock().unwrap();
        // An unwritten generation is never loaded: a load done while its
        // writes are skipped is already stale.
        if e.id != id || e.unwritten {
            return Ok(false);
        }
        let done = Epoch {
            id: e.id.clone(),
            rebuilding: false,
            unwritten: false,
        };
        save_epoch(&self.state, &done)?;
        *e = done;
        Ok(true)
    }
}

/// Which copy of a generation this is. A new epoch starts with an empty
/// generation and after a feed gap: either way rows the feed no longer holds
/// are missing, so the generation is `rebuilding` (not served) until the
/// app's reconcile has pushed every user through the bulk endpoint for THIS
/// epoch and said so (`POST /rebuilt`). The app keys its "loaded" state by
/// generation and epoch, so a new epoch is a full reload with no operator
/// step.
#[derive(serde::Serialize, serde::Deserialize, Clone, Debug, PartialEq)]
pub struct Epoch {
    pub id: String,
    pub rebuilding: bool,
    /// The feed showed the app writing other generations but not this one
    /// (`check_writes`): it stays rebuilding and refuses `/rebuilt` until a
    /// transaction writes it again, which starts a fresh epoch. Older
    /// binaries ignore the field.
    #[serde(default)]
    pub unwritten: bool,
}

pub struct Index {
    pub dir: PathBuf,
    pub gens: BTreeMap<i16, Shards>,
    /// The last feed transaction of the last round when that round was cut
    /// before the feed's end: its rows may go on in the next round, so the
    /// generations it wrote are judged then (`check_writes`). Saved with
    /// the round cursor (`held`), so a restart judges it too.
    carry: Mutex<Option<(u64, BTreeSet<i16>)>>,
    /// At most `max_writers` (`KW_MAX_WRITERS`) shard writers open at once,
    /// over every generation and every path that writes.
    pub pool: Arc<WriterPool>,
}

impl Index {
    pub fn open(dir: &Path, gens: &[i16], max_writers: usize) -> tantivy::Result<Index> {
        std::fs::create_dir_all(dir)?;
        let mut reset = Vec::new();
        for g in gens {
            if check_schema(dir, *g)? {
                reset.push(*g);
            }
        }
        // Every generation starts empty: replay from the feed's start, as a
        // new index always has. With one generation kept, the round cursor
        // stays: the fresh one loads what lies below it through the bulk
        // walk, and dropping the cursor would replay into a feed gap that
        // rebuilds the kept generation too.
        if reset.len() == gens.len() {
            remove_if_present(&dir.join("round"))?;
        }
        let prev = load_held(dir);
        let round = read_round(dir);
        let pool = WriterPool::new(max_writers);
        let opened: BTreeMap<i16, Shards> = gens
            .iter()
            .map(|g| Ok((*g, Shards::open(dir, *g, &pool)?)))
            .collect::<tantivy::Result<_>>()?;
        // A kept generation that missed feed rounds (not held by the last
        // run, or an older binary advanced the cursor without it) holds a
        // stale index under a finished epoch: it would serve without the
        // writes and deletes of those rounds. It reloads as a new epoch,
        // like after a feed gap.
        for (g, shards) in &opened {
            if !reset.contains(g) && missed_rounds(*g, prev.as_ref(), round) {
                let e = shards.begin_rebuild()?;
                eprintln!(
                    "kwsearch: g{g} was not held for every feed round since its load; rebuilding as epoch {}",
                    e.id
                );
            }
        }
        // Where the feed resumes, and the carry with it, come from `held`
        // (`resume_at`): it is written in one atomic step after the round's
        // shards commit and its transactions are judged. A crash before it
        // replays the round from the older `held` cursor with the older
        // carry (each shard skips what it already has), so no transaction
        // is judged on its tail alone or not at all. With every generation
        // starting empty the old cursor goes too: replay from the start.
        let prev_round = if reset.len() == gens.len() {
            None
        } else {
            prev.as_ref().and_then(|p| p.round)
        };
        let resume = resume_at(&opened, prev_round, round);
        let carry = prev
            .filter(|_| prev_round == Some(resume))
            .and_then(|p| p.carry)
            .map(|(x, g)| (x, g.into_iter().collect()));
        let index = Index {
            dir: dir.to_path_buf(),
            gens: opened,
            carry: Mutex::new(carry),
            pool,
        };
        // Saved at `resume`, the cursor this carry belongs to, so a restart
        // before the next round resumes at the same place with it.
        index.save_held(Some(resume))?;
        Ok(index)
    }

    /// Records which generations this run holds, as of feed round `round`
    /// (`missed_rounds`).
    fn save_held(&self, round: Option<(u64, i64)>) -> std::io::Result<()> {
        let carry = self
            .carry
            .lock()
            .unwrap()
            .as_ref()
            .map(|(x, g)| (*x, g.iter().copied().collect()));
        let held = Held {
            gens: self.gens.keys().copied().collect(),
            round,
            carry,
        };
        save_file(&self.dir, "held", &serde_json::to_string(&held).unwrap())
    }

    /// `gen`'s epoch. Callers check `gens.contains_key(&gen)` first.
    pub fn epoch(&self, gen: i16) -> Epoch {
        self.gens[&gen].epoch()
    }

    /// May `gen` answer searches: the feed is caught up with no gap
    /// (`Stats::ready`) and `gen` is loaded for its epoch.
    pub fn serving(&self, gen: i16, stats: &Stats) -> bool {
        stats.ready.load(Relaxed) && self.gens.get(&gen).is_some_and(|s| !s.epoch().rebuilding)
    }

    /// A feed gap: data is missing in every generation (they share the
    /// cursor), so each starts a new epoch, rebuilding.
    pub fn begin_rebuild(&self) -> std::io::Result<Vec<(i16, Epoch)>> {
        self.gens
            .iter()
            .map(|(g, s)| Ok((*g, s.begin_rebuild()?)))
            .collect()
    }

    /// The reconcile finished a full load of `gen` at `id`. False when `id`
    /// is not `gen`'s current epoch (a load that began before a newer gap)
    /// or `gen` is not held.
    pub fn finish_rebuild(&self, gen: i16, id: &str) -> std::io::Result<bool> {
        match self.gens.get(&gen) {
            Some(s) => s.finish_rebuild(id),
            None => Ok(false),
        }
    }

    /// Per feed transaction in `rows` (by xid, in order), the generations
    /// it wrote. The app writes one copy of every op per generation in
    /// `:kwsearch_write_gens`, in the op's transaction, so a transaction
    /// that wrote some generation but not a held one shows that held one
    /// is no longer written: it goes out of service (`Shards::missed_write`)
    /// until a transaction writes it again (`Shards::resumed_write`).
    /// Without this a generation dropped from `write_gens` and added back
    /// later served stale data under its old, finished epoch. The round's
    /// last transaction is judged in the next round unless the round
    /// drained the feed, since a round can end mid-transaction. Returns the
    /// generations whose epoch changed.
    pub fn check_writes(&self, rows: &[Row], drained: bool) -> std::io::Result<Vec<(i16, Epoch)>> {
        let mut carry = self.carry.lock().unwrap();
        let mut txns: Vec<(u64, BTreeSet<i16>)> = carry.take().into_iter().collect();
        for r in rows {
            match txns.last_mut() {
                Some((x, wrote)) if *x == r.xid => {
                    wrote.insert(r.gen);
                }
                _ => txns.push((r.xid, BTreeSet::from([r.gen]))),
            }
        }
        if !drained {
            *carry = txns.pop();
        }
        drop(carry);
        let mut changed = BTreeMap::new();
        for (_, wrote) in &txns {
            for (g, shards) in &self.gens {
                let moved = if wrote.contains(g) {
                    shards.resumed_write()?
                } else {
                    shards.missed_write()?
                };
                if moved {
                    changed.insert(*g, shards.epoch());
                }
            }
        }
        for (g, e) in &changed {
            eprintln!(
                "kwsearch: g{g} {} by the app: rebuilding as epoch {}",
                if e.unwritten {
                    "is no longer written"
                } else {
                    "is written again"
                },
                e.id
            );
        }
        Ok(changed.into_iter().collect())
    }

    pub fn any_rebuilding(&self) -> bool {
        self.gens.values().any(|s| s.epoch().rebuilding)
    }

    pub fn all(&self) -> impl Iterator<Item = &Shard> {
        self.gens
            .values()
            .flat_map(|s| s.shards.iter().map(|s| &**s))
    }

    /// Where a restart resumes (`resume_at`).
    pub fn resume(&self) -> (u64, i64) {
        let held = load_held(&self.dir).and_then(|h| h.round);
        resume_at(&self.gens, held, read_round(&self.dir))
    }

    /// The `held` record goes first: a crash between the two writes leaves
    /// it ahead of `round`, never behind (behind reads as missed rounds).
    pub fn save_round(&self, cursor: (u64, i64)) -> std::io::Result<()> {
        self.save_held(Some(cursor))?;
        save_file(&self.dir, "round", &serde_json::to_string(&cursor).unwrap())
    }
}

/// The generations the last run of this binary held, and the round cursor
/// it last saved (`<data>/held`). Binaries from before it never write it.
#[derive(serde::Serialize, serde::Deserialize)]
struct Held {
    gens: Vec<i16>,
    round: Option<(u64, i64)>,
    #[serde(default)]
    carry: Option<(u64, Vec<i16>)>,
}

/// Where the feed resumes: the `held` cursor, saved with the carry after
/// each round's shards commit and its transactions are judged. Shards may
/// be past it after a crash; the replay skips what each already has. This
/// binary writes `held` before `round`, so `round` ahead of it means an
/// older binary ran on (it never writes `held`); with that, or with no
/// `held`, it is the lowest committed shard cursor, or the `round` file
/// (written after every fully committed round) when higher.
fn resume_at(
    gens: &BTreeMap<i16, Shards>,
    held: Option<(u64, i64)>,
    round: Option<(u64, i64)>,
) -> (u64, i64) {
    match held {
        Some(h) if Some(h) >= round => h,
        _ => {
            let low = gens
                .values()
                .flat_map(|s| s.shards.iter())
                .map(|s| s.cursor())
                .min()
                .unwrap_or_default();
            round.map_or(low, |r| r.max(low))
        }
    }
}

fn load_held(dir: &Path) -> Option<Held> {
    let s = std::fs::read_to_string(dir.join("held")).ok()?;
    serde_json::from_str(&s).ok()
}

fn read_round(dir: &Path) -> Option<(u64, i64)> {
    let s = std::fs::read_to_string(dir.join("round")).ok()?;
    serde_json::from_str(&s).ok()
}

/// Whether kept generation `gen` may have missed feed rows: the last run
/// did not hold it, or the round cursor moved past the last run's record
/// (a run of an older binary, which holds gen 1 alone, so only gen 2 on
/// missed them). With no record (the first run after an older binary) gen
/// 1 was held throughout and any other generation is suspect.
fn missed_rounds(gen: i16, prev: Option<&Held>, round: Option<(u64, i64)>) -> bool {
    match prev {
        None => gen != 1,
        Some(p) => !p.gens.contains(&gen) || (gen != 1 && p.round < round),
    }
}

pub fn gen_dir(dir: &Path, gen: i16) -> PathBuf {
    dir.join(format!("g{gen}"))
}

/// Where `gen` keeps its `schema` and `epoch` files. Gen 1's stay at the top
/// of the data dir, where binaries from before per-generation state read
/// them: a rollback to such a binary (with `KW_GENERATIONS=1`) finds gen 1's
/// own version and epoch and opens it as it is, never wiping it for a newer
/// generation's version. Every other generation keeps them in its `g<N>`
/// dir, which those binaries never look inside.
fn state_dir(dir: &Path, gen: i16) -> PathBuf {
    if gen == 1 {
        dir.to_path_buf()
    } else {
        gen_dir(dir, gen)
    }
}

/// A generation written under another schema version than
/// `shard::schema_version(gen)` (or before the version file existed) is
/// dropped: its shard dir and epoch go, so the open starts it as a new,
/// rebuilding epoch and the reconcile reloads it. Only that generation:
/// the others keep serving. The version file is written last, so a crash
/// mid-reset resets again on the next start. True when it reset.
fn check_schema(dir: &Path, gen: i16) -> std::io::Result<bool> {
    let want = schema_version(gen).to_string();
    let state = state_dir(dir, gen);
    match std::fs::read_to_string(state.join("schema")) {
        Ok(v) if v.trim() == want => return Ok(false),
        Ok(_) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(e),
    }
    let g = gen_dir(dir, gen);
    if g.is_dir() {
        eprintln!("kwsearch: dropping g{gen}: index schema is not v{want}");
        std::fs::remove_dir_all(&g)?;
    }
    if gen == 1 {
        remove_if_present(&dir.join("epoch"))?;
    }
    std::fs::create_dir_all(&state)?;
    save_file(&state, "schema", &want)?;
    Ok(true)
}

fn remove_if_present(p: &Path) -> std::io::Result<()> {
    match std::fs::remove_file(p) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(e),
        _ => Ok(()),
    }
}

fn load_epoch(state: &Path) -> tantivy::Result<Epoch> {
    match std::fs::read_to_string(state.join("epoch")) {
        Ok(s) => serde_json::from_str(&s).map_err(|e| {
            tantivy::TantivyError::InvalidArgument(format!("unreadable epoch file: {e}"))
        }),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            let e = new_epoch();
            save_epoch(state, &e)?;
            Ok(e)
        }
        Err(e) => Err(e.into()),
    }
}

fn new_epoch() -> Epoch {
    // Unique per call: two generations opened in the same nanosecond (a
    // coarse clock) must not share an id, or a `/rebuilt` for one would
    // read as the other's.
    static LAST: AtomicU64 = AtomicU64::new(0);
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos() as u64;
    let n = LAST
        .fetch_update(Relaxed, Relaxed, |l| Some(nanos.max(l + 1)))
        .map_or(nanos, |l| nanos.max(l + 1));
    Epoch {
        id: format!("{n:x}"),
        rebuilding: true,
        unwritten: false,
    }
}

fn save_epoch(dir: &Path, e: &Epoch) -> std::io::Result<()> {
    std::fs::create_dir_all(dir)?;
    save_file(dir, "epoch", &serde_json::to_string(e).unwrap())
}

/// Write-then-rename, fsynced: a crash leaves the old file or the new one.
/// The directory is fsynced after the rename so the rename itself is on
/// disk before the caller goes on. Without it a power cut can keep a later
/// rename and lose an earlier one: `save_round` relies on `held` landing
/// before `round` (`held` behind `round` reads as an older binary's run, so
/// gen 2+ reload and the carry is dropped). No test can cut power; the
/// tests only show the extra fsync works on a real directory.
fn save_file(dir: &Path, name: &str, body: &str) -> std::io::Result<()> {
    let tmp = dir.join(format!("{name}.tmp"));
    std::fs::write(&tmp, body)?;
    std::fs::File::open(&tmp)?.sync_all()?;
    std::fs::rename(tmp, dir.join(name))?;
    std::fs::File::open(dir)?.sync_all()
}

#[derive(Default)]
pub struct Stats {
    /// Boot restore done, the feed drained once and no feed gap: a
    /// generation loaded for its epoch may answer (`Index::serving`).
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
    /// Searches answered per generation: a read switch shows as traffic
    /// moving from one gen to the other.
    pub gen_searches: Mutex<BTreeMap<i16, u64>>,
    /// `POST /rebuilt` accepted per generation (a generation finished
    /// loading and went live for reads).
    pub gen_rebuilt: Mutex<BTreeMap<i16, u64>>,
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

    pub fn count(map: &Mutex<BTreeMap<i16, u64>>, gen: i16) {
        *map.lock().unwrap().entry(gen).or_default() += 1;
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
    /// Set when the process should stop: the loop ends at its next safe point.
    pub stop: Stop,
}

/// None when a stop came first.
fn connect_retry(cfg: &Cfg) -> Option<Client> {
    loop {
        match connect(&cfg.url, cfg.password.as_deref(), &cfg.ca_file) {
            Ok(c) => return Some(c),
            Err(e) => {
                eprintln!("feed connect failed: {e}");
                if cfg.stop.sleep(Duration::from_secs(2)) {
                    return None;
                }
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

/// The writer loop: boot restore, then rounds until `cfg.stop`. Any error
/// panics, and `main` turns a panic here into a process exit so the
/// supervisor restarts it and /health cannot report a frozen index as up.
///
/// One round: read up to `window` rows or until the feed is drained or
/// `round` elapses, then walk the shards in order: apply that shard's rows,
/// commit it with the round's end cursor (the writer pool caps how many
/// stay open, `pool`). A crash at any point
/// leaves each shard at its last commit; the next start replays from
/// `resume()` and each shard skips what it already has. A stop relies on the
/// same replay: it leaves the round between two shards, since a catch-up
/// round takes longer than a stop may.
pub fn run(index: Arc<Index>, cfg: Cfg, stats: Arc<Stats>) {
    let Some(mut db) = connect_retry(&cfg) else {
        return;
    };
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
                if cfg.stop.sleep(Duration::from_secs(2)) {
                    return;
                }
                let Some(c) = connect_retry(&cfg) else {
                    return;
                };
                db = c;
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
        while !cfg.stop.is_set()
            && start.elapsed() < cfg.round
            && rows.len() < window
            && bytes < MAX_ROUND_BYTES
        {
            let r = match read(&mut db, cursor, cfg.batch) {
                Ok(r) => r,
                Err(e) => {
                    eprintln!("feed read failed: {e}");
                    let Some(c) = connect_retry(&cfg) else {
                        return;
                    };
                    db = c;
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
        if !apply_round(&index, &cfg, &stats, &rows, cursor, watermark, crash_at) {
            eprintln!("feed loop stopped, resumes at {:?}", index.resume());
            return;
        }
        index
            .check_writes(&rows, drained)
            .expect("save epoch after a missed write");
        index.save_round(cursor).expect("save round cursor");
        stats.cursor_xid.store(cursor.0, Relaxed);
        stats.cursor_seq.store(cursor.1.max(0) as u64, Relaxed);
        stats.rows.fetch_add(rows.len() as u64, Relaxed);
        let n = stats.rounds.fetch_add(1, Relaxed) + 1;
        if drained {
            stats.drained_at.store(now(), Relaxed);
            // Caught up. Each generation serves once it is also loaded for
            // its epoch (`Index::serving`): one still loading stays dark
            // without taking the others down.
            if !stats.ready.swap(true, Relaxed) {
                eprintln!("feed caught up: serving loaded generations");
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
            cfg.stop.sleep(Duration::from_millis(200));
        }
    }
}

/// Applies and commits a round, shard by shard. False when a stop cut it
/// short: the caller must not save its cursor, so the next start replays it.
pub(crate) fn apply_round(
    index: &Index,
    cfg: &Cfg,
    stats: &Stats,
    rows: &[Row],
    cursor: (u64, i64),
    watermark: u64,
    crash_at: u64,
) -> bool {
    let now = now();
    for (gen, shards) in &index.gens {
        let mut by: Vec<Vec<&Row>> = vec![Vec::new(); SHARDS];
        for r in rows.iter().filter(|r| r.gen == *gen) {
            by[shard_of(&r.user)].push(r);
        }
        for (i, rs) in by.iter().enumerate() {
            if cfg.stop.is_set() {
                return false;
            }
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
    true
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
        if cfg.stop.is_set() {
            return;
        }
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
        "feed gap: rows up to {h:?} were trimmed before this node applied them; rebuilding every generation (gen, epoch): {e:?}"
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

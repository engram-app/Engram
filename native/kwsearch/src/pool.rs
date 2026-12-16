//! The one cap on open shard writers (`KW_MAX_WRITERS`), shared by every
//! path that opens one: the feed loop, `/bulk`, the boot deletion restore
//! and the purge. An open writer keeps its threads and the heap its last
//! segment left behind (about 9 MiB each on FastRaid, PR #2927), so this
//! cap is what bounds writer memory. Before #2927 only the feed loop
//! enforced it: a `/bulk` rebuild touched a shard per user and 63 writers
//! held 562 MiB under a 700 MiB cap.
//!
//! A shard takes a `Slot` before it opens a writer and the slot goes back
//! when the writer drops. At the cap the least recently used writer of
//! another shard whose lock is free is evicted: committed first if it holds
//! uncommitted ops, then closed. Eviction only ever `try_lock`s another
//! shard, so a shard waiting for a slot (holding its own lock) cannot
//! deadlock with one evicting it.

use crate::shard::Shard;
use std::sync::{Arc, Condvar, Mutex, Weak};
use std::time::{Duration, Instant};

pub struct WriterPool {
    max: usize,
    open: Mutex<usize>,
    freed: Condvar,
    shards: Mutex<Vec<Weak<Shard>>>,
}

/// One open writer's place in the pool. Held by the shard's `Writer`, after
/// the `IndexWriter` field, so it goes back once the writer has dropped.
pub struct Slot(Arc<WriterPool>);

impl Drop for Slot {
    fn drop(&mut self) {
        *self.0.open.lock().unwrap() -= 1;
        self.0.freed.notify_one();
    }
}

impl WriterPool {
    pub fn new(max: usize) -> Arc<WriterPool> {
        assert!(max >= 1, "KW_MAX_WRITERS must be at least 1");
        Arc::new(WriterPool {
            max,
            open: Mutex::new(0),
            freed: Condvar::new(),
            shards: Mutex::new(Vec::new()),
        })
    }

    /// No cap: a shard opened on its own (tests, harness tools).
    #[cfg(any(test, feature = "harness"))]
    pub fn unbounded() -> Arc<WriterPool> {
        WriterPool::new(usize::MAX)
    }

    /// Makes `s` an eviction candidate for every other shard in the pool.
    pub fn register(&self, s: &Arc<Shard>) {
        self.shards.lock().unwrap().push(Arc::downgrade(s));
    }

    /// Writers open right now.
    pub fn open(&self) -> usize {
        *self.open.lock().unwrap()
    }

    /// A slot for `me`, whose state lock the caller holds. At the cap it
    /// evicts the least recently used writer of another shard; when every
    /// open writer's shard is busy it waits for one to come free (its owner
    /// is mid-call and lets go of the lock when the call returns).
    pub fn acquire(self: &Arc<Self>, me: &Shard) -> tantivy::Result<Slot> {
        loop {
            {
                let mut n = self.open.lock().unwrap();
                if *n < self.max {
                    *n += 1;
                    return Ok(Slot(self.clone()));
                }
            }
            if self.evict_lru(me)? {
                crate::trim_heap();
                continue;
            }
            let n = self.open.lock().unwrap();
            if *n >= self.max {
                drop(
                    self.freed
                        .wait_timeout(n, Duration::from_millis(5))
                        .unwrap(),
                );
            }
        }
    }

    /// Evicts the least recently used writer whose shard is not `me` and
    /// whose lock is free. False when there is none.
    fn evict_lru(&self, me: &Shard) -> tantivy::Result<bool> {
        let shards: Vec<Arc<Shard>> = self
            .shards
            .lock()
            .unwrap()
            .iter()
            .filter_map(Weak::upgrade)
            .collect();
        let mut by_age: Vec<(Instant, usize)> = shards
            .iter()
            .enumerate()
            .filter(|(_, s)| !std::ptr::eq(s.as_ref(), me))
            .filter_map(|(i, s)| s.writer_used().map(|t| (t, i)))
            .collect();
        by_age.sort();
        for (_, i) in by_age {
            if shards[i].try_evict()? {
                return Ok(true);
            }
        }
        Ok(false)
    }
}

#[cfg(test)]
mod tests {
    use crate::budget::WriterBudget;
    use crate::feed::Index;
    use crate::row::Row;
    use crate::shard::{shard_of, BulkNote, Shard};
    use crate::shard_tests::tmp;
    use std::collections::HashSet;
    use std::sync::Arc;
    use std::time::Duration;
    use uuid::Uuid;

    const MB: WriterBudget = WriterBudget::MIN;
    const TTL: u64 = 30 * 86_400;
    const NOW: u64 = 1_800_000_000;

    /// `n` users, each in a shard of its own.
    fn users(n: usize) -> Vec<Uuid> {
        let mut seen = HashSet::new();
        (0u64..)
            .map(|i| Uuid::from_u64_pair(0xb00c, i))
            .filter(|u| seen.insert(shard_of(u)))
            .take(n)
            .collect()
    }

    fn point(user: &Uuid, k: u64) -> Uuid {
        Uuid::from_u64_pair(user.as_u64_pair().1 << 16 | 0xf00, k)
    }

    fn feed_point(user: &Uuid, xid: u64, k: u64) -> Uuid {
        point(user, xid * 1000 + k)
    }

    fn terms() -> Vec<u8> {
        kwfeed::pack([(1, 1), (2, 1)])
    }

    /// A one-note `/bulk` batch of `n` points, applied and committed the way
    /// the HTTP handler does it.
    fn bulk(index: &Index, user: &Uuid, stamp: i64, n: u64) {
        let keep: Vec<Uuid> = (0..n).map(|k| point(user, k)).collect();
        let note = BulkNote {
            vault: Uuid::from_u64_pair(1, 1),
            note: Uuid::from_u64_pair(2, 1),
            stamp,
            xmax: 1,
            docs: keep.iter().map(|p| (*p, terms())).collect(),
            keep,
            cont: false,
        };
        let s = index.gens[&1].of(user);
        s.bulk(user, 1, &[note], MB, NOW, || true).unwrap().unwrap();
        s.commit_here(NOW, TTL).unwrap();
    }

    /// One note pass as feed rows (delete_note_except, then the upserts),
    /// applied as the feed loop applies a shard's rows. Not committed.
    fn feed_apply<'a>(index: &'a Index, user: &Uuid, xid: u64, n: u64) -> &'a Shard {
        let keep: Vec<Uuid> = (0..n).map(|k| feed_point(user, xid, k)).collect();
        let base = Row {
            xid,
            xmax: xid + 1,
            user: *user,
            gen: 1,
            vault: Some(Uuid::from_u64_pair(1, 1)),
            note: Some(Uuid::from_u64_pair(3, xid)),
            stamp: xid as i64,
            ..Row::default()
        };
        let mut rows = vec![Row {
            seq: 1,
            op: kwfeed::DELETE_NOTE_EXCEPT,
            keep: Some(keep.clone()),
            ..base.clone()
        }];
        for (i, p) in keep.iter().enumerate() {
            rows.push(Row {
                seq: 2 + i as i64,
                op: kwfeed::UPSERT,
                point: Some(*p),
                terms: Some(terms()),
                ..base.clone()
            });
        }
        let s = index.gens[&1].of(user);
        s.apply(&rows.iter().collect::<Vec<_>>(), MB, NOW).unwrap();
        s
    }

    fn open_writers(index: &Index) -> usize {
        index
            .all()
            .filter(|s| s.state.lock().unwrap().writer.is_some())
            .count()
    }

    fn points(index: &Index) -> HashSet<Uuid> {
        index.all().flat_map(|s| s.dump()).map(|d| d.0).collect()
    }

    // FastRaid rebuildrate (#2927): /bulk opened a writer per shard it
    // touched and only the feed loop closed any, so a rebuild held 63.
    #[test]
    fn bulk_and_feed_writers_share_one_cap() {
        let dir = tmp();
        let index = Index::open(dir.path(), &[1], 2).unwrap();
        let us = users(6);
        for (i, u) in us.iter().enumerate() {
            if i % 2 == 0 {
                bulk(&index, u, 1, 3);
            } else {
                let s = feed_apply(&index, u, 10 + i as u64, 3);
                s.commit((10 + i as u64, 99), 0, NOW, TTL).unwrap();
            }
            assert!(
                index.pool.open() <= 2,
                "after user {i}: {} open",
                index.pool.open()
            );
            assert!(
                open_writers(&index) <= 2,
                "after user {i}: {} writers",
                open_writers(&index)
            );
        }
        assert_eq!(points(&index).len(), 6 * 3);
    }

    // The boot deletion restore applies to every shard before it commits
    // any: at the cap, the evicted writer's ops are committed, not lost, and
    // the thread that dirtied them never waits on itself.
    #[test]
    fn an_evicted_writer_commits_its_uncommitted_ops() {
        let dir = tmp();
        let us = users(3);
        {
            let index = Index::open(dir.path(), &[1], 2).unwrap();
            for (i, u) in us.iter().enumerate() {
                feed_apply(&index, u, 10 + i as u64, 2);
            }
            assert!(open_writers(&index) <= 2);
            // Dropped without a commit: only what eviction committed is on disk.
        }
        let index = Index::open(dir.path(), &[1], 2).unwrap();
        let first: HashSet<Uuid> = (0..2).map(|k| feed_point(&us[0], 10, k)).collect();
        assert!(
            first.is_subset(&points(&index)),
            "the evicted shard's ops were lost"
        );
    }

    // Bulk and feed writers on several threads under a cap smaller than the
    // shards they touch: all finish (no deadlock between a shard waiting for
    // a slot and one evicting it) and every doc lands.
    #[test]
    fn concurrent_writers_under_a_small_cap_finish_with_every_doc() {
        let dir = tmp();
        let index = Arc::new(Index::open(dir.path(), &[1], 2).unwrap());
        let us = users(7);
        let (done, rx) = std::sync::mpsc::channel();
        let watch = {
            let index = index.clone();
            let stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
            let s2 = stop.clone();
            let h = std::thread::spawn(move || {
                let mut peak = 0;
                while !s2.load(std::sync::atomic::Ordering::Relaxed) {
                    peak = peak.max(index.pool.open());
                    std::thread::yield_now();
                }
                peak
            });
            (stop, h)
        };
        for (t, u) in us.iter().enumerate() {
            let (index, u, done) = (index.clone(), *u, done.clone());
            std::thread::spawn(move || {
                for b in 1..=8i64 {
                    if t == 0 {
                        let xid = 100 + b as u64;
                        let s = feed_apply(&index, &u, xid, 4);
                        s.commit((xid, 99), 0, NOW, TTL).unwrap();
                    } else {
                        bulk(&index, &u, b, 4);
                    }
                }
                done.send(()).unwrap();
            });
        }
        for _ in &us {
            rx.recv_timeout(Duration::from_secs(120))
                .expect("a writer thread hung under the cap");
        }
        watch.0.store(true, std::sync::atomic::Ordering::Relaxed);
        let peak = watch.1.join().unwrap();
        assert!(peak <= 2, "{peak} writers open at once");
        // Feed: 8 notes x 4 points; bulk: one note, its last batch's 4 points.
        assert_eq!(points(&index).len(), 8 * 4 + 6 * 4);
    }
}

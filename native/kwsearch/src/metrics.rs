//! Prometheus text for GET /metrics. Labels by generation, shard number,
//! route and status code only, never by user (security F15).
//!
//! Besides the index, it reports what node_exporter and cAdvisor would
//! (`sys`): the process, its cgroup (the systemd unit in prod, the
//! container on staging) and the host, so no agent runs beside it.

use crate::feed::{now, Index, Stats};
use crate::sys;
use std::collections::BTreeMap;
use std::fmt::Write;
use std::sync::atomic::AtomicU64;
use std::sync::atomic::Ordering::Relaxed;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

/// Upper bounds, seconds: 1 ms to 10 s (a search is ~ms, a commit up to
/// seconds, a purge merge longer).
pub const BUCKETS: [f64; 12] = [
    0.001, 0.0025, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 10.0,
];

/// A fixed-bucket latency histogram (lock-free).
pub struct Hist {
    /// Per bucket, not cumulative; the render accumulates. The last slot
    /// holds what is past every bound. The count is their sum, never a
    /// separate counter: read while an `observe` runs, a separate count
    /// could lag its bucket and put `+Inf` below `le="10"`.
    counts: [AtomicU64; BUCKETS.len() + 1],
    sum_us: AtomicU64,
}

impl Default for Hist {
    fn default() -> Self {
        Hist {
            counts: std::array::from_fn(|_| AtomicU64::new(0)),
            sum_us: AtomicU64::new(0),
        }
    }
}

impl Hist {
    pub fn observe(&self, d: Duration) {
        let s = d.as_secs_f64();
        let i = BUCKETS
            .iter()
            .position(|b| s <= *b)
            .unwrap_or(BUCKETS.len());
        self.counts[i].fetch_add(1, Relaxed);
        self.sum_us.fetch_add(d.as_micros() as u64, Relaxed);
    }

    /// Bucket, sum and count lines; `labels` is `k="v",` or empty.
    fn lines(&self, o: &mut String, name: &str, labels: &str) {
        let mut acc = 0;
        for (b, c) in BUCKETS.iter().zip(&self.counts) {
            acc += c.load(Relaxed);
            let _ = writeln!(o, "{name}_bucket{{{labels}le=\"{b}\"}} {acc}");
        }
        let count = acc + self.counts[BUCKETS.len()].load(Relaxed);
        let _ = writeln!(o, "{name}_bucket{{{labels}le=\"+Inf\"}} {count}");
        let labels = labels.trim_end_matches(',');
        let labels = if labels.is_empty() {
            String::new()
        } else {
            format!("{{{labels}}}")
        };
        let sum = self.sum_us.load(Relaxed) as f64 / 1e6;
        let _ = writeln!(o, "{name}_sum{labels} {sum}\n{name}_count{labels} {count}");
    }
}

/// Route labels: the fixed API, everything else `other` (bounded).
pub const ROUTES: [&str; 9] = [
    "search", "bulk", "notes", "digest", "rebuilt", "health", "cursor", "metrics", "other",
];

pub fn route(path: &str) -> usize {
    let p = path.trim_start_matches('/');
    ROUTES[..ROUTES.len() - 1]
        .iter()
        .position(|r| *r == p)
        .unwrap_or(ROUTES.len() - 1)
}

/// Per route: requests by status code, latency, and requests in flight.
#[derive(Default)]
pub struct Http {
    pub in_flight: AtomicU64,
    latency: [Hist; ROUTES.len()],
    /// (route index, status) -> requests. Codes are the handlers' fixed set.
    codes: Mutex<BTreeMap<(usize, u16), u64>>,
}

impl Http {
    pub fn record(&self, route: usize, status: u16, took: Duration) {
        self.latency[route].observe(took);
        *self
            .codes
            .lock()
            .unwrap()
            .entry((route, status))
            .or_default() += 1;
    }
}

/// Status recorded for a request whose client went away before the
/// response (nginx's convention): it is counted, not lost.
pub const CLIENT_CLOSED: u16 = 499;

/// One request from arrival to its response: holds the in-flight gauge and
/// records the route, status and latency once. When the client goes away
/// mid-handler (its future dropped), the drop still leaves the gauge and
/// records `CLIENT_CLOSED` with the time spent, so the slowest requests (the
/// ones a caller timed out on) stay in the latency histogram.
pub struct InFlight<'a> {
    http: &'a Http,
    route: usize,
    started: Instant,
    done: bool,
}

impl<'a> InFlight<'a> {
    pub fn new(http: &'a Http, route: usize) -> Self {
        http.in_flight.fetch_add(1, Relaxed);
        InFlight {
            http,
            route,
            started: Instant::now(),
            done: false,
        }
    }

    pub fn finish(mut self, status: u16) {
        self.done = true;
        self.http.record(self.route, status, self.started.elapsed());
    }
}

impl Drop for InFlight<'_> {
    fn drop(&mut self) {
        self.http.in_flight.fetch_sub(1, Relaxed);
        if !self.done {
            self.http
                .record(self.route, CLIENT_CLOSED, self.started.elapsed());
        }
    }
}

static STARTED: OnceLock<Instant> = OnceLock::new();

/// Called once at boot; uptime counts from here.
pub fn mark_start() {
    STARTED.get_or_init(Instant::now);
}

fn head(o: &mut String, name: &str, kind: &str, help: &str) {
    let _ = writeln!(
        o,
        "# HELP kwsearch_{name} {help}\n# TYPE kwsearch_{name} {kind}"
    );
}

/// `read_gen`: the generation the unlabelled `up`, `rebuilding` and
/// `epoch_started_seconds` describe (`KW_READ_GEN`), so an alert gated on
/// `kwsearch_rebuilding` never fires or mutes for a generation that is only
/// loading beside the served one. Every generation's own state is in the
/// `gen`-labelled series.
pub fn render(index: &Index, s: &Stats, read_gen: i16) -> String {
    let mut o = String::new();
    render_index(&mut o, index, s, read_gen);
    render_gens(&mut o, index, s);
    render_http(&mut o, s);
    render_process(&mut o, &index.dir);
    o
}

fn render_index(o: &mut String, index: &Index, s: &Stats, read_gen: i16) {
    let read = index.gens.get(&read_gen).map(|g| g.epoch());
    let mut put = |name: &str, kind: &str, help: &str, v: u64| {
        head(o, name, kind, help);
        let _ = writeln!(o, "kwsearch_{name} {v}");
    };
    put(
        "up",
        "gauge",
        "1 when the read generation (KW_READ_GEN) serves searches",
        index.serving(read_gen, s) as u64,
    );
    put(
        "feed_gap",
        "gauge",
        "1 when feed rows were trimmed before this node applied them",
        s.gap.load(Relaxed) as u64,
    );
    put(
        "feed_lag_seconds",
        "gauge",
        "Seconds since the feed was last read to its end",
        s.lag_s(),
    );
    put(
        "feed_rows_total",
        "counter",
        "Feed rows read",
        s.rows.load(Relaxed),
    );
    put(
        "feed_rounds_total",
        "counter",
        "Writer rounds",
        s.rounds.load(Relaxed),
    );
    put(
        "feed_window_rows",
        "gauge",
        "Current round size in rows",
        s.window.load(Relaxed),
    );
    put(
        "rebuilding",
        "gauge",
        "1 until the app has bulk-loaded every user of the read generation for its epoch",
        read.as_ref().is_none_or(|e| e.rebuilding) as u64,
    );
    put(
        "bulk_notes_total",
        "counter",
        "Notes applied through POST /bulk",
        s.bulk_notes.load(Relaxed),
    );
    put(
        "shard_commits_total",
        "counter",
        "Shard commits",
        s.commits.load(Relaxed),
    );
    put(
        "writers_open",
        "gauge",
        "Open shard writers",
        s.writers_open.load(Relaxed),
    );
    put(
        "skipped_stale_total",
        "counter",
        "Out-of-order note ops skipped",
        s.skipped_stale.load(Relaxed),
    );
    put(
        "filled_stale_total",
        "counter",
        "Out-of-order upserts applied for kept points",
        s.filled_stale.load(Relaxed),
    );
    put(
        "skipped_tombstoned_total",
        "counter",
        "Upserts dropped for a deleted user or vault",
        s.skipped_tomb.load(Relaxed),
    );
    put(
        "skipped_generation_total",
        "counter",
        "Rows for a generation this node does not hold",
        s.skipped_gen.load(Relaxed),
    );
    put(
        "skipped_malformed_total",
        "counter",
        "Feed rows skipped as malformed (ragged terms, missing note or vault)",
        s.skipped_malformed.load(Relaxed),
    );
    put(
        "purges_total",
        "counter",
        "Purge merges of segments holding deletes",
        s.purges.load(Relaxed),
    );
    put(
        "restored_deletes",
        "gauge",
        "Deletion-log deletes applied at boot",
        s.restored_deletes.load(Relaxed),
    );
    put(
        "searches_total",
        "counter",
        "Searches answered",
        s.searches.load(Relaxed),
    );
    put(
        "search_errors_total",
        "counter",
        "Searches that failed inside the index",
        s.search_errors.load(Relaxed),
    );
    put(
        "unauthorized_total",
        "counter",
        "Requests with a missing or invalid token",
        s.unauthorized.load(Relaxed),
    );
    let oldest = index.all().filter_map(|x| x.first_delete_at()).min();
    put(
        "oldest_unpurged_delete_seconds",
        "gauge",
        "Age of the oldest delete whose bytes are still on disk",
        oldest.map_or(0, |t| now().saturating_sub(t)),
    );
    put("rss_bytes", "gauge", "Resident set size", rss_bytes());
    put(
        "epoch_started_seconds",
        "gauge",
        "Unix seconds the read generation's epoch began (a new one is a full reload)",
        read.as_ref().map_or(0, epoch_started),
    );
    put(
        "index_bytes",
        "gauge",
        "Bytes of the index directory on disk (every generation)",
        sys::dir_bytes(&index.dir),
    );
    head(o, "shard_segments", "gauge", "Segments per shard");
    let mut deleted = String::new();
    let mut docs = String::new();
    for (gen, shards) in &index.gens {
        let mut live = 0;
        for (i, sh) in shards.shards.iter().enumerate() {
            let (segs, del) = sh.segment_stats();
            live += sh.live_docs();
            let _ = writeln!(
                o,
                "kwsearch_shard_segments{{gen=\"{gen}\",shard=\"{i}\"}} {segs}"
            );
            let _ = writeln!(
                deleted,
                "kwsearch_shard_deleted_docs{{gen=\"{gen}\",shard=\"{i}\"}} {del}"
            );
        }
        let _ = writeln!(docs, "kwsearch_docs{{gen=\"{gen}\"}} {live}");
    }
    head(
        o,
        "shard_deleted_docs",
        "gauge",
        "Deleted docs not yet merged away",
    );
    o.push_str(&deleted);
    head(
        o,
        "docs",
        "gauge",
        "Live chunk docs (with at least one term), all users",
    );
    o.push_str(&docs);
    head(
        o,
        "commit_seconds",
        "histogram",
        "Shard commits that wrote, feed and bulk",
    );
    s.commit_time.lines(o, "kwsearch_commit_seconds", "");
    head(
        o,
        "purge_seconds",
        "histogram",
        "Purge merges (segments holding deletes)",
    );
    s.purge_time.lines(o, "kwsearch_purge_seconds", "");
}

fn epoch_started(e: &crate::feed::Epoch) -> u64 {
    u64::from_str_radix(&e.id, 16).map_or(0, |n| n / 1_000_000_000)
}

/// Per generation: loading or served, since when, its bytes on disk, its
/// searches and finished loads. A new format building beside the served
/// one is `gen_rebuilding{gen="2"} 1` with `docs{gen="2"}` climbing toward
/// `docs{gen="1"}` (the progress), and the read switch shows as
/// `gen_searches_total` moving from one gen to the other.
fn render_gens(o: &mut String, index: &Index, s: &Stats) {
    let searches = s.gen_searches.lock().unwrap().clone();
    let rebuilt = s.gen_rebuilt.lock().unwrap().clone();
    let gens: Vec<i16> = index.gens.keys().copied().collect();
    let mut put = |name: &str, kind: &str, help: &str, v: &dyn Fn(i16) -> u64| {
        head(o, name, kind, help);
        for g in &gens {
            let _ = writeln!(o, "kwsearch_{name}{{gen=\"{g}\"}} {}", v(*g));
        }
    };
    put(
        "gen_rebuilding",
        "gauge",
        "1 while the generation loads for its epoch (not served)",
        &|g| index.epoch(g).rebuilding as u64,
    );
    put(
        "gen_epoch_started_seconds",
        "gauge",
        "Unix seconds the generation's epoch began",
        &|g| epoch_started(&index.epoch(g)),
    );
    put(
        "gen_bytes",
        "gauge",
        "Bytes of the generation's shard dir on disk",
        &|g| sys::dir_bytes(&crate::feed::gen_dir(&index.dir, g)),
    );
    put(
        "gen_searches_total",
        "counter",
        "Searches answered from the generation",
        &|g| searches.get(&g).copied().unwrap_or(0),
    );
    put(
        "gen_rebuilt_total",
        "counter",
        "Loads of the generation the app finished (POST /rebuilt accepted)",
        &|g| rebuilt.get(&g).copied().unwrap_or(0),
    );
}

fn render_http(o: &mut String, s: &Stats) {
    let h = &s.http;
    head(o, "http_in_flight", "gauge", "Requests being handled");
    let _ = writeln!(o, "kwsearch_http_in_flight {}", h.in_flight.load(Relaxed));
    head(
        o,
        "http_requests_total",
        "counter",
        "Requests by route and status (503 on search = not ready or rebuilding)",
    );
    for ((r, code), n) in h.codes.lock().unwrap().iter() {
        let _ = writeln!(
            o,
            "kwsearch_http_requests_total{{route=\"{}\",code=\"{code}\"}} {n}",
            ROUTES[*r]
        );
    }
    head(
        o,
        "http_request_seconds",
        "histogram",
        "Request latency by route",
    );
    for (r, hist) in ROUTES.iter().zip(&h.latency) {
        hist.lines(
            o,
            "kwsearch_http_request_seconds",
            &format!("route=\"{r}\","),
        );
    }
}

/// Process, cgroup and host series. Each is left out when unreadable.
/// One unlabelled series, left out when `v` is None.
fn one(o: &mut String, name: &str, kind: &str, help: &str, v: Option<impl std::fmt::Display>) {
    if let Some(v) = v {
        head(o, name, kind, help);
        let _ = writeln!(o, "kwsearch_{name} {v}");
    }
}

fn render_process(o: &mut String, dir: &std::path::Path) {
    let tick = sys::ticks_per_s() as f64;
    let st = sys::read("/proc/self/stat").and_then(|t| sys::proc_stat(&t));
    one(
        o,
        "uptime_seconds",
        "gauge",
        "Seconds since this process started",
        STARTED.get().map(|t| t.elapsed().as_secs()),
    );
    one(
        o,
        "process_cpu_seconds_total",
        "counter",
        "User plus system CPU seconds of this process",
        st.map(|(t, _)| t as f64 / tick),
    );
    one(
        o,
        "process_threads",
        "gauge",
        "Threads of this process",
        st.map(|(_, n)| n),
    );
    one(
        o,
        "process_open_fds",
        "gauge",
        "Open file descriptors (mmapped segments, sockets)",
        std::fs::read_dir("/proc/self/fd")
            .ok()
            .map(|d| d.count() as u64),
    );
    one(
        o,
        "process_max_fds",
        "gauge",
        "Open file descriptor limit",
        sys::read("/proc/self/limits").and_then(|t| {
            t.lines()
                .find(|l| l.starts_with("Max open files"))
                .and_then(|l| l.split_whitespace().nth(3)?.parse::<u64>().ok())
        }),
    );

    // The cgroup: the systemd unit (MemoryMax) in prod, the container on
    // staging. memory.current counts page cache, which the kernel reclaims
    // before an OOM; anon is the part that OOM-kills.
    let cg = sys::read("/proc/self/cgroup").and_then(|t| sys::cgroup_dir(&t));
    let cgf = |f: &str| cg.as_ref().and_then(|d| sys::read(d.join(f)));
    let mem_stat = cgf("memory.stat");
    let cpu_stat = cgf("cpu.stat");
    one(
        o,
        "cgroup_memory_bytes",
        "gauge",
        "cgroup memory.current (anon plus page cache)",
        cgf("memory.current").and_then(|t| sys::number(&t)),
    );
    one(
        o,
        "cgroup_memory_limit_bytes",
        "gauge",
        "cgroup memory.max (MemoryMax); absent when unlimited",
        cgf("memory.max").and_then(|t| sys::number(&t)),
    );
    one(
        o,
        "cgroup_memory_anon_bytes",
        "gauge",
        "cgroup anonymous memory (the OOM-relevant part)",
        mem_stat.as_deref().and_then(|t| sys::kv(t, "anon")),
    );
    one(
        o,
        "cgroup_memory_file_bytes",
        "gauge",
        "cgroup page cache (index segments)",
        mem_stat.as_deref().and_then(|t| sys::kv(t, "file")),
    );
    one(
        o,
        "cgroup_oom_kills_total",
        "counter",
        "OOM kills in the cgroup",
        cgf("memory.events").and_then(|t| sys::kv(&t, "oom_kill")),
    );
    one(
        o,
        "cgroup_cpu_usage_seconds_total",
        "counter",
        "cgroup CPU seconds",
        cpu_stat
            .as_deref()
            .and_then(|t| sys::kv(t, "usage_usec"))
            .map(|u| u as f64 / 1e6),
    );
    one(
        o,
        "cgroup_cpu_throttled_seconds_total",
        "counter",
        "cgroup CPU seconds throttled by a CPU quota",
        cpu_stat
            .as_deref()
            .and_then(|t| sys::kv(t, "throttled_usec"))
            .map(|u| u as f64 / 1e6),
    );
    if let Some((rb, wb, ri, wi)) = cgf("io.stat").map(|t| sys::io_stat(&t)) {
        one(
            o,
            "cgroup_io_read_bytes_total",
            "counter",
            "cgroup bytes read from block devices",
            Some(rb),
        );
        one(
            o,
            "cgroup_io_written_bytes_total",
            "counter",
            "cgroup bytes written to block devices",
            Some(wb),
        );
        one(
            o,
            "cgroup_io_reads_total",
            "counter",
            "cgroup read operations",
            Some(ri),
        );
        one(
            o,
            "cgroup_io_writes_total",
            "counter",
            "cgroup write operations",
            Some(wi),
        );
    }

    // The filesystem and block device under the index.
    let fs = sys::fs(dir);
    one(
        o,
        "disk_size_bytes",
        "gauge",
        "Size of the filesystem holding the index",
        fs.as_ref().map(|f| f.size),
    );
    one(
        o,
        "disk_avail_bytes",
        "gauge",
        "Bytes available to the service on that filesystem",
        fs.as_ref().map(|f| f.avail),
    );
    one(
        o,
        "disk_inodes",
        "gauge",
        "Inodes on that filesystem",
        fs.as_ref().map(|f| f.files),
    );
    one(
        o,
        "disk_inodes_free",
        "gauge",
        "Free inodes on that filesystem",
        fs.as_ref().map(|f| f.files_free),
    );
    let disk = std::fs::metadata(dir).ok().and_then(|m| {
        use std::os::unix::fs::MetadataExt;
        let (major, minor) = sys::major_minor(m.dev());
        sys::read("/proc/diskstats").and_then(|t| sys::diskstats(&t, major, minor))
    });
    if let Some(d) = disk {
        one(
            o,
            "disk_reads_total",
            "counter",
            "Reads completed on the index device",
            Some(d.reads),
        );
        one(
            o,
            "disk_writes_total",
            "counter",
            "Writes completed on the index device",
            Some(d.writes),
        );
        one(
            o,
            "disk_read_bytes_total",
            "counter",
            "Bytes read from the index device",
            Some(d.read_bytes),
        );
        one(
            o,
            "disk_written_bytes_total",
            "counter",
            "Bytes written to the index device",
            Some(d.written_bytes),
        );
        one(
            o,
            "disk_io_seconds_total",
            "counter",
            "Seconds the index device was busy",
            Some(d.io_ms as f64 / 1000.0),
        );
    }

    // The host (in a container: the machine it runs on).
    let mi = sys::read("/proc/meminfo");
    one(
        o,
        "host_memory_bytes",
        "gauge",
        "Host memory total",
        mi.as_deref().and_then(|t| sys::kb_field(t, "MemTotal")),
    );
    one(
        o,
        "host_memory_available_bytes",
        "gauge",
        "Host memory available without swapping",
        mi.as_deref().and_then(|t| sys::kb_field(t, "MemAvailable")),
    );
    one(
        o,
        "host_load1",
        "gauge",
        "Host 1-minute load average",
        sys::read("/proc/loadavg").and_then(|t| t.split_whitespace().next()?.parse::<f64>().ok()),
    );
    if let Some(t) = sys::read("/proc/stat") {
        head(
            o,
            "host_cpu_seconds_total",
            "counter",
            "Host CPU seconds by mode (steal = taken by the hypervisor)",
        );
        for (mode, v) in sys::host_cpu(&t) {
            let _ = writeln!(
                o,
                "kwsearch_host_cpu_seconds_total{{mode=\"{mode}\"}} {}",
                v as f64 / tick
            );
        }
    }
    if let Some(t) = sys::read("/proc/net/dev") {
        let devs = sys::net_dev(&t);
        head(
            o,
            "host_network_receive_bytes_total",
            "counter",
            "Bytes received per interface",
        );
        for (d, rx, _) in &devs {
            let _ = writeln!(
                o,
                "kwsearch_host_network_receive_bytes_total{{device=\"{d}\"}} {rx}"
            );
        }
        head(
            o,
            "host_network_transmit_bytes_total",
            "counter",
            "Bytes sent per interface",
        );
        for (d, _, tx) in &devs {
            let _ = writeln!(
                o,
                "kwsearch_host_network_transmit_bytes_total{{device=\"{d}\"}} {tx}"
            );
        }
    }
}

fn rss_bytes() -> u64 {
    sys::read("/proc/self/status")
        .and_then(|t| sys::kb_field(&t, "VmRSS"))
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn histogram_buckets_are_cumulative() {
        let h = Hist::default();
        for ms in [0, 3, 3, 40, 20_000] {
            h.observe(Duration::from_millis(ms));
        }
        let mut o = String::new();
        h.lines(&mut o, "x", "route=\"search\",");
        let line = |le: &str| {
            o.lines()
                .find(|l| l.starts_with(&format!("x_bucket{{route=\"search\",le=\"{le}\"}} ")))
                .and_then(|l| l.rsplit(' ').next()?.parse::<u64>().ok())
        };
        assert_eq!(line("0.001"), Some(1));
        assert_eq!(line("0.005"), Some(3));
        assert_eq!(line("0.05"), Some(4));
        // 20 s is past the last bound: only +Inf holds it.
        assert_eq!(line("10"), Some(4));
        assert_eq!(line("+Inf"), Some(5));
        assert!(o.contains("x_count{route=\"search\"} 5"));
        assert!(o.contains("x_sum{route=\"search\"} 20.046"));
        let mut bare = String::new();
        Hist::default().lines(&mut bare, "y", "");
        assert!(bare.contains("y_bucket{le=\"+Inf\"} 0\ny_sum 0\ny_count 0"));
    }

    #[test]
    fn routes_are_a_fixed_set() {
        assert_eq!(ROUTES[route("/search")], "search");
        assert_eq!(ROUTES[route("/bulk")], "bulk");
        assert_eq!(ROUTES[route("/metrics")], "metrics");
        for p in ["/", "/other", "/search/", "/Search", "/../etc"] {
            assert_eq!(ROUTES[route(p)], "other", "{p}");
        }
    }

    #[test]
    fn in_flight_drops_back_even_when_abandoned() {
        let h = Http::default();
        let search = route("/search");
        {
            let a = InFlight::new(&h, search);
            let _b = InFlight::new(&h, search);
            assert_eq!(h.in_flight.load(Relaxed), 2);
            a.finish(200);
            assert_eq!(h.in_flight.load(Relaxed), 1);
        }
        assert_eq!(h.in_flight.load(Relaxed), 0);
    }

    // A request whose client went away (the backend timed out on it) is the
    // slowest kind: it must still count, under its own status, in both the
    // request counter and the latency histogram, exactly once.
    #[test]
    fn abandoned_requests_are_counted_once() {
        let s = Stats::default();
        let search = route("/search");
        InFlight::new(&s.http, search).finish(200);
        drop(InFlight::new(&s.http, search));
        let mut o = String::new();
        render_http(&mut o, &s);
        assert!(o.contains("kwsearch_http_requests_total{route=\"search\",code=\"200\"} 1\n"));
        assert!(o.contains("kwsearch_http_requests_total{route=\"search\",code=\"499\"} 1\n"));
        assert!(o.contains("kwsearch_http_request_seconds_count{route=\"search\"} 2\n"));
    }

    // Read while an observe runs (its bucket counted, nothing else yet),
    // the histogram stays valid: +Inf and _count are never below a bucket.
    #[test]
    fn a_histogram_read_mid_observe_stays_cumulative() {
        let h = Hist::default();
        h.counts[0].fetch_add(1, Relaxed);
        let mut o = String::new();
        h.lines(&mut o, "x", "");
        let v = |p: &str| {
            o.lines()
                .find_map(|l| l.strip_prefix(p)?.strip_prefix(' ')?.parse::<u64>().ok())
                .unwrap()
        };
        assert_eq!(v("x_bucket{le=\"10\"}"), 1);
        assert_eq!(v("x_bucket{le=\"+Inf\"}"), 1);
        assert_eq!(v("x_count"), 1);
    }
}

//! Process, cgroup and host readings for /metrics: what node_exporter and
//! cAdvisor would report, read by the service itself from /proc, /sys and
//! statvfs. No agent runs beside it on the t4g.micro (prod) or in the
//! container (staging), and both report the same series.
//!
//! Each reader returns `None` when its source is missing (another OS or
//! cgroup layout); the series is then left out, never reported as 0.
//! Parsers are pure, so the tests feed them fixture text.

use std::path::{Path, PathBuf};

/// The unit's own cgroup v2 directory, from `/proc/self/cgroup`
/// (`0::/system.slice/kwsearch.service` under systemd, `0::/` in a container
/// with its own cgroup namespace).
pub fn cgroup_dir(proc_self_cgroup: &str) -> Option<PathBuf> {
    let rel = proc_self_cgroup
        .lines()
        .find_map(|l| l.strip_prefix("0::"))?
        .trim();
    Some(Path::new("/sys/fs/cgroup").join(rel.trim_start_matches('/')))
}

/// `key value` lines (memory.stat, cpu.stat, memory.events).
pub fn kv(text: &str, key: &str) -> Option<u64> {
    text.lines().find_map(|l| {
        let (k, v) = l.split_once(' ')?;
        if k == key {
            v.trim().parse().ok()
        } else {
            None
        }
    })
}

/// A single number, or `None` for `max` (no limit) and anything unreadable.
pub fn number(text: &str) -> Option<u64> {
    text.trim().parse().ok()
}

/// io.stat summed over devices: (rbytes, wbytes, rios, wios).
pub fn io_stat(text: &str) -> (u64, u64, u64, u64) {
    let mut t = (0, 0, 0, 0);
    for l in text.lines() {
        for f in l.split_whitespace().skip(1) {
            let Some((k, v)) = f.split_once('=') else {
                continue;
            };
            let v: u64 = v.parse().unwrap_or(0);
            match k {
                "rbytes" => t.0 += v,
                "wbytes" => t.1 += v,
                "rios" => t.2 += v,
                "wios" => t.3 += v,
                _ => {}
            }
        }
    }
    t
}

/// `/proc/self/stat`: (utime + stime ticks, threads). The command name is
/// in parentheses and may hold spaces, so fields count from the last `)`.
pub fn proc_stat(text: &str) -> Option<(u64, u64)> {
    let rest = &text[text.rfind(')')? + 1..];
    let f: Vec<&str> = rest.split_whitespace().collect();
    // After `)`: state is field 3, so utime (14) is index 11, stime 12,
    // num_threads (20) 17.
    let n = |i: usize| f.get(i)?.parse::<u64>().ok();
    Some((n(11)? + n(12)?, n(17)?))
}

/// A `Key:  N kB` line in bytes (`/proc/meminfo`, `/proc/self/status`).
pub fn kb_field(text: &str, key: &str) -> Option<u64> {
    text.lines().find_map(|l| {
        let v = l.strip_prefix(key)?.strip_prefix(':')?;
        Some(v.split_whitespace().next()?.parse::<u64>().ok()? * 1024)
    })
}

/// The `cpu` line of `/proc/stat` as (mode, ticks).
pub fn host_cpu(text: &str) -> Vec<(&'static str, u64)> {
    const MODES: [&str; 8] = [
        "user", "nice", "system", "idle", "iowait", "irq", "softirq", "steal",
    ];
    let Some(l) = text.lines().find(|l| l.starts_with("cpu ")) else {
        return Vec::new();
    };
    MODES
        .iter()
        .zip(l.split_whitespace().skip(1))
        .filter_map(|(m, v)| Some((*m, v.parse().ok()?)))
        .collect()
}

/// `/proc/net/dev`: (interface, rx bytes, tx bytes), loopback left out.
pub fn net_dev(text: &str) -> Vec<(String, u64, u64)> {
    text.lines()
        .filter_map(|l| {
            let (name, rest) = l.split_once(':')?;
            let name = name.trim();
            let f: Vec<&str> = rest.split_whitespace().collect();
            if name == "lo" || f.len() < 9 {
                return None;
            }
            Some((name.to_string(), f[0].parse().ok()?, f[8].parse().ok()?))
        })
        .collect()
}

/// glibc's `dev_t` split.
pub fn major_minor(dev: u64) -> (u64, u64) {
    (
        ((dev >> 8) & 0xfff) | ((dev >> 32) as u32 & !0xfff) as u64,
        (dev & 0xff) | ((dev >> 12) as u32 & !0xff) as u64,
    )
}

/// The block device holding the index, from `/proc/diskstats`.
#[derive(Debug, PartialEq, Default)]
pub struct Disk {
    pub reads: u64,
    pub writes: u64,
    pub read_bytes: u64,
    pub written_bytes: u64,
    pub io_ms: u64,
}

pub fn diskstats(text: &str, major: u64, minor: u64) -> Option<Disk> {
    text.lines().find_map(|l| {
        let f: Vec<&str> = l.split_whitespace().collect();
        if f.len() < 13
            || f[0].parse::<u64>().ok() != Some(major)
            || f[1].parse::<u64>().ok() != Some(minor)
        {
            return None;
        }
        let n = |i: usize| f[i].parse::<u64>().ok();
        Some(Disk {
            reads: n(3)?,
            read_bytes: n(5)? * 512,
            writes: n(7)?,
            written_bytes: n(9)? * 512,
            io_ms: n(12)?,
        })
    })
}

/// statvfs of the filesystem holding `dir`.
#[derive(Debug, PartialEq, Default)]
pub struct Fs {
    pub size: u64,
    pub avail: u64,
    pub files: u64,
    pub files_free: u64,
}

pub fn fs(dir: &Path) -> Option<Fs> {
    use std::os::unix::ffi::OsStrExt;
    let c = std::ffi::CString::new(dir.as_os_str().as_bytes()).ok()?;
    // SAFETY: a zeroed statvfs is a valid out-parameter, and `c` is a
    // NUL-terminated path that outlives the call.
    let mut s: libc::statvfs = unsafe { std::mem::zeroed() };
    if unsafe { libc::statvfs(c.as_ptr(), &mut s) } != 0 {
        return None;
    }
    // All four are u64 on 64-bit Linux, the only targets this ships to.
    let block: u64 = s.f_frsize;
    Some(Fs {
        size: s.f_blocks * block,
        avail: s.f_bavail * block,
        files: s.f_files,
        files_free: s.f_ffree,
    })
}

/// Bytes of every file under `dir` (the index on disk). One `stat` per
/// file: a few thousand segment files at 256 shards.
pub fn dir_bytes(dir: &Path) -> u64 {
    let Ok(rd) = std::fs::read_dir(dir) else {
        return 0;
    };
    rd.flatten()
        .map(|e| match e.file_type() {
            Ok(t) if t.is_dir() => dir_bytes(&e.path()),
            Ok(t) if t.is_file() => e.metadata().map_or(0, |m| m.len()),
            _ => 0,
        })
        .sum()
}

pub fn read(path: impl AsRef<Path>) -> Option<String> {
    std::fs::read_to_string(path).ok()
}

/// Clock ticks per second for /proc CPU times.
pub fn ticks_per_s() -> u64 {
    // SAFETY: sysconf has no preconditions.
    let t = unsafe { libc::sysconf(libc::_SC_CLK_TCK) };
    if t > 0 {
        t as u64
    } else {
        100
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cgroup_dir_under_systemd_and_in_a_container() {
        assert_eq!(
            cgroup_dir("0::/system.slice/kwsearch.service\n"),
            Some(PathBuf::from(
                "/sys/fs/cgroup/system.slice/kwsearch.service"
            ))
        );
        assert_eq!(cgroup_dir("0::/\n"), Some(PathBuf::from("/sys/fs/cgroup/")));
        // cgroup v1 only: no unified line.
        assert_eq!(cgroup_dir("12:memory:/docker/abc\n"), None);
    }

    #[test]
    fn key_value_files_and_limits() {
        let stat = "anon 1000\nfile 2000\nfile_mapped 5\n";
        assert_eq!(kv(stat, "file"), Some(2000));
        assert_eq!(kv(stat, "anon"), Some(1000));
        assert_eq!(kv(stat, "shmem"), None);
        assert_eq!(number("734003200\n"), Some(734_003_200));
        assert_eq!(number("max\n"), None);
    }

    #[test]
    fn io_stat_sums_devices() {
        let t = "259:0 rbytes=100 wbytes=200 rios=3 wios=4 dbytes=0 dios=0\n\
                 8:0 rbytes=1 wbytes=2 rios=1 wios=1 dbytes=0 dios=0\n";
        assert_eq!(io_stat(t), (101, 202, 4, 5));
        assert_eq!(io_stat(""), (0, 0, 0, 0));
    }

    #[test]
    fn proc_stat_reads_past_a_command_with_spaces() {
        let t = "4242 (kw search) S 1 4242 4242 0 -1 4194560 100 0 0 0 \
                 250 50 0 0 20 0 7 0 12345 1000 200 18446744073709551615";
        assert_eq!(proc_stat(t), Some((300, 7)));
        assert_eq!(proc_stat("garbage"), None);
    }

    #[test]
    fn kb_fields_in_bytes() {
        let t = "MemTotal:        1000 kB\nMemFree:  10 kB\nMemAvailable:     600 kB\n";
        assert_eq!(kb_field(t, "MemTotal"), Some(1_024_000));
        assert_eq!(kb_field(t, "MemAvailable"), Some(614_400));
        assert_eq!(kb_field(t, "Mem"), None);
        let status = "Name:\tkwsearch\nVmRSS:\t  2048 kB\nThreads:\t9\n";
        assert_eq!(kb_field(status, "VmRSS"), Some(2_097_152));
    }

    #[test]
    fn host_cpu_modes() {
        let t = "cpu  10 1 5 100 2 0 3 4 0 0\ncpu0 5 0 2 50 1 0 1 2 0 0\n";
        assert_eq!(
            host_cpu(t),
            vec![
                ("user", 10),
                ("nice", 1),
                ("system", 5),
                ("idle", 100),
                ("iowait", 2),
                ("irq", 0),
                ("softirq", 3),
                ("steal", 4)
            ]
        );
        assert!(host_cpu("").is_empty());
    }

    #[test]
    fn net_dev_skips_loopback_and_headers() {
        let t = "Inter-|   Receive                            |  Transmit\n \
                 face |bytes    packets errs drop fifo frame compressed multicast|bytes\n    \
                 lo: 500 5 0 0 0 0 0 0 500 5 0 0 0 0 0 0\n  \
                 ens5: 1000 10 0 0 0 0 0 0 2000 20 0 0 0 0 0 0\n";
        assert_eq!(net_dev(t), vec![("ens5".to_string(), 1000, 2000)]);
    }

    #[test]
    fn diskstats_for_the_index_device() {
        let t = " 259       0 nvme0n1 10 0 80 5 20 0 160 7 0 30 12 0 0 0 0\n \
                 259       1 nvme0n1p1 8 0 64 4 18 0 144 6 0 28 10 0 0 0 0\n";
        assert_eq!(
            diskstats(t, 259, 1),
            Some(Disk {
                reads: 8,
                read_bytes: 64 * 512,
                writes: 18,
                written_bytes: 144 * 512,
                io_ms: 28
            })
        );
        assert_eq!(diskstats(t, 8, 0), None);
        // makedev(259, 1) and a large minor.
        assert_eq!(major_minor((259 << 8) | 1), (259, 1));
        assert_eq!(major_minor(0x0000_1001_0030_3402), (0x1034, 0x10_0302));
    }

    #[test]
    fn fs_and_dir_bytes_on_a_real_dir() {
        let d = tempfile::tempdir().unwrap();
        std::fs::create_dir(d.path().join("g1")).unwrap();
        std::fs::write(d.path().join("g1/seg"), [0u8; 300]).unwrap();
        std::fs::write(d.path().join("epoch"), [0u8; 44]).unwrap();
        assert_eq!(dir_bytes(d.path()), 344);
        assert_eq!(dir_bytes(&d.path().join("missing")), 0);
        let f = fs(d.path()).unwrap();
        assert!(f.size > 0 && f.avail <= f.size && f.files_free <= f.files);
        assert_eq!(fs(&d.path().join("missing")), None);
    }
}

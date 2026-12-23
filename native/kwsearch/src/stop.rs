//! The ordered stop on SIGTERM (container and systemd stops) and SIGINT.
//!
//! The signals are blocked in every thread and taken by one that waits for
//! them. No handler runs, and it also works as a container's first process,
//! where the kernel drops a SIGTERM that is neither handled nor blocked
//! (#3243).
//!
//! Nothing on disk depends on a stop being clean: a commit is atomic and
//! carries its feed cursor, and a round that did not finish is replayed at
//! the next start (`feed::run`). So the bounds below may cut anything.

use std::net::SocketAddr;
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;

/// How long requests in flight get to finish. The app gives a search 1 s;
/// the rest is for a `/bulk` batch, which is sent again if it is cut.
const DRAIN: Duration = Duration::from_secs(5);

/// How long the whole stop may take, the feed loop's current shard commit
/// included. Under docker's default 10 s before the kill (staging was seen
/// to give 20 s) and systemd's 90 s (prod's unit sets none).
const BOUND: Duration = Duration::from_secs(8);

/// Set once, when the process should stop.
#[derive(Clone, Default)]
pub struct Stop(Arc<(Mutex<bool>, Condvar)>);

impl Stop {
    pub fn set(&self) {
        *self.0 .0.lock().unwrap() = true;
        self.0 .1.notify_all();
    }

    pub fn is_set(&self) -> bool {
        *self.0 .0.lock().unwrap()
    }

    /// Sleeps `d`, or until the stop. True when stopping.
    pub fn sleep(&self, d: Duration) -> bool {
        let (set, changed) = &*self.0;
        let guard = set.lock().unwrap();
        *changed.wait_timeout_while(guard, d, |set| !*set).unwrap().0
    }
}

/// On the first stop signal: sets `stop`, makes `server` refuse new
/// connections and finish the requests it holds within `DRAIN`, and exits
/// the process at `BOUND` if it is still there. Call before any other
/// thread starts: they inherit the blocked signals.
pub fn on_signal(stop: Stop, server: axum_server::Handle<SocketAddr>) {
    // SAFETY: `signals` is a plain bitset that sigemptyset initialises, and
    // every pointer is valid for its call.
    let signals = unsafe {
        let mut signals: libc::sigset_t = std::mem::zeroed();
        libc::sigemptyset(&mut signals);
        libc::sigaddset(&mut signals, libc::SIGTERM);
        libc::sigaddset(&mut signals, libc::SIGINT);
        let rc = libc::pthread_sigmask(libc::SIG_BLOCK, &signals, std::ptr::null_mut());
        assert_eq!(rc, 0, "block the stop signals");
        signals
    };
    std::thread::spawn(move || {
        let mut signal = 0;
        // SAFETY: both pointers are valid, and the set's signals are blocked.
        let rc = unsafe { libc::sigwait(&signals, &mut signal) };
        assert_eq!(rc, 0, "wait for a stop signal");
        eprintln!("signal {signal}: stopping");
        stop.set();
        server.graceful_shutdown(Some(DRAIN));
        std::thread::sleep(BOUND);
        eprintln!("not done after {BOUND:?}: exiting, the next start replays the rest");
        std::process::exit(0);
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Instant;

    #[test]
    fn a_stop_ends_a_sleep() {
        let stop = Stop::default();
        assert!(!stop.sleep(Duration::from_millis(1)));
        let t = Instant::now();
        let setter = stop.clone();
        let h = std::thread::spawn(move || setter.set());
        assert!(stop.sleep(Duration::from_secs(60)));
        assert!(stop.is_set() && t.elapsed() < Duration::from_secs(30));
        h.join().unwrap();
    }
}

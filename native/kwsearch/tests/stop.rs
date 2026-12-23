//! The real binary on a stop signal (#3243): it stops listening, finishes
//! the requests it holds, and exits 0 within its bound. No Postgres here:
//! the feed URL points at a closed port, so the feed loop is in its
//! connect retry when the signal lands, and `/bulk` works without a feed.

// The crate's own test signer, not a second copy of it.
#[path = "../src/token.rs"]
mod token;

use base64::Engine;
use serde_json::json;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::path::Path;
use std::process::{Child, Command, ExitStatus};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use uuid::Uuid;

const KEY: &str = "0123456789abcdef0123456789abcdef-stop-test";

/// A stop with nothing slow in it, below the 5 s the binary gives requests
/// (`src/stop.rs`): passing means it did not just wait its bound out.
const QUICK: Duration = Duration::from_secs(4);

type Tls = rustls::StreamOwned<rustls::ClientConnection, TcpStream>;

/// Certificates (as `it/host.sh` makes them) and secrets for a server.
fn secrets(dir: &Path) {
    let script = "
        openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=kwit-ca -keyout ca.key -out ca.crt
        openssl req -newkey rsa:2048 -nodes -subj /CN=localhost -keyout tls.key -out tls.csr
        printf 'subjectAltName=DNS:localhost' > tls.ext
        openssl x509 -req -in tls.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -extfile tls.ext -out tls.crt
    ";
    let out = Command::new("sh")
        .args(["-ec", script])
        .current_dir(dir)
        .output()
        .expect("run openssl");
    assert!(out.status.success(), "openssl: {out:?}");
    std::fs::write(dir.join("keys"), KEY).unwrap();
    std::fs::write(dir.join("metrics"), KEY).unwrap();
}

struct Server {
    child: Child,
    addr: SocketAddr,
    tls: Arc<rustls::ClientConfig>,
}

impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

impl Server {
    /// `kwsearch serve` on the index in `dir`, once it accepts connections.
    fn start(dir: &Path) -> Server {
        let addr = TcpListener::bind("127.0.0.1:0")
            .and_then(|l| l.local_addr())
            .unwrap();
        let child = Command::new(env!("CARGO_BIN_EXE_kwsearch"))
            .arg("serve")
            .env("KW_DATA", dir.join("index"))
            .env("KW_LISTEN", addr.to_string())
            .env("KW_FEED_URL", "postgres://kw@127.0.0.1:1/kw")
            .env("KW_FEED_CA_FILE", dir.join("ca.crt"))
            .env("KW_TOKEN_KEYS_FILE", dir.join("keys"))
            .env("KW_METRICS_TOKEN_FILE", dir.join("metrics"))
            .env("KW_TLS_CERT", dir.join("tls.crt"))
            .env("KW_TLS_KEY", dir.join("tls.key"))
            .spawn()
            .expect("start kwsearch");
        let mut server = Server {
            child,
            addr,
            tls: client_tls(&dir.join("ca.crt")),
        };
        let t = Instant::now();
        while TcpStream::connect(addr).is_err() {
            assert_eq!(server.child.try_wait().unwrap(), None, "died at boot");
            assert!(t.elapsed() < Duration::from_secs(60), "never listened");
            std::thread::sleep(Duration::from_millis(50));
        }
        server
    }

    fn connect(&self) -> Tls {
        let tcp = TcpStream::connect(self.addr).unwrap();
        tcp.set_read_timeout(Some(Duration::from_secs(15))).unwrap();
        let name = "localhost".try_into().unwrap();
        let conn = rustls::ClientConnection::new(self.tls.clone(), name).unwrap();
        rustls::StreamOwned::new(conn, tcp)
    }

    /// A POST the server is already handling: headers sent, and its `100
    /// Continue` (sent when the handler asks for the body) read back.
    fn post_without_body(&self, path: &str, user: &Uuid, body: &str) -> Tls {
        let mut c = self.connect();
        write!(
            c,
            "POST {path} HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {}\r\n\
             Content-Type: application/json\r\nContent-Length: {}\r\n\
             Expect: 100-continue\r\n\r\n",
            bulk_token(user),
            body.len()
        )
        .unwrap();
        c.flush().unwrap();
        let head = read_until(&mut c, "\r\n\r\n");
        assert!(head.starts_with("HTTP/1.1 100"), "{head}");
        c
    }

    fn signal(&self, sig: libc::c_int) -> Instant {
        // SAFETY: kill(2) on our own child, which is not reaped yet.
        let rc = unsafe { libc::kill(self.child.id() as libc::pid_t, sig) };
        assert_eq!(rc, 0);
        Instant::now()
    }

    /// New connections are refused, so a client falls back at once
    /// instead of waiting for its timeout.
    fn assert_refuses(&self, since: Instant) {
        while TcpStream::connect(self.addr).is_ok() {
            assert!(since.elapsed() < QUICK, "still accepts connections");
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    fn exit_within(&mut self, since: Instant, limit: Duration) -> ExitStatus {
        loop {
            if let Some(status) = self.child.try_wait().unwrap() {
                return status;
            }
            assert!(since.elapsed() < limit, "still running after {limit:?}");
            std::thread::sleep(Duration::from_millis(20));
        }
    }
}

fn client_tls(ca: &Path) -> Arc<rustls::ClientConfig> {
    use rustls::pki_types::{pem::PemObject, CertificateDer};
    let mut roots = rustls::RootCertStore::empty();
    roots
        .add(CertificateDer::from_pem_file(ca).unwrap())
        .unwrap();
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let cfg = rustls::ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_root_certificates(roots)
        .with_no_client_auth();
    Arc::new(cfg)
}

fn bulk_token(user: &Uuid) -> String {
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap();
    let claims = json!({"s": "bulk", "u": user, "exp": now.as_secs() + 60});
    token::sign(KEY.as_bytes(), &claims.to_string())
}

/// What arrives up to and including `end`; stops early when the peer does.
fn read_until(c: &mut Tls, end: &str) -> String {
    let mut got = Vec::new();
    let mut byte = [0];
    while !got.ends_with(end.as_bytes()) {
        match c.read(&mut byte) {
            Ok(1) => got.push(byte[0]),
            _ => break,
        }
    }
    String::from_utf8(got).unwrap()
}

/// One note with one chunk, as the app's `/bulk` sends it.
fn one_note() -> String {
    let b64 = |b: &[u8]| base64::engine::general_purpose::STANDARD.encode(b);
    let point = Uuid::from_u128(4);
    json!({"age_ms": 0, "notes": [{
        "vault": Uuid::from_u128(2), "note": Uuid::from_u128(3), "stamp": 1, "xmax": 2,
        "keep_b64": b64(point.as_bytes()),
        "docs": [{"point": point, "terms_b64": b64(&kwfeed::pack([(7, 1)]))}]
    }]})
    .to_string()
}

#[test]
fn sigterm_finishes_the_write_in_flight_and_keeps_it() {
    let dir = tempfile::tempdir().unwrap();
    secrets(dir.path());
    let user = Uuid::from_u128(1);
    let mut server = Server::start(dir.path());
    let body = one_note();
    let mut write = server.post_without_body("/bulk", &user, &body);

    let at = server.signal(libc::SIGTERM);
    server.assert_refuses(at);
    write.write_all(body.as_bytes()).unwrap();
    write.flush().unwrap();
    let reply = read_until(&mut write, "}");
    assert!(reply.starts_with("HTTP/1.1 200"), "{reply}");
    assert!(reply.contains(r#""applied":1"#), "{reply}");
    assert_eq!(server.exit_within(at, QUICK).code(), Some(0));

    // The acknowledged write is in the index the next start opens.
    let server = Server::start(dir.path());
    let mut digest = server.post_without_body("/digest", &user, "{}");
    digest.write_all(b"{}").unwrap();
    digest.flush().unwrap();
    let reply = read_until(&mut digest, "}");
    assert!(reply.contains(r#""docs":1"#), "{reply}");
}

#[test]
fn sigint_does_not_wait_for_an_idle_connection() {
    let dir = tempfile::tempdir().unwrap();
    secrets(dir.path());
    let mut server = Server::start(dir.path());
    let mut idle = server.connect();
    write!(idle, "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n").unwrap();
    idle.flush().unwrap();
    let reply = read_until(&mut idle, "}");
    assert!(reply.contains(r#""up":false"#), "{reply}");

    let at = server.signal(libc::SIGINT);
    server.assert_refuses(at);
    assert_eq!(server.exit_within(at, QUICK).code(), Some(0));
}

#[test]
fn a_request_that_never_ends_cannot_hold_the_stop() {
    let dir = tempfile::tempdir().unwrap();
    secrets(dir.path());
    let mut server = Server::start(dir.path());
    let _stuck = server.post_without_body("/bulk", &Uuid::from_u128(1), &one_note());

    let at = server.signal(libc::SIGTERM);
    let status = server.exit_within(at, Duration::from_secs(10));
    assert_eq!(status.code(), Some(0));
}

//! PEM files for TLS: the CA bundle (feed client, harness client), and the
//! listener's certificate chain and key. One reader, on rustls-pki-types'
//! `PemObject` (rustls-pemfile is unmaintained, RUSTSEC-2025-0134).

use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, PrivateKeyDer};
use std::path::Path;

/// Every certificate in the PEM file at `path`.
pub fn certs(path: &Path) -> Result<Vec<CertificateDer<'static>>, String> {
    CertificateDer::pem_file_iter(path)
        .map_err(|e| e.to_string())?
        .collect::<Result<_, _>>()
        .map_err(|e| e.to_string())
}

/// The first private key (PKCS#8, PKCS#1 or SEC1) in the PEM file at `path`.
pub fn private_key(path: &Path) -> Result<PrivateKeyDer<'static>, String> {
    PrivateKeyDer::from_pem_file(path).map_err(|e| e.to_string())
}

/// A root store of every certificate in the PEM file at `path`; an error
/// when it holds none.
pub fn root_store(path: &Path) -> Result<rustls::RootCertStore, String> {
    let mut roots = rustls::RootCertStore::empty();
    for c in certs(path)? {
        roots.add(c).map_err(|e| e.to_string())?;
    }
    if roots.is_empty() {
        return Err("holds no certificate".into());
    }
    Ok(roots)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    // A throwaway self-signed P-256 pair made for these tests; it guards
    // nothing.
    const CERT: &str = "-----BEGIN CERTIFICATE-----
MIIBhzCCAS2gAwIBAgIUZ7bFqkLTMm94sSIcQoXqZ2gG5fYwCgYIKoZIzj0EAwIw
GDEWMBQGA1UEAwwNa3dzZWFyY2gtdGVzdDAgFw0yNjEyMDQwNTMyNDJaGA8yMTI2
MTExMDA1MzI0MlowGDEWMBQGA1UEAwwNa3dzZWFyY2gtdGVzdDBZMBMGByqGSM49
AgEGCCqGSM49AwEHA0IABDhIQkOoJwYtEfLRqwmSSGHxFZdcIx9yAyRkuJEta2AG
HxN+lKqy5XQgi9PeDzCmO66+j15kQkURjz5Ik+UuUPejUzBRMB0GA1UdDgQWBBTi
Tjk+GsFB70+3s9s6mnZra5J7vjAfBgNVHSMEGDAWgBTiTjk+GsFB70+3s9s6mnZr
a5J7vjAPBgNVHRMBAf8EBTADAQH/MAoGCCqGSM49BAMCA0gAMEUCIQDdN4iRctfY
v0pj3OCvw3AzV6cFGytkNxN1A0xPPPzd4gIgZtLUHtbGUsWUNavvWTZsWaNql8GC
c9c87zlxwHDMrP0=
-----END CERTIFICATE-----
";
    const KEY: &str = "-----BEGIN PRIVATE KEY-----
MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQg+LfsJ4a2oJilJM+J
g6JFZdo6AR2dBwiNaN2In3n0IA+hRANCAAQ4SEJDqCcGLRHy0asJkkhh8RWXXCMf
cgMkZLiRLWtgBh8TfpSqsuV0IIvT3g8wpjuuvo9eZEJFEY8+SJPlLlD3
-----END PRIVATE KEY-----
";

    fn file(body: &str) -> tempfile::NamedTempFile {
        let mut f = tempfile::NamedTempFile::new().unwrap();
        f.write_all(body.as_bytes()).unwrap();
        f
    }

    #[test]
    fn reads_every_certificate() {
        let f = file(&format!("{CERT}{CERT}"));
        assert_eq!(certs(f.path()).unwrap().len(), 2);
        assert!(!root_store(f.path()).unwrap().is_empty());
    }

    #[test]
    fn a_bundle_without_certificates_is_an_error() {
        let f = file(KEY);
        assert_eq!(root_store(f.path()).unwrap_err(), "holds no certificate");
        assert!(root_store(Path::new("/nonexistent/ca.crt")).is_err());
    }

    #[test]
    fn reads_the_key_and_the_pair_builds_a_server_config() {
        let (c, k) = (file(CERT), file(&format!("{CERT}{KEY}")));
        let key = private_key(k.path()).unwrap();
        assert!(matches!(key, PrivateKeyDer::Pkcs8(_)));
        assert!(private_key(c.path()).is_err());
        rustls::ServerConfig::builder_with_provider(std::sync::Arc::new(
            rustls::crypto::ring::default_provider(),
        ))
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(certs(c.path()).unwrap(), key)
        .unwrap();
    }
}

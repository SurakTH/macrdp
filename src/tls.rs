use std::fs;
use std::io::BufReader;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use anyhow::{anyhow, Context, Result};
use der::Decode;
use rcgen::{generate_simple_self_signed, CertifiedKey};
use rustls::pki_types::{CertificateDer, PrivateKeyDer};
use rustls::ServerConfig;
use tokio_rustls::TlsAcceptor;
use tracing::{info, warn};
use x509_cert::Certificate;
use zeroize::Zeroizing;

#[cfg(target_os = "macos")]
fn fd_has_extended_acl(file: &fs::File) -> Result<bool> {
    use std::ffi::c_void;
    use std::os::fd::AsRawFd;
    const ACL_TYPE_EXTENDED: libc::c_int = 0x0000_0100;
    unsafe extern "C" {
        fn acl_get_fd_np(fd: libc::c_int, acl_type: libc::c_int) -> *mut c_void;
        fn acl_free(obj_p: *mut c_void) -> libc::c_int;
    }
    let acl = unsafe { acl_get_fd_np(file.as_raw_fd(), ACL_TYPE_EXTENDED) };
    if !acl.is_null() {
        unsafe { acl_free(acl) };
        return Ok(true);
    }
    let err = std::io::Error::last_os_error();
    match err.raw_os_error() {
        Some(libc::ENOENT | libc::ENOTSUP) => Ok(false),
        _ => Err(anyhow!(
            "failed to inspect extended ACL on private key: {err}"
        )),
    }
}

#[cfg(not(target_os = "macos"))]
fn fd_has_extended_acl(_file: &fs::File) -> Result<bool> {
    Ok(false)
}

pub(crate) fn default_cert_dir() -> Result<PathBuf> {
    let home = std::env::var_os("HOME").context("HOME not set")?;
    Ok(PathBuf::from(home).join("Library/Application Support/s-macrdp"))
}

fn load_pem_cert_and_key(
    cert_path: &Path,
    key_path: &Path,
) -> Result<(Vec<CertificateDer<'static>>, PrivateKeyDer<'static>)> {
    use std::io::Read as _;

    // Open cert with O_NONBLOCK to prevent FIFO hangs and verify regular file.
    let cert_file = fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK)
        .open(cert_path)
        .with_context(|| format!("open cert {}", cert_path.display()))?;
    let cert_meta = cert_file
        .metadata()
        .with_context(|| format!("fstat cert {}", cert_path.display()))?;
    if !cert_meta.is_file() {
        return Err(anyhow!(
            "certificate {} is not a regular file",
            cert_path.display()
        ));
    }
    let certs: Vec<CertificateDer<'static>> = rustls_pemfile::certs(&mut BufReader::new(cert_file))
        .collect::<std::io::Result<_>>()
        .with_context(|| format!("parse cert {}", cert_path.display()))?;
    if certs.is_empty() {
        return Err(anyhow!("no certificates in {}", cert_path.display()));
    }

    // Open the key first with O_NONBLOCK (preventing FIFO hangs) and validate
    // via `fstat` on the open descriptor to eliminate TOCTOU.
    let mut key_file = fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK)
        .open(key_path)
        .with_context(|| format!("open key {}", key_path.display()))?;
    let key_meta = key_file
        .metadata()
        .with_context(|| format!("fstat key {}", key_path.display()))?;
    if !key_meta.is_file() {
        return Err(anyhow!(
            "private key {} is not a regular file",
            key_path.display()
        ));
    }
    // SAFETY: geteuid cannot fail.
    let my_uid = unsafe { libc::geteuid() };
    if key_meta.uid() != my_uid {
        return Err(anyhow!(
            "private key {} is owned by uid {}, expected uid {}",
            key_path.display(),
            key_meta.uid(),
            my_uid
        ));
    }
    let mode = key_meta.permissions().mode() & 0o777;
    if mode & 0o077 != 0 {
        return Err(anyhow!(
            "private key {} is group/world-accessible (mode {:o}); refusing to use it. \
             Fix with: chmod 600 {}",
            key_path.display(),
            mode,
            key_path.display(),
        ));
    }
    if fd_has_extended_acl(&key_file)? {
        return Err(anyhow!(
            "private key {} has an extended ACL; refusing to use it. Fix with: chmod -N {}",
            key_path.display(),
            key_path.display()
        ));
    }

    // Read private key bytes into a bounded Zeroizing buffer so PEM bytes are
    // wiped on drop rather than lingering in an unzeroized BufReader buffer.
    const MAX_KEY_PEM_BYTES: usize = 64 * 1024;
    let mut key_buf = Zeroizing::new(vec![0u8; MAX_KEY_PEM_BYTES + 1]);
    let mut key_len = 0usize;
    loop {
        let n = key_file
            .read(&mut key_buf[key_len..])
            .with_context(|| format!("read key {}", key_path.display()))?;
        if n == 0 {
            break;
        }
        key_len += n;
        if key_len > MAX_KEY_PEM_BYTES {
            return Err(anyhow!(
                "private key {} exceeds {MAX_KEY_PEM_BYTES} bytes",
                key_path.display()
            ));
        }
    }
    let mut cursor = std::io::Cursor::new(&key_buf[..key_len]);
    let key = rustls_pemfile::private_key(&mut cursor)
        .with_context(|| format!("parse key {}", key_path.display()))?
        .ok_or_else(|| anyhow!("no private key in {}", key_path.display()))?;

    Ok((certs, key))
}

fn generate_and_persist(
    cert_dir: &Path,
    cert_path: &Path,
    key_path: &Path,
) -> Result<(Vec<CertificateDer<'static>>, PrivateKeyDer<'static>)> {
    use std::io::Write as _;
    use std::os::unix::fs::DirBuilderExt as _;

    if !cert_dir.exists() {
        if let Some(parent) = cert_dir.parent() {
            if !parent.as_os_str().is_empty() && !parent.exists() {
                fs::create_dir_all(parent)
                    .with_context(|| format!("create cert parent {}", parent.display()))?;
            }
        }
        match fs::DirBuilder::new().mode(0o700).create(cert_dir) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
            Err(e) => {
                return Err(e).with_context(|| format!("create cert dir {}", cert_dir.display()));
            }
        }
    }
    let dir_meta = fs::symlink_metadata(cert_dir)
        .with_context(|| format!("stat cert dir {}", cert_dir.display()))?;
    let my_uid = unsafe { libc::geteuid() };
    if dir_meta.file_type().is_symlink() || !dir_meta.is_dir() || dir_meta.uid() != my_uid {
        return Err(anyhow!(
            "cert dir {} is not a real directory owned by uid {my_uid}",
            cert_dir.display()
        ));
    }
    let _ = fs::set_permissions(cert_dir, fs::Permissions::from_mode(0o700));

    let CertifiedKey { cert, key_pair } =
        generate_simple_self_signed(vec!["localhost".to_string()])
            .context("generate self-signed cert")?;

    let cert_pem = cert.pem();
    let key_pem = Zeroizing::new(key_pair.serialize_pem());

    {
        let mut cf = fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o644)
            .custom_flags(libc::O_NOFOLLOW)
            .open(cert_path)
            .with_context(|| format!("write cert {}", cert_path.display()))?;
        cf.write_all(cert_pem.as_bytes())
            .with_context(|| format!("write cert {}", cert_path.display()))?;
    }

    // Open with O_NOFOLLOW + 0600, verify ownership/ACL, and tighten fchmod
    // BEFORE writing key bytes so a pre-existing looser or foreign file is
    // never populated with secret material.
    {
        let mut f = fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(key_path)
            .with_context(|| format!("create key {}", key_path.display()))?;
        let meta = f
            .metadata()
            .with_context(|| format!("fstat key {}", key_path.display()))?;
        if !meta.is_file() || meta.uid() != my_uid {
            return Err(anyhow!(
                "private key {} is not a regular file owned by uid {my_uid}",
                key_path.display()
            ));
        }
        if fd_has_extended_acl(&f)? {
            return Err(anyhow!(
                "private key {} has an extended ACL; refusing to write key",
                key_path.display()
            ));
        }
        f.set_permissions(fs::Permissions::from_mode(0o600))
            .with_context(|| format!("fchmod key {}", key_path.display()))?;
        f.write_all(key_pem.as_bytes())
            .with_context(|| format!("write key {}", key_path.display()))?;
    }

    let cert_der = CertificateDer::from(cert.der().to_vec());
    let key_der = PrivateKeyDer::try_from(key_pair.serialize_der())
        .map_err(|e| anyhow!("convert key DER: {e}"))?;
    Ok((vec![cert_der], key_der))
}

/// The TLS material derived from the persisted cert/key, shared across the TCP
/// connection and the UDP multitransport flows.
pub(crate) struct TlsMaterial {
    /// rustls acceptor for the main TCP RDP connection.
    pub(crate) acceptor: TlsAcceptor,
    /// Raw `subjectPublicKey` BIT STRING for CredSSP channel binding.
    pub(crate) spki_der: Vec<u8>,
    /// rustls config reused to secure the reliable (`UdpFecR`) UDP flow.
    pub(crate) config: Arc<ServerConfig>,
    /// Cert DER, for building the lossy (`UdpFecL`) flow's DTLS context (Phase 2).
    pub(crate) cert_der: Vec<u8>,
    /// Private-key DER, same purpose as `cert_der` (wiped on drop).
    pub(crate) key_der: Zeroizing<Vec<u8>>,
}

/// Expiry classification for an operator-supplied cert. Pure (testable) split
/// from the logging in [`warn_if_expiring`].
#[derive(Debug, PartialEq, Eq)]
enum CertExpiry {
    Expired,
    /// Within the warn window; carries days remaining.
    Soon(u64),
    Ok,
}

fn classify_expiry(
    not_after: std::time::SystemTime,
    now: std::time::SystemTime,
    warn_days: u64,
) -> CertExpiry {
    match not_after.duration_since(now) {
        Err(_) => CertExpiry::Expired,
        Ok(remaining) => {
            let days = remaining.as_secs() / 86_400;
            if days <= warn_days {
                CertExpiry::Soon(days)
            } else {
                CertExpiry::Ok
            }
        }
    }
}

/// Warn (never refuse) if an operator's leaf cert is expired or near expiry.
/// Refusing would risk locking an operator out of their own box over a stale
/// cert; a loud warning is the right call. Best-effort: a parse failure is
/// silently skipped (the cert already loaded into rustls, so it's structurally
/// fine; only the validity read is advisory).
fn warn_if_expiring(certs: &[CertificateDer<'static>]) {
    let Some(leaf) = certs.first() else { return };
    let Ok(parsed) = Certificate::from_der(leaf.as_ref()) else {
        return;
    };
    let not_after = parsed.tbs_certificate.validity.not_after.to_system_time();
    match classify_expiry(not_after, std::time::SystemTime::now(), 14) {
        CertExpiry::Expired => warn!(
            "operator TLS certificate has EXPIRED — clients will reject it; renew it and restart macrdp"
        ),
        CertExpiry::Soon(days) => warn!(
            days_left = days,
            "operator TLS certificate expires soon — renew before it lapses"
        ),
        CertExpiry::Ok => {}
    }
}

/// Build the TLS material. With `cert`/`key` set (operator-supplied), load
/// exactly those files — a missing/unreadable/bad-permission file is a hard
/// error, NEVER a silent self-signed fallback. With neither set, use the
/// self-signed default in `cert_dir` (load if present, else generate+persist).
/// Callers must validate the both-or-neither invariant first.
pub(crate) fn make_tls_acceptor(
    cert_dir: &Path,
    cert: Option<&Path>,
    key: Option<&Path>,
) -> Result<TlsMaterial> {
    let (certs, key) = match (cert, key) {
        (Some(c), Some(k)) => {
            info!(cert = %c.display(), key = %k.display(), "loading operator-supplied TLS cert");
            let loaded = load_pem_cert_and_key(c, k)?;
            warn_if_expiring(&loaded.0);
            loaded
        }
        (None, None) => {
            let cert_path = cert_dir.join("cert.pem");
            let key_path = cert_dir.join("key.pem");
            if cert_path.exists() && key_path.exists() {
                info!(dir = %cert_dir.display(), "loading persisted TLS cert");
                load_pem_cert_and_key(&cert_path, &key_path)?
            } else {
                info!(dir = %cert_dir.display(), "generating new self-signed TLS cert");
                generate_and_persist(cert_dir, &cert_path, &key_path)?
            }
        }
        _ => anyhow::bail!("--cert and --key must be supplied together (or neither)"),
    };

    // CredSSP's public-key channel-binding hashes the raw `subjectPublicKey`
    // BIT STRING contents from the X.509 cert — i.e. the DER-encoded
    // RSAPublicKey itself, NOT the full SubjectPublicKeyInfo wrapper. See
    // sspi's `raw_peer_public_key()`. Re-deriving from a keypair, or
    // passing the SPKI sequence, both produce different bytes and the
    // server/client hashes disagree.
    let cert_der_bytes = certs
        .first()
        .ok_or_else(|| anyhow!("empty cert chain"))?
        .as_ref();
    let parsed = Certificate::from_der(cert_der_bytes).context("parse cert DER for SPKI")?;
    let spki_der = parsed
        .tbs_certificate
        .subject_public_key_info
        .subject_public_key
        .raw_bytes()
        .to_vec();

    // Capture the cert + key DER before they're moved into the rustls config —
    // the lossy UDP flow's DTLS server (Phase 2) is built from the same bytes.
    let cert_der = cert_der_bytes.to_vec();
    let key_der = Zeroizing::new(key.secret_der().to_vec());

    let mut config = ServerConfig::builder()
        .with_no_client_auth()
        .with_single_cert(certs, key)
        .context("build rustls ServerConfig")?;
    // Gate SSLKEYLOGFILE behind explicit MACRDP_ALLOW_KEYLOG=1 so an inherited
    // SSLKEYLOGFILE env var cannot silently dump TLS session keys in production.
    if std::env::var_os("SSLKEYLOGFILE").is_some() {
        let allow_keylog = std::env::var("MACRDP_ALLOW_KEYLOG")
            .ok()
            .is_some_and(|v| matches!(v.trim(), "1" | "true" | "TRUE" | "yes"));
        if allow_keylog {
            config.key_log = Arc::new(rustls::KeyLogFile::new());
            warn!(
                "SSLKEYLOGFILE + MACRDP_ALLOW_KEYLOG=1 are set — TLS session keys are being \
                 written for debugging; unset both outside of protocol-capture sessions"
            );
        } else {
            warn!(
                "SSLKEYLOGFILE is set in the environment, ignoring it unless \
                 MACRDP_ALLOW_KEYLOG=1 is also explicitly set"
            );
        }
    }
    let config = Arc::new(config);
    // The same cert/config also secures the auxiliary UDP multitransport (MS-RDPEMT
    // over TLS for the reliable flow; DTLS for the lossy flow) — the client trusts
    // it via the main connection's TOFU. Returned so the UDP listener can reuse it
    // without re-loading the cert.
    Ok(TlsMaterial {
        acceptor: TlsAcceptor::from(Arc::clone(&config)),
        spki_der,
        config,
        cert_der,
        key_der,
    })
}

#[cfg(test)]
mod tls_tests {
    use super::*;
    use std::time::{Duration, SystemTime};

    fn unique_dir(tag: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let dir = std::env::temp_dir().join(format!(
            "macrdp-tlstest-{tag}-{}-{nanos}",
            std::process::id()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// Write a fresh self-signed cert+key as operator-style PEM files (key 0600,
    /// as `load_pem_cert_and_key` requires). Returns (cert_path, key_path).
    fn write_operator_pem(dir: &Path) -> (PathBuf, PathBuf) {
        let ck = rcgen::generate_simple_self_signed(vec!["macrdp.example".to_string()])
            .expect("gen cert");
        let cert_path = dir.join("operator-cert.pem");
        let key_path = dir.join("operator-key.pem");
        fs::write(&cert_path, ck.cert.pem()).unwrap();
        fs::write(&key_path, ck.key_pair.serialize_pem()).unwrap();
        fs::set_permissions(&key_path, fs::Permissions::from_mode(0o600)).unwrap();
        (cert_path, key_path)
    }

    #[test]
    fn classify_expiry_covers_expired_soon_ok() {
        let now = SystemTime::now();
        assert_eq!(
            classify_expiry(now - Duration::from_secs(60), now, 14),
            CertExpiry::Expired
        );
        assert_eq!(
            classify_expiry(now + Duration::from_secs(3 * 86_400), now, 14),
            CertExpiry::Soon(3)
        );
        assert_eq!(
            classify_expiry(now + Duration::from_secs(60 * 86_400), now, 14),
            CertExpiry::Ok
        );
    }

    #[test]
    fn operator_cert_loads_without_self_signing() {
        let store = unique_dir("op");
        let (cert, key) = write_operator_pem(&store);
        // cert_dir is a DIFFERENT, empty dir — proving we don't touch it.
        let cert_dir = unique_dir("op-certdir");

        let mat = make_tls_acceptor(&cert_dir, Some(&cert), Some(&key)).expect("operator load");
        assert!(
            !mat.spki_der.is_empty(),
            "SPKI must be extracted for CredSSP"
        );
        assert!(!mat.cert_der.is_empty() && !mat.key_der.is_empty());
        // No self-signed material written into cert_dir.
        assert!(!cert_dir.join("cert.pem").exists());
        assert!(!cert_dir.join("key.pem").exists());

        fs::remove_dir_all(&store).ok();
        fs::remove_dir_all(&cert_dir).ok();
    }

    #[test]
    fn operator_missing_file_is_hard_error_not_self_sign() {
        let cert_dir = unique_dir("op-missing");
        let missing_cert = cert_dir.join("nope-cert.pem");
        let missing_key = cert_dir.join("nope-key.pem");
        let res = make_tls_acceptor(&cert_dir, Some(&missing_cert), Some(&missing_key));
        assert!(
            res.is_err(),
            "a missing operator cert must error, never self-sign"
        );
        // And it must NOT have generated a fallback self-signed cert.
        assert!(!cert_dir.join("cert.pem").exists());
        fs::remove_dir_all(&cert_dir).ok();
    }

    #[test]
    fn operator_cert_without_key_is_error() {
        let store = unique_dir("op-onearg");
        let (cert, _key) = write_operator_pem(&store);
        let cert_dir = unique_dir("op-onearg-certdir");
        // Only --cert, no --key: make_tls_acceptor rejects (defensive; async_main
        // also validates before calling).
        let res = make_tls_acceptor(&cert_dir, Some(&cert), None);
        assert!(res.is_err());
        fs::remove_dir_all(&store).ok();
        fs::remove_dir_all(&cert_dir).ok();
    }

    #[test]
    fn default_path_still_generates_self_signed() {
        let cert_dir = unique_dir("default");
        let mat = make_tls_acceptor(&cert_dir, None, None).expect("default self-signed");
        assert!(!mat.spki_der.is_empty());
        // Default path persists into cert_dir for stable TOFU.
        assert!(cert_dir.join("cert.pem").exists());
        assert!(cert_dir.join("key.pem").exists());
        fs::remove_dir_all(&cert_dir).ok();
    }
}

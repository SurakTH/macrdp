use std::fs;
use std::io::Read;
use std::os::unix::fs::MetadataExt;
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;

use anyhow::{anyhow, Context, Result};
use zeroize::Zeroizing;

pub(crate) const MAX_PASSWORD_FILE_BYTES: usize = 4096;

/// Read a password from `--password-file` after verifying it is a regular file
/// owned by the current user with no group/other mode bits and no extended
/// access control list; otherwise it is refused.
/// One trailing `\n` (or `\r\n`) is stripped; an empty password is an error.
/// The bytes are read into one buffer of a fixed size that is never
/// reallocated, so no unzeroized copy of the password is left on the heap.
pub(crate) fn read_password_file(path: &Path) -> Result<Zeroizing<String>> {
    // O_NONBLOCK: opening a FIFO without a writer would otherwise block
    // startup with no log line; it is refused below as not a regular file.
    let mut file = fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK)
        .open(path)
        .with_context(|| format!("opening password file {}", path.display()))?;
    // Check the opened file, not the path, so a swap between check and read
    // cannot pass a different file.
    let meta = file
        .metadata()
        .with_context(|| format!("reading metadata of password file {}", path.display()))?;
    if !meta.file_type().is_file() {
        return Err(anyhow!(
            "password file {} is not a regular file",
            path.display()
        ));
    }
    // SAFETY: geteuid has no preconditions and cannot fail.
    let euid = unsafe { libc::geteuid() };
    check_password_file_access(meta.mode(), meta.uid(), euid)
        .with_context(|| format!("password file {}", path.display()))?;
    // A macOS ACL can grant access that the mode bits do not show, for
    // example one inherited from the parent folder.
    #[cfg(target_os = "macos")]
    if has_extended_acl(&file).with_context(|| format!("password file {}", path.display()))? {
        return Err(anyhow!(
            "password file {} has an access control list; remove it with `chmod -N {}`",
            path.display(),
            path.display()
        ));
    }

    let mut buf = Zeroizing::new(vec![0u8; MAX_PASSWORD_FILE_BYTES + 1]);
    let mut len = 0;
    loop {
        let n = file
            .read(&mut buf[len..])
            .with_context(|| format!("reading password file {}", path.display()))?;
        if n == 0 {
            break;
        }
        len += n;
        if len == buf.len() {
            return Err(anyhow!(
                "password file {} is larger than {MAX_PASSWORD_FILE_BYTES} bytes",
                path.display()
            ));
        }
    }
    buf.truncate(len); // keeps the allocation
    let bytes = std::mem::take(&mut *buf);
    let mut s = match String::from_utf8(bytes) {
        Ok(s) => Zeroizing::new(s),
        Err(e) => {
            drop(Zeroizing::new(e.into_bytes()));
            return Err(anyhow!(
                "password file {} is not valid UTF-8",
                path.display()
            ));
        }
    };
    if s.ends_with('\n') {
        s.pop();
        if s.ends_with('\r') {
            s.pop();
        }
    }
    if s.is_empty() {
        return Err(anyhow!("password file {} is empty", path.display()));
    }
    Ok(s)
}

/// Whether the open file has an extended access control list (any entry).
#[cfg(target_os = "macos")]
fn has_extended_acl(file: &fs::File) -> Result<bool> {
    use std::os::fd::AsRawFd;

    // <sys/acl.h>; the libc crate does not declare these.
    const ACL_TYPE_EXTENDED: libc::c_int = 0x0000_0100;
    unsafe extern "C" {
        fn acl_get_fd_np(fd: libc::c_int, acl_type: libc::c_int) -> *mut libc::c_void;
        fn acl_free(obj: *mut libc::c_void) -> libc::c_int;
    }

    // SAFETY: the fd stays open while `file` is borrowed; a non-null result is
    // freed once below.
    let acl = unsafe { acl_get_fd_np(file.as_raw_fd(), ACL_TYPE_EXTENDED) };
    if acl.is_null() {
        let err = std::io::Error::last_os_error();
        // ENOENT: no ACL. ENOTSUP: the file system has no ACLs.
        return match err.raw_os_error() {
            Some(libc::ENOENT | libc::ENOTSUP) => Ok(false),
            _ => Err(err).context("reading its access control list"),
        };
    }
    // SAFETY: `acl` came from acl_get_fd_np and is not used after this.
    unsafe { acl_free(acl) };
    Ok(true)
}

/// The access rule for `--password-file`: owned by `euid` and no permission
/// bits for group or others.
pub(crate) fn check_password_file_access(mode: u32, owner: u32, euid: u32) -> Result<()> {
    if owner != euid {
        return Err(anyhow!(
            "is owned by uid {owner}, not by the user running macrdp (uid {euid})"
        ));
    }
    if mode & 0o077 != 0 {
        return Err(anyhow!(
            "has mode {:04o}; group and others must have no access (chmod 600)",
            mode & 0o7777
        ));
    }
    Ok(())
}

/// Shell out to `security find-generic-password -s s-macrdp -a <user> -w`,
/// which prints the password on stdout. The Keychain entry has to be
/// created out-of-band; this never prompts the user interactively.
pub(crate) fn read_password_from_keychain(username: &str) -> Result<Zeroizing<String>> {
    let out = std::process::Command::new("security")
        .args([
            "find-generic-password",
            "-s",
            "s-macrdp",
            "-a",
            username,
            "-w",
        ])
        .output()
        .context("invoke security(1)")?;
    if !out.status.success() {
        return Err(anyhow!(
            "keychain entry not found (run: security add-generic-password -s s-macrdp -a {username} -w)"
        ));
    }
    // Wrap as soon as we touch the bytes so the underlying allocation is
    // zeroed when this scope drops. `security` appends a single \n.
    let mut s = Zeroizing::new(
        String::from_utf8(out.stdout).map_err(|_| anyhow!("keychain returned non-UTF8 bytes"))?,
    );
    if s.ends_with('\n') {
        s.pop();
    }
    if s.is_empty() {
        return Err(anyhow!("keychain entry for s-macrdp is empty"));
    }
    Ok(s)
}

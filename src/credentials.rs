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

/// Read the generic-password Keychain item (`service = "s-macrdp"`,
/// `account = username`) directly in-process via macOS `Security.framework`
/// Read the user's macOS account password from the login Keychain directly via
/// `Security.framework` (`SecItemCopyMatching`) with `kSecUseAuthenticationUIFail`
/// so headless LaunchAgent startup never blocks on a modal prompt.
///
/// For ad-hoc / Homebrew upgrades where the new binary's CDHash is not yet in
/// the item's Keychain ACL (`errSecInteractionNotAllowed` / `errSecAuthFailed`),
/// falls back once to `/usr/bin/security find-generic-password` so existing
/// upgrades do not lock users out until they next save their password in
/// S' MacRDP Controller.
#[cfg(target_os = "macos")]
pub(crate) fn read_password_from_keychain(username: &str) -> Result<Zeroizing<String>> {
    use core_foundation::base::{kCFAllocatorDefault, CFGetTypeID, CFRelease, CFTypeRef, TCFType};
    use core_foundation::boolean::CFBoolean;
    use core_foundation::data::{CFDataGetBytePtr, CFDataGetLength, CFDataGetTypeID, CFDataRef};
    use core_foundation::dictionary::{
        kCFTypeDictionaryKeyCallBacks, kCFTypeDictionaryValueCallBacks, CFDictionaryCreate,
        CFDictionaryRef,
    };
    use core_foundation::string::{CFString, CFStringRef};
    use std::ffi::c_void;
    use std::ptr;

    #[link(name = "Security", kind = "framework")]
    unsafe extern "C" {
        static kSecClass: CFStringRef;
        static kSecClassGenericPassword: CFStringRef;
        static kSecAttrService: CFStringRef;
        static kSecAttrAccount: CFStringRef;
        static kSecReturnData: CFStringRef;
        static kSecMatchLimit: CFStringRef;
        static kSecMatchLimitOne: CFStringRef;
        static kSecUseAuthenticationUI: CFStringRef;
        static kSecUseAuthenticationUIFail: CFStringRef;
        fn SecItemCopyMatching(query: CFDictionaryRef, result: *mut CFTypeRef) -> i32;
    }

    const ERR_SEC_SUCCESS: i32 = 0;
    const ERR_SEC_AUTH_FAILED: i32 = -25293;
    const ERR_SEC_INTERACTION_NOT_ALLOWED: i32 = -25308;

    let service = CFString::new("s-macrdp");
    let account = CFString::new(username);
    let return_data = CFBoolean::true_value();

    let mut result: CFTypeRef = ptr::null();
    let status = unsafe {
        let keys: [*const c_void; 6] = [
            kSecClass as *const c_void,
            kSecAttrService as *const c_void,
            kSecAttrAccount as *const c_void,
            kSecReturnData as *const c_void,
            kSecMatchLimit as *const c_void,
            kSecUseAuthenticationUI as *const c_void,
        ];
        let values: [*const c_void; 6] = [
            kSecClassGenericPassword as *const c_void,
            service.as_concrete_TypeRef() as *const c_void,
            account.as_concrete_TypeRef() as *const c_void,
            return_data.as_concrete_TypeRef() as *const c_void,
            kSecMatchLimitOne as *const c_void,
            kSecUseAuthenticationUIFail as *const c_void,
        ];
        let query = CFDictionaryCreate(
            kCFAllocatorDefault,
            keys.as_ptr(),
            values.as_ptr(),
            keys.len() as isize,
            &kCFTypeDictionaryKeyCallBacks,
            &kCFTypeDictionaryValueCallBacks,
        );
        if query.is_null() {
            return Err(anyhow!("failed to build Security.framework Keychain query"));
        }
        let st = SecItemCopyMatching(query, &mut result);
        CFRelease(query as CFTypeRef);
        st
    };

    if status == ERR_SEC_INTERACTION_NOT_ALLOWED || status == ERR_SEC_AUTH_FAILED {
        if !result.is_null() {
            unsafe { CFRelease(result) };
        }
        // Only invoke the `/usr/bin/security` fallback on ad-hoc/Homebrew
        // builds when the default login Keychain is actually unlocked. If the
        // Keychain is locked (common right after boot) or this binary carries
        // a valid Developer ID signature (strict ACL intentionally omits
        // `/usr/bin/security`), spawning `security` would pop a blocking modal
        // dialog and defeat headless park-and-poll recovery (#266).
        if running_binary_is_developer_signed() {
            return Err(anyhow!(
                "keychain entry inaccessible on Developer ID build (OSStatus {status}; re-save password in S' MacRDP Controller)"
            ));
        }
        if !default_keychain_is_unlocked() {
            return Err(anyhow!(
                "login Keychain is locked (OSStatus {status}); waiting for Keychain unlock"
            ));
        }
        tracing::warn!(
            status,
            "direct Keychain lookup denied by ACL (re-save password in S' MacRDP Controller to refresh ACL); trying bounded /usr/bin/security fallback"
        );
        return read_password_via_security_cli(username).with_context(|| {
            format!(
                "keychain entry inaccessible (direct OSStatus {status}; re-save password in S' MacRDP Controller)"
            )
        });
    }

    if status != ERR_SEC_SUCCESS {
        if !result.is_null() {
            unsafe { CFRelease(result) };
        }
        return Err(anyhow!(
            "keychain entry not found or inaccessible (OSStatus {status}; save it in S' MacRDP Controller)"
        ));
    }
    if result.is_null() {
        return Err(anyhow!("keychain returned null data for s-macrdp"));
    }

    let mut bytes = unsafe {
        if CFGetTypeID(result) != CFDataGetTypeID() {
            CFRelease(result);
            return Err(anyhow!("keychain returned unexpected CoreFoundation type"));
        }
        let data_ref = result as CFDataRef;
        let len = CFDataGetLength(data_ref);
        let ptr = CFDataGetBytePtr(data_ref);
        let copied = if len > 0 && !ptr.is_null() {
            let mut buf = Zeroizing::new(vec![0u8; len as usize]);
            std::ptr::copy_nonoverlapping(ptr, buf.as_mut_ptr(), len as usize);
            buf
        } else {
            Zeroizing::new(Vec::new())
        };
        CFRelease(result);
        copied
    };

    let raw = std::mem::take(&mut *bytes);
    let s = match String::from_utf8(raw) {
        Ok(s) => Zeroizing::new(s),
        Err(e) => {
            drop(Zeroizing::new(e.into_bytes()));
            return Err(anyhow!("keychain returned non-UTF8 bytes"));
        }
    };
    if s.is_empty() {
        return Err(anyhow!("keychain entry for s-macrdp is empty"));
    }
    Ok(s)
}

#[cfg(target_os = "macos")]
fn default_keychain_is_unlocked() -> bool {
    use core_foundation::base::{CFRelease, CFTypeRef};
    use std::ptr;

    const K_SEC_UNLOCK_STATE_STATUS: u32 = 1;

    #[link(name = "Security", kind = "framework")]
    unsafe extern "C" {
        fn SecKeychainCopyDefault(keychain: *mut CFTypeRef) -> i32;
        fn SecKeychainGetStatus(keychain: CFTypeRef, status: *mut u32) -> i32;
    }

    unsafe {
        let mut kc: CFTypeRef = ptr::null();
        if SecKeychainCopyDefault(&mut kc) != 0 || kc.is_null() {
            return false;
        }
        let mut st: u32 = 0;
        let rc = SecKeychainGetStatus(kc, &mut st);
        CFRelease(kc);
        rc == 0 && (st & K_SEC_UNLOCK_STATE_STATUS) != 0
    }
}

#[cfg(target_os = "macos")]
fn running_binary_is_developer_signed() -> bool {
    use core_foundation::base::{CFGetTypeID, CFRelease, CFTypeRef, TCFType};
    use core_foundation::dictionary::{CFDictionaryGetValue, CFDictionaryRef};
    use core_foundation::string::{CFString, CFStringGetTypeID, CFStringRef};
    use std::ffi::c_void;
    use std::ptr;

    const K_SEC_CS_SIGNING_INFORMATION: u32 = 2;

    #[link(name = "Security", kind = "framework")]
    unsafe extern "C" {
        static kSecCodeInfoTeamIdentifier: CFStringRef;
        fn SecCodeCopySelf(flags: u32, self_code: *mut CFTypeRef) -> i32;
        fn SecCodeCheckValidity(code: CFTypeRef, flags: u32, requirement: CFTypeRef) -> i32;
        fn SecCodeCopySigningInformation(
            code: CFTypeRef,
            flags: u32,
            information: *mut CFDictionaryRef,
        ) -> i32;
    }

    unsafe {
        let mut code: CFTypeRef = ptr::null();
        if SecCodeCopySelf(0, &mut code) != 0 || code.is_null() {
            return false;
        }
        let valid = SecCodeCheckValidity(code, 0, ptr::null()) == 0;
        let mut info: CFDictionaryRef = ptr::null();
        let has_team = if valid
            && SecCodeCopySigningInformation(code, K_SEC_CS_SIGNING_INFORMATION, &mut info) == 0
            && !info.is_null()
        {
            let val = CFDictionaryGetValue(info, kSecCodeInfoTeamIdentifier as *const c_void);
            let non_empty = if !val.is_null() && CFGetTypeID(val) == CFStringGetTypeID() {
                let s = CFString::wrap_under_get_rule(val as CFStringRef);
                !s.to_string().is_empty()
            } else {
                false
            };
            CFRelease(info as CFTypeRef);
            non_empty
        } else {
            false
        };
        CFRelease(code);
        has_team
    }
}

#[cfg(target_os = "macos")]
fn read_password_via_security_cli(username: &str) -> Result<Zeroizing<String>> {
    use std::time::{Duration, Instant};

    const FALLBACK_TIMEOUT: Duration = Duration::from_secs(5);

    let mut child = std::process::Command::new("/usr/bin/security")
        .args([
            "find-generic-password",
            "-s",
            "s-macrdp",
            "-a",
            username,
            "-w",
        ])
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .spawn()
        .context("spawn /usr/bin/security")?;

    let Some(mut pipe) = child.stdout.take() else {
        let _ = child.kill();
        let _ = child.wait();
        return Err(anyhow!("/usr/bin/security stdout pipe unavailable"));
    };

    // Read stdout on a short helper thread into a fixed-size Zeroizing buffer
    // (no Vec reallocation) while enforcing a strict deadline so a prompt can
    // never hang headless startup.
    let reader = std::thread::spawn(move || -> std::io::Result<(Zeroizing<Vec<u8>>, usize)> {
        let mut buf = Zeroizing::new(vec![0u8; MAX_PASSWORD_FILE_BYTES + 1]);
        let mut len = 0usize;
        while len < buf.len() {
            match pipe.read(&mut buf[len..]) {
                Ok(0) => break,
                Ok(n) => len += n,
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(e) => return Err(e),
            }
        }
        Ok((buf, len))
    });

    let deadline = Instant::now() + FALLBACK_TIMEOUT;
    let status = loop {
        match child.try_wait().context("waiting on /usr/bin/security")? {
            Some(st) => break st,
            None if Instant::now() >= deadline => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(anyhow!(
                    "/usr/bin/security timed out after {}s",
                    FALLBACK_TIMEOUT.as_secs()
                ));
            }
            None => std::thread::sleep(Duration::from_millis(25)),
        }
    };

    let (mut buf, len) = reader
        .join()
        .map_err(|_| anyhow!("security stdout reader panicked"))?
        .context("reading /usr/bin/security stdout")?;
    if !status.success() {
        return Err(anyhow!("/usr/bin/security exited with status {status}"));
    }
    if len > MAX_PASSWORD_FILE_BYTES {
        return Err(anyhow!(
            "keychain password exceeds {MAX_PASSWORD_FILE_BYTES} bytes"
        ));
    }
    buf.truncate(len);
    let raw = std::mem::take(&mut *buf);
    let mut s = match String::from_utf8(raw) {
        Ok(s) => Zeroizing::new(s),
        Err(e) => {
            drop(Zeroizing::new(e.into_bytes()));
            return Err(anyhow!("/usr/bin/security returned non-UTF8 bytes"));
        }
    };
    if s.ends_with('\n') {
        s.pop();
        if s.ends_with('\r') {
            s.pop();
        }
    }
    if s.is_empty() {
        return Err(anyhow!("keychain entry for s-macrdp is empty"));
    }
    Ok(s)
}

#[cfg(not(target_os = "macos"))]
pub(crate) fn read_password_from_keychain(_username: &str) -> Result<Zeroizing<String>> {
    Err(anyhow!(
        "keychain credential lookup is only supported on macOS"
    ))
}

//! macrdp PC/SC **IFD handler** — the user-space reader driver macOS's
//! SmartCardServices (`com.apple.ifdreader.slotd`) loads. It implements the
//! public **IFDHandler v3.0** C ABI and forwards every card operation to the
//! macrdp process over a kernel-authenticated Unix-socket protocol; macrdp turns those into
//! MS-RDPESC calls to the *client's* real reader. Written from scratch so we
//! don't ship the GPL `vpcd` from vsmartcard.
//!
//! slotd loads this only when a USB device matching the bundle Info.plist's
//! `ifdVendorID`/`ifdProductID` is present (the macOS hotplug-trigger quirk).
//! It then calls the `IFDH*` functions below; we declare ourselves NOT
//! thread-safe (see `IFDHGetCapabilities`) so slotd serializes the calls, and a
//! single global `Mutex` guards the connection + cached ATR.
//!
//! Protocol (handler → macrdp request / macrdp → handler reply), all on
//! `/private/tmp/macrdp-scard-<MACRDP_SCARD_PORT>/bridge.sock`:
//!   POWER_ON  (1)            → [status:u8]; if 0: [atr_len:u8][atr…]  (1 = no card)
//!   POWER_OFF (2)            → [status:u8]
//!   TRANSMIT  (3)[send_len:u32][apdu…][recv_len:u32] → [status:u8]; if 0: [resp_len:u32][resp…]
//!   PRESENCE  (4)            → [present:u8]   (1 = card present)
//! (multi-byte lengths are big-endian.) `recv_len` is the caller's recv-buffer
//! size (`*RxLength`), forwarded so the server requests exactly that much from
//! the client's card instead of a fixed cap — needed for extended-length APDU
//! responses. When macrdp isn't listening (no client / no redirected reader)
//! connects fail and we report "no card".

#![allow(non_snake_case)]

use std::io::{Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::MetadataExt;
use std::os::unix::net::UnixStream;
#[path = "../../src/scard_ipc.rs"]
#[allow(dead_code)]
mod scard_ipc;
use std::os::raw::c_char;
use std::sync::{Mutex, OnceLock};
use std::time::Duration;

// ---- IFDHandler v3.0 C types ----
type Dword = u32;
type PUchar = *mut u8;
type PDword = *mut u32;
type ResponseCode = i32;
type Lpstr = *mut c_char;

#[repr(C)]
pub struct ScardIoHeader {
    protocol: Dword,
    length: Dword,
}

// ---- IFDHandler v3.0 result + action codes (from PCSC ifdhandler.h) ----
const IFD_SUCCESS: ResponseCode = 0;
const IFD_ERROR_TAG: ResponseCode = 600;
const IFD_ERROR_POWER_ACTION: ResponseCode = 608;
const IFD_COMMUNICATION_ERROR: ResponseCode = 612;
const IFD_NOT_SUPPORTED: ResponseCode = 614;
const IFD_ICC_PRESENT: ResponseCode = 615;
const IFD_ICC_NOT_PRESENT: ResponseCode = 616;

const IFD_POWER_UP: Dword = 500;
const IFD_POWER_DOWN: Dword = 501;
const IFD_RESET: Dword = 502;

const TAG_IFD_ATR: Dword = 0x0303;
const TAG_IFD_SLOT_THREAD_SAFE: Dword = 0x0FAC;
const TAG_IFD_THREAD_SAFE: Dword = 0x0FAD;
const TAG_IFD_SLOTS_NUMBER: Dword = 0x0FAE;
const TAG_IFD_SIMULTANEOUS_ACCESS: Dword = 0x0FAF;

const MAX_ATR: usize = 33;
/// Upper bound on an APDU response length (ISO 7816 extended max + SW1/SW2).
/// Validated *before* allocating `vec![0u8; len]` so a bogus wire length can
/// never crash `com.apple.ifdreader.slotd`.
const MAX_APDU_RESP: usize = 65_546;
const IO_TIMEOUT: Duration = Duration::from_millis(5000);

// ---- protocol opcodes ----
const CMD_POWER_ON: u8 = 1;
const CMD_POWER_OFF: u8 = 2;
const CMD_TRANSMIT: u8 = 3;
const CMD_PRESENCE: u8 = 4;
const CMD_RESET: u8 = 5;

/// The socket namespace macrdp listens on. Overridable via `MACRDP_SCARD_PORT`
/// (read once at load) so a non-default macrdp build still connects.
fn port() -> u16 {
    std::env::var("MACRDP_SCARD_PORT")
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(40242)
}

#[derive(Default)]
struct State {
    stream: Option<UnixStream>,
    atr: Vec<u8>,
}

fn state() -> &'static Mutex<State> {
    static S: OnceLock<Mutex<State>> = OnceLock::new();
    S.get_or_init(|| Mutex::new(State::default()))
}

impl State {
    /// Ensure a live connection to macrdp, dialing on demand. Returns the stream
    /// or `None` if macrdp isn't listening (no client / no redirected reader).
    fn conn(&mut self) -> Option<&mut UnixStream> {
        if self.stream.is_none() {
            let path = scard_ipc::socket_path(port());
            // The installer pins the serving UID in a root-owned file. Validate
            // both directory and peer; do not trust a squatted socket.
            let owner_file =
                std::path::Path::new("/Library/Application Support/macrdp/ifd-server.uid");
            let owner_parent = std::fs::symlink_metadata(owner_file.parent()?).ok()?;
            if !owner_parent.is_dir() || owner_parent.uid() != 0 || owner_parent.mode() & 0o022 != 0
            {
                return None;
            }
            let meta = std::fs::symlink_metadata(owner_file).ok()?;
            if !meta.is_file() || meta.uid() != 0 || meta.mode() & 0o022 != 0 {
                return None;
            }
            let configured_uid: u32 = std::fs::read_to_string(owner_file)
                .ok()?
                .trim()
                .parse()
                .ok()?;
            let owner = std::fs::symlink_metadata(path.parent()?).ok()?.uid();
            if owner != configured_uid {
                return None;
            }
            scard_ipc::validate_directory(path.parent()?, owner).ok()?;
            match scard_ipc::connect_timeout(&path, Duration::from_millis(300)) {
                Ok(s) => {
                    let _ = s.set_read_timeout(Some(IO_TIMEOUT));
                    let _ = s.set_write_timeout(Some(IO_TIMEOUT));
                    if scard_ipc::peer_uid(s.as_raw_fd()).ok()? != owner {
                        return None;
                    }
                    self.stream = Some(s);
                }
                Err(_) => return None,
            }
        }
        self.stream.as_mut()
    }

    /// Drop the connection so the next op redials (after any I/O error).
    fn reset(&mut self) {
        self.stream = None;
        self.atr.clear();
    }
}

/// Run `f` with a live connection; on any I/O error, reset and yield `Err(())`.
fn with_conn<T>(
    s: &mut State,
    f: impl FnOnce(&mut UnixStream) -> std::io::Result<T>,
) -> Result<T, ()> {
    let Some(stream) = s.conn() else {
        return Err(());
    };
    match f(stream) {
        Ok(v) => Ok(v),
        Err(_) => {
            s.reset();
            Err(())
        }
    }
}

fn read_u8(s: &mut UnixStream) -> std::io::Result<u8> {
    let mut b = [0u8; 1];
    s.read_exact(&mut b)?;
    Ok(b[0])
}

fn read_u32(s: &mut UnixStream) -> std::io::Result<u32> {
    let mut b = [0u8; 4];
    s.read_exact(&mut b)?;
    Ok(u32::from_be_bytes(b))
}

fn read_vec(s: &mut UnixStream, len: usize) -> std::io::Result<Vec<u8>> {
    let mut v = vec![0u8; len];
    s.read_exact(&mut v)?;
    Ok(v)
}

fn lock_state() -> std::sync::MutexGuard<'static, State> {
    state().lock().unwrap_or_else(|e| e.into_inner())
}

fn ffi_guard(f: impl FnOnce() -> ResponseCode) -> ResponseCode {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)).unwrap_or(IFD_COMMUNICATION_ERROR)
}

fn bounded_resp_len(wire_len: u32, caller_cap: usize) -> Option<usize> {
    let len = usize::try_from(wire_len).ok()?;
    if len > caller_cap.min(MAX_APDU_RESP) {
        None
    } else {
        Some(len)
    }
}

// ---- IFDHandler v3.0 entry points ----

/// Open the reader (called when slotd matches the trigger device). We connect
/// lazily per op, so just clear stale state.
#[no_mangle]
pub extern "C" fn IFDHCreateChannelByName(_Lun: Dword, _DeviceName: Lpstr) -> ResponseCode {
    ffi_guard(|| {
        lock_state().reset();
        IFD_SUCCESS
    })
}

#[no_mangle]
pub extern "C" fn IFDHCreateChannel(_Lun: Dword, _Channel: Dword) -> ResponseCode {
    ffi_guard(|| {
        lock_state().reset();
        IFD_SUCCESS
    })
}

#[no_mangle]
pub extern "C" fn IFDHCloseChannel(_Lun: Dword) -> ResponseCode {
    ffi_guard(|| {
        let mut s = lock_state();
        // Best-effort power-off, then drop the connection.
        let _ = with_conn(&mut s, |c| {
            c.write_all(&[CMD_POWER_OFF]).and_then(|_| read_u8(c))
        });
        s.reset();
        IFD_SUCCESS
    })
}

/// Report fixed capabilities. The buffer at `Value` has capacity `*Length` on
/// input; we write the value and set `*Length` to its real size.
/// # Safety
/// Pointer arguments must reference valid buffers of the sizes specified by
/// the IFDHandler v3.0 ABI for the duration of this call.
#[no_mangle]
pub unsafe extern "C" fn IFDHGetCapabilities(
    _Lun: Dword,
    Tag: Dword,
    Length: PDword,
    Value: PUchar,
) -> ResponseCode {
    ffi_guard(|| {
        if Length.is_null() {
            return IFD_COMMUNICATION_ERROR;
        }
        let cap = unsafe { *Length } as usize;
        let write_bytes = |bytes: &[u8]| -> bool {
            if Value.is_null() || cap < bytes.len() {
                return false;
            }
            unsafe {
                std::ptr::copy_nonoverlapping(bytes.as_ptr(), Value, bytes.len());
                *Length = bytes.len() as u32;
            }
            true
        };
        match Tag {
            TAG_IFD_SLOTS_NUMBER | TAG_IFD_SIMULTANEOUS_ACCESS => {
                if write_bytes(&[1u8]) {
                    IFD_SUCCESS
                } else {
                    IFD_ERROR_TAG
                }
            }
            TAG_IFD_THREAD_SAFE | TAG_IFD_SLOT_THREAD_SAFE => {
                if write_bytes(&[0u8]) {
                    IFD_SUCCESS
                } else {
                    IFD_ERROR_TAG
                }
            }
            TAG_IFD_ATR => {
                let atr = lock_state().atr.clone();
                if write_bytes(&atr) {
                    IFD_SUCCESS
                } else {
                    IFD_ERROR_TAG
                }
            }
            _ => IFD_ERROR_TAG,
        }
    })
}

#[no_mangle]
pub extern "C" fn IFDHSetCapabilities(
    _Lun: Dword,
    _Tag: Dword,
    _Length: Dword,
    _Value: PUchar,
) -> ResponseCode {
    // We hold no settable capabilities; accept as a no-op.
    IFD_SUCCESS
}

#[no_mangle]
pub extern "C" fn IFDHSetProtocolParameters(
    _Lun: Dword,
    _Protocol: Dword,
    _Flags: u8,
    _PTS1: u8,
    _PTS2: u8,
    _PTS3: u8,
) -> ResponseCode {
    // The client's real reader negotiates the protocol; accept whatever slotd asks.
    IFD_SUCCESS
}

/// Power up / reset → fetch the card's ATR; power down → release it.
/// # Safety
/// Pointer arguments must reference valid buffers of the sizes specified by
/// the IFDHandler v3.0 ABI for the duration of this call.
#[no_mangle]
pub unsafe extern "C" fn IFDHPowerICC(
    _Lun: Dword,
    Action: Dword,
    Atr: PUchar,
    AtrLength: PDword,
) -> ResponseCode {
    ffi_guard(|| {
        let mut s = lock_state();
        match Action {
            IFD_POWER_UP | IFD_RESET => {
                let opcode = if Action == IFD_RESET {
                    CMD_RESET
                } else {
                    CMD_POWER_ON
                };
                let result = with_conn(&mut s, |c| {
                    c.write_all(&[opcode])?;
                    let status = read_u8(c)?;
                    if status != 0 {
                        return Ok(None); // no card
                    }
                    let len = read_u8(c)? as usize;
                    if len == 0 || len > MAX_ATR {
                        return Err(std::io::Error::new(
                            std::io::ErrorKind::InvalidData,
                            "ATR length out of bounds",
                        ));
                    }
                    Ok(Some(read_vec(c, len)?))
                });
                match result {
                    Ok(Some(atr)) if !atr.is_empty() && atr.len() <= MAX_ATR => {
                        s.atr = atr.clone();
                        if Atr.is_null() || AtrLength.is_null() {
                            return IFD_COMMUNICATION_ERROR;
                        }
                        // Per the IFDHandler v3.0 contract the `Atr` buffer is always
                        // MAX_ATR_SIZE (33) and `*AtrLength` is OUTPUT-only — macOS
                        // slotd passes it in as 0, so we must NOT treat it as an input
                        // capacity bound. We already guard atr.len() <= MAX_ATR above.
                        unsafe {
                            std::ptr::copy_nonoverlapping(atr.as_ptr(), Atr, atr.len());
                            *AtrLength = atr.len() as u32;
                        }
                        IFD_SUCCESS
                    }
                    _ => {
                        s.atr.clear();
                        if !AtrLength.is_null() {
                            unsafe { *AtrLength = 0 };
                        }
                        IFD_ERROR_POWER_ACTION
                    }
                }
            }
            IFD_POWER_DOWN => {
                let _ = with_conn(&mut s, |c| {
                    c.write_all(&[CMD_POWER_OFF]).and_then(|_| read_u8(c))
                });
                s.atr.clear();
                if !AtrLength.is_null() {
                    unsafe { *AtrLength = 0 };
                }
                IFD_SUCCESS
            }
            _ => IFD_NOT_SUPPORTED,
        }
    })
}

/// Forward one command APDU to the client's card and return its response.
/// # Safety
/// Pointer arguments must reference valid buffers of the sizes specified by
/// the IFDHandler v3.0 ABI for the duration of this call.
#[no_mangle]
pub unsafe extern "C" fn IFDHTransmitToICC(
    _Lun: Dword,
    _SendPci: ScardIoHeader,
    TxBuffer: PUchar,
    TxLength: Dword,
    RxBuffer: PUchar,
    RxLength: PDword,
    RecvPci: *mut ScardIoHeader,
) -> ResponseCode {
    ffi_guard(|| {
        if RxLength.is_null() || RxBuffer.is_null() {
            return IFD_COMMUNICATION_ERROR;
        }
        // Reject contradictory caller pointers BEFORE transmitting to the
        // physical card (avoiding irreversible side effects like PIN/sign ops).
        if TxLength > 0 && TxBuffer.is_null() {
            return IFD_COMMUNICATION_ERROR;
        }
        // Caller's recv-buffer capacity; forwarded so the server requests exactly
        // this much from the card (extended responses need more than a fixed cap).
        let recv_cap: u32 = unsafe { *RxLength };
        let cap = recv_cap as usize;
        let apdu: Vec<u8> = if TxLength == 0 {
            Vec::new()
        } else {
            let tx_len = TxLength as usize;
            if tx_len > MAX_APDU_RESP {
                return IFD_COMMUNICATION_ERROR;
            }
            unsafe { std::slice::from_raw_parts(TxBuffer, tx_len).to_vec() }
        };

        let mut s = lock_state();
        let result = with_conn(&mut s, |c| {
            let mut req = Vec::with_capacity(9 + apdu.len());
            req.push(CMD_TRANSMIT);
            req.extend_from_slice(&(apdu.len() as u32).to_be_bytes()); // send_len
            req.extend_from_slice(&apdu);
            req.extend_from_slice(&recv_cap.to_be_bytes()); // recv_len
            c.write_all(&req)?;
            let status = read_u8(c)?;
            if status != 0 {
                return Ok(None);
            }
            let wire_len = read_u32(c)?;
            // Validate length BEFORE allocating `vec![0u8; len]` so a huge or
            // bogus wire length cannot OOM `com.apple.ifdreader.slotd`.
            let Some(len) = bounded_resp_len(wire_len, cap) else {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "response length exceeds caller capacity or APDU cap",
                ));
            };
            Ok(Some(read_vec(c, len)?))
        });

        match result {
            Ok(Some(resp)) => {
                if RxBuffer.is_null() || cap < resp.len() {
                    return IFD_COMMUNICATION_ERROR;
                }
                unsafe {
                    std::ptr::copy_nonoverlapping(resp.as_ptr(), RxBuffer, resp.len());
                    *RxLength = resp.len() as u32;
                    if !RecvPci.is_null() {
                        (*RecvPci).protocol = _SendPci.protocol;
                    }
                }
                IFD_SUCCESS
            }
            _ => IFD_COMMUNICATION_ERROR,
        }
    })
}

/// # Safety
/// Pointer arguments must reference valid buffers of the sizes specified by
/// the IFDHandler v3.0 ABI for the duration of this call.
#[no_mangle]
pub unsafe extern "C" fn IFDHControl(
    _Lun: Dword,
    _dwControlCode: Dword,
    _TxBuffer: PUchar,
    _TxLength: Dword,
    _RxBuffer: PUchar,
    _RxLength: Dword,
    pdwBytesReturned: PDword,
) -> ResponseCode {
    ffi_guard(|| {
        if !pdwBytesReturned.is_null() {
            unsafe { *pdwBytesReturned = 0 };
        }
        IFD_NOT_SUPPORTED
    })
}

/// Is a card present? Polled frequently by slotd.
#[no_mangle]
pub extern "C" fn IFDHICCPresence(_Lun: Dword) -> ResponseCode {
    ffi_guard(|| {
        let mut s = lock_state();
        let present = with_conn(&mut s, |c| {
            c.write_all(&[CMD_PRESENCE])?;
            read_u8(c)
        });
        match present {
            Ok(1) => IFD_ICC_PRESENT,
            Ok(_) => IFD_ICC_NOT_PRESENT,
            Err(()) => IFD_ICC_NOT_PRESENT, // macrdp not listening → no card
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bounded_resp_len_rejects_oversized_wire_lengths_before_alloc() {
        assert_eq!(bounded_resp_len(256, 512), Some(256));
        assert_eq!(bounded_resp_len(512, 512), Some(512));
        assert_eq!(bounded_resp_len(513, 512), None);
        assert_eq!(bounded_resp_len(u32::MAX, usize::MAX), None);
        assert_eq!(
            bounded_resp_len((MAX_APDU_RESP as u32) + 1, 1_000_000),
            None
        );
    }

    #[test]
    fn ffi_guard_converts_panic_to_communication_error() {
        let rc = ffi_guard(|| panic!("simulated FFI panic"));
        assert_eq!(rc, IFD_COMMUNICATION_ERROR);
    }

    #[test]
    fn transmit_rejects_null_rx_or_tx_before_io() {
        let pci = ScardIoHeader {
            protocol: 1,
            length: 8,
        };
        let mut rx_len: Dword = 256;
        let mut rx_buf = [0u8; 256];
        // Null RxBuffer must fail immediately.
        let rc1 = unsafe {
            IFDHTransmitToICC(
                0,
                ScardIoHeader { ..pci },
                std::ptr::null_mut(),
                0,
                std::ptr::null_mut(),
                &mut rx_len,
                std::ptr::null_mut(),
            )
        };
        assert_eq!(rc1, IFD_COMMUNICATION_ERROR);
        // Non-zero TxLength with null TxBuffer must fail immediately.
        let rc2 = unsafe {
            IFDHTransmitToICC(
                0,
                pci,
                std::ptr::null_mut(),
                4,
                rx_buf.as_mut_ptr(),
                &mut rx_len,
                std::ptr::null_mut(),
            )
        };
        assert_eq!(rc2, IFD_COMMUNICATION_ERROR);
    }
}

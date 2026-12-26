//! Shield-window IPC client.
//!
//! Drives the `macrdpshield` helper process, which draws an opaque black window
//! over each physical panel for the headless blanking modes. The helper listens
//! on a private `0600` `AF_UNIX` socket inside a `0700` per-process directory
//! (`MACRDP_SHIELD_SOCKET`), preventing any other local user or sandboxed app
//! from dropping privacy shields or squatting a fixed loopback TCP port.
//!
//! **This is deliberately NOT modelled on [`crate::switcher_hud`].** The HUD is
//! cosmetic, so it fires and forgets onto a bounded channel and drops commands
//! when the helper is down. A shield is a *privacy* mechanism: a dropped SHOW
//! means the physical panel keeps displaying the desktop while the operator
//! believes it is blanked. So every call here is **synchronous, waits for the
//! helper's reply, and returns the number of displays actually shielded**.
//!
//! Wire framing mirrors [`crate::switcher_hud`] (opcode `u8` + big-endian):
//!   SHOW(1): [exclude_count:u16] then exclude_count×[display_id:u32]
//!            → reply [status:u8][shielded_count:u16]
//!   HIDE(3): (no payload) → reply [status:u8][shielded_count:u16=0]

use anyhow::{anyhow, Context, Result};
use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::sync::{Mutex, OnceLock};
use std::time::Duration;

const WRITE_TIMEOUT: Duration = Duration::from_millis(250);
/// Bounded so a wedged helper cannot hang the caller.
const READ_TIMEOUT: Duration = Duration::from_millis(1000);

const CONNECT_ATTEMPTS: usize = 6;
const CONNECT_RETRY_DELAY: Duration = Duration::from_millis(100);

static SOCKET_PATH: OnceLock<Mutex<Option<PathBuf>>> = OnceLock::new();

fn socket_path_slot() -> &'static Mutex<Option<PathBuf>> {
    SOCKET_PATH.get_or_init(|| Mutex::new(None))
}

/// Set the private `AF_UNIX` socket path for the active `macrdpshield` helper.
/// Called by `spawn_shield_helper` right before spawning the child process.
pub fn set_socket_path(path: PathBuf) {
    *socket_path_slot().lock().unwrap_or_else(|e| e.into_inner()) = Some(path);
}

fn current_socket_path() -> Option<PathBuf> {
    if let Some(p) = socket_path_slot()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clone()
    {
        return Some(p);
    }
    std::env::var_os("MACRDP_SHIELD_SOCKET")
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
}

fn connect() -> Result<UnixStream> {
    let path = current_socket_path()
        .ok_or_else(|| anyhow!("macrdpshield socket path is not configured"))?;
    let mut last: Option<std::io::Error> = None;
    for attempt in 0..CONNECT_ATTEMPTS {
        match UnixStream::connect(&path) {
            Ok(s) => {
                s.set_write_timeout(Some(WRITE_TIMEOUT)).ok();
                return Ok(s);
            }
            Err(e) => {
                last = Some(e);
                if attempt + 1 < CONNECT_ATTEMPTS {
                    std::thread::sleep(CONNECT_RETRY_DELAY);
                }
            }
        }
    }
    Err(anyhow!(
        "could not reach the macrdpshield helper on {} after {CONNECT_ATTEMPTS} attempts: {}",
        path.display(),
        last.map(|e| e.to_string())
            .unwrap_or_else(|| "unknown".into())
    ))
}

/// Send a frame and wait for the helper's `[status:u8][count:u16]` reply.
/// Returns the number of displays the helper reports it actually shielded.
fn send(frame: &[u8]) -> Result<u16> {
    let mut s = connect()?;
    s.set_read_timeout(Some(READ_TIMEOUT)).ok();
    s.write_all(frame)
        .context("writing to the macrdpshield helper")?;
    s.flush().context("flushing to the macrdpshield helper")?;

    let mut reply = [0u8; 3];
    s.read_exact(&mut reply).context(
        "no reply from the macrdpshield helper — it may be wedged, or another \
         process may hold its port",
    )?;
    if reply[0] != 0 {
        return Err(anyhow!("macrdpshield reported failure status {}", reply[0]));
    }
    Ok(u16::from_be_bytes([reply[1], reply[2]]))
}

/// Encode SHOW. Split out so it can be unit-tested without a live helper.
fn encode_show(exclude_ids: &[u32]) -> Vec<u8> {
    let mut b = Vec::with_capacity(3 + exclude_ids.len() * 4);
    b.push(1);
    let count = u16::try_from(exclude_ids.len()).unwrap_or(u16::MAX);
    b.extend_from_slice(&count.to_be_bytes());
    for id in exclude_ids.iter().take(count as usize) {
        b.extend_from_slice(&id.to_be_bytes());
    }
    b
}

fn encode_hide() -> Vec<u8> {
    vec![3]
}

/// Shield every screen EXCEPT `exclude_ids` (the virtual display the client is
/// watching). Returns the number of displays actually shielded.
///
/// Idempotent — re-sending reconciles rather than stacking — so this doubles as
/// the "re-fit after a display change" call.
///
/// Refuses an empty exclude list: that would tell the helper to shield *every*
/// screen including the virtual display, blacking out the remote session too.
/// Every real caller has a vd id to exclude, so an empty list is a bug.
pub fn show(exclude_ids: &[u32]) -> Result<u16> {
    if exclude_ids.is_empty() {
        return Err(anyhow!(
            "shield show called with an empty exclude list — that would shield \
             the virtual display too and black out the remote session"
        ));
    }
    send(&encode_show(exclude_ids))
}

/// Tear every shield down. Best-effort by contract — the caller is usually a
/// `Drop`, and the helper exiting also removes the shields, so a failure here is
/// logged rather than propagated.
pub fn hide() -> Result<()> {
    send(&encode_hide()).map(|_| ())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn show_frame_is_opcode_count_then_ids() {
        assert_eq!(
            encode_show(&[0x0102_0304, 0x0A0B_0C0D]),
            vec![1, 0, 2, 0x01, 0x02, 0x03, 0x04, 0x0A, 0x0B, 0x0C, 0x0D]
        );
    }

    #[test]
    fn show_frame_with_one_display() {
        assert_eq!(encode_show(&[7]), vec![1, 0, 1, 0, 0, 0, 7]);
    }

    #[test]
    fn hide_frame_is_bare_opcode() {
        assert_eq!(encode_hide(), vec![3]);
    }

    #[test]
    fn show_rejects_an_empty_display_list() {
        // Guards against silently "blanking nothing" and reporting success.
        assert!(show(&[]).is_err());
    }
}

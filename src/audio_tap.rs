use std::ffi::c_void;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::ptr::NonNull;
use std::time::{Duration, Instant};

use tokio::io::unix::AsyncFd;

unsafe extern "C" {
    fn macrdp_audio_tap_open(error: *mut i32) -> *mut c_void;
    fn macrdp_audio_tap_close(tap: *mut c_void);
    fn macrdp_audio_tap_notify_fd(tap: *mut c_void) -> i32;
    fn macrdp_audio_tap_clear_signal(tap: *mut c_void);
    fn macrdp_audio_tap_output_running() -> bool;
    fn macrdp_audio_tap_read(
        tap: *mut c_void,
        left: *mut f32,
        right: *mut f32,
        capacity: u32,
        age_nanos: *mut u64,
    ) -> u32;
}

// Must match TapMaxFrames in audio_tap.m.
const MAX_FRAMES: usize = 1024;

pub(super) struct CoreAudioTap {
    // Dropped BEFORE `native` so tokio deregisters the dup'd fd from kqueue
    // before `macrdp_audio_tap_close` closes the original pipe.
    notify_fd: Option<AsyncFd<OwnedFd>>,
    native: NonNull<c_void>,
    left_scratch: Vec<f32>,
    right_scratch: Vec<f32>,
    next_silence_at: Instant,
    last_health_check: Instant,
    missing_while_playing: bool,
}

impl CoreAudioTap {
    pub(super) fn open() -> Result<Self, i32> {
        let mut error = 0;
        let tap = unsafe { macrdp_audio_tap_open(&mut error) };
        let native = NonNull::new(tap).ok_or(error)?;
        let raw_fd = unsafe { macrdp_audio_tap_notify_fd(native.as_ptr()) };
        let notify_fd = if raw_fd >= 0 {
            let dup_fd = unsafe { libc::fcntl(raw_fd, libc::F_DUPFD_CLOEXEC, 0) };
            if dup_fd >= 0 {
                // SAFETY: `dup_fd` is a fresh non-blocking pipe read fd owned
                // exclusively by `OwnedFd`, which lives inside `AsyncFd` until
                // `AsyncFd` is dropped and deregistered from the reactor.
                unsafe {
                    let owned = OwnedFd::from_raw_fd(dup_fd);
                    AsyncFd::register_with_interest(owned, tokio::io::Interest::READABLE).ok()
                }
            } else {
                None
            }
        } else {
            None
        };
        let now = Instant::now();
        Ok(Self {
            notify_fd,
            native,
            left_scratch: vec![0.0; MAX_FRAMES],
            right_scratch: vec![0.0; MAX_FRAMES],
            next_silence_at: now + Duration::from_millis(25),
            last_health_check: now,
            missing_while_playing: false,
        })
    }

    pub(super) async fn next(
        &mut self,
        stats: Option<&crate::stats::SessionStats>,
    ) -> Option<(Vec<f32>, Vec<f32>)> {
        let mut age_nanos = u64::MAX;
        loop {
            let frames = unsafe {
                macrdp_audio_tap_read(
                    self.native.as_ptr(),
                    self.left_scratch.as_mut_ptr(),
                    self.right_scratch.as_mut_ptr(),
                    MAX_FRAMES as u32,
                    &mut age_nanos,
                )
            } as usize;
            let now = Instant::now();
            if frames != 0 {
                // Even a 512-frame device normally delivers several buffers
                // within 25 ms. Wait for a genuine gap before adding silence.
                self.next_silence_at = now + Duration::from_millis(25);
                self.last_health_check = now;
                self.missing_while_playing = false;
                if let Some(stats) = stats {
                    if age_nanos <= Duration::from_secs(10).as_nanos() as u64 {
                        stats
                            .audio_capture_age
                            .record(Duration::from_nanos(age_nanos));
                    }
                }
                return Some((
                    self.left_scratch[..frames].to_vec(),
                    self.right_scratch[..frames].to_vec(),
                ));
            }
            if now >= self.next_silence_at {
                if now.duration_since(self.last_health_check) >= Duration::from_millis(750) {
                    self.last_health_check = now;
                    let playing = unsafe { macrdp_audio_tap_output_running() };
                    if playing && self.missing_while_playing {
                        return None;
                    }
                    self.missing_while_playing = playing;
                }
                // An idle output can stop the hardware callback. Keep the
                // client clock fed while allowing the tap to wake up again.
                let next = self.next_silence_at + Duration::from_millis(10);
                self.next_silence_at = if next <= now {
                    now + Duration::from_millis(10)
                } else {
                    next
                };
                let muted = vec![0.0; super::RESAMPLE_CHUNK];
                return Some((muted.clone(), muted));
            }
            // Event-driven wakeup via the non-blocking pipe signalled by
            // `receiveAudio`, bounded by `next_silence_at` (zero 500 Hz polling).
            // Clear `pipeSignaled` (SeqCst) and re-check the ring once before
            // sleeping so a concurrent callback cannot lose a wakeup.
            if let Some(ref notify) = self.notify_fd {
                unsafe { macrdp_audio_tap_clear_signal(self.native.as_ptr()) };
                let recheck = unsafe {
                    macrdp_audio_tap_read(
                        self.native.as_ptr(),
                        self.left_scratch.as_mut_ptr(),
                        self.right_scratch.as_mut_ptr(),
                        MAX_FRAMES as u32,
                        &mut age_nanos,
                    )
                } as usize;
                if recheck != 0 {
                    let now = Instant::now();
                    self.next_silence_at = now + Duration::from_millis(25);
                    self.last_health_check = now;
                    self.missing_while_playing = false;
                    if let Some(stats) = stats {
                        if age_nanos <= Duration::from_secs(10).as_nanos() as u64 {
                            stats
                                .audio_capture_age
                                .record(Duration::from_nanos(age_nanos));
                        }
                    }
                    return Some((
                        self.left_scratch[..recheck].to_vec(),
                        self.right_scratch[..recheck].to_vec(),
                    ));
                }
                if let Ok(Ok(mut guard)) =
                    tokio::time::timeout_at(self.next_silence_at.into(), notify.readable()).await
                {
                    let fd = notify.get_ref().as_raw_fd();
                    let mut drain = [0u8; 64];
                    loop {
                        let n = unsafe { libc::read(fd, drain.as_mut_ptr().cast(), drain.len()) };
                        if n > 0 {
                            continue;
                        }
                        if n == 0 {
                            guard.clear_ready();
                            break;
                        }
                        let err = std::io::Error::last_os_error();
                        if err.kind() == std::io::ErrorKind::Interrupted {
                            continue;
                        }
                        if err.kind() == std::io::ErrorKind::WouldBlock {
                            guard.clear_ready();
                        }
                        break;
                    }
                }
            } else {
                tokio::time::sleep(Duration::from_millis(2)).await;
            }
        }
    }
}

impl Drop for CoreAudioTap {
    fn drop(&mut self) {
        // Deregister from tokio reactor before closing the underlying pipe fd.
        self.notify_fd = None;
        unsafe { macrdp_audio_tap_close(self.native.as_ptr()) };
    }
}

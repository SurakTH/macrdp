//! Camera redirection (MS-RDPECAM) — **Phase 1: protocol negotiation → samples**.
//!
//! macrdp is the RDP server / presenting side: a physical webcam lives on the
//! client, and when the user enables "Video capture devices" in the client's
//! local-resources the client redirects it over the MS-RDPECAM *Video Capture
//! Virtual Channel Extension* (enumeration channel `RDCamera_Device_Enumerator`).
//! The decrypted-pcap investigation (see `docs/rdp-camera-redirection-feasibility.md`
//! and the `project_camera_redirection_feasibility` memory) proved mstsc redirects
//! the webcam over this dedicated video channel, NOT USB/URBDRC.
//!
//! [`MacCamera`] is the macrdp-side factory. The MS-RDPECAM state machine —
//! enumerator handshake, per-device channel, stream/media-type negotiation, and
//! the SampleRequest↔SampleResponse pull loop — lives in the vendored
//! `ironrdp-server` ([`RdCameraServer`] + `RdCameraDeviceProcessor`, divergence 19).
//!
//! The full pipeline is LIVE (Phases 1–3, verified 2026-07-20): H.264 samples arrive
//! over TCP → [`decode`] turns them into `420v` `CVPixelBuffer`s (VideoToolbox) →
//! [`feed`] enqueues those onto the CoreMediaIO sink of the **macrdp Camera** system
//! extension (`gui/Sources/macrdpcamera`), which presents them as a real macOS camera
//! in Photo Booth / Zoom / FaceTime. Phase 4 (migrating the channel to UDP) is
//! scoped but deferred — TCP carries the stream fine.
//!
//! This file stays the cross-platform policy layer; the macOS-specific decode and
//! CMIO-feed code is behind `#[cfg(target_os = "macos")]` submodules.
//!
//! The factory carries the connection's server-event sender (`ServerEventSender`)
//! so the enumerator can ask the event loop to open a per-device channel — exactly
//! the URBDRC `MacUsb` pattern.
//!
//! Gated behind `--enable-camera-redirection`; when the factory isn't installed the
//! `RDCamera_Device_Enumerator` channel is never advertised (byte-identical build).

use tokio::sync::mpsc;

use ironrdp_server::{
    CameraSampleSink, RdCameraServer, RdCameraServerFactory, ServerEvent, ServerEventSender,
};

#[cfg(target_os = "macos")]
mod decode;
#[cfg(target_os = "macos")]
mod feed;

/// MS-RDPECAM `CAM_MEDIA_FORMAT` for H.264.
const FORMAT_H264: u8 = 0x01;

/// Opt-in decode diagnostics (`MACRDP_CAMERA_DUMP=1`): write the raw H.264 elementary
/// stream (~10 MiB cap) plus the first few decoded frames as PNG to `$TMPDIR`, and
/// report average luma. These exist to debug the decode path (is the source black? is
/// the bitstream decodable?) and are **off by default** — a camera session shouldn't
/// litter `$TMPDIR` or pay for the per-frame luma scan in normal use.
///
/// Deliberately NOT `#[cfg(target_os = "macos")]`: the raw-stream dump lives in the
/// cross-platform `on_media_type`, so gating this on macOS breaks the Linux stub build.
pub(crate) fn camera_dump_enabled() -> bool {
    matches!(
        std::env::var("MACRDP_CAMERA_DUMP").as_deref(),
        Ok("1") | Ok("true")
    )
}

/// Stable UIDs of the "macrdp Camera" virtual device — primary is S' MacRDP's
/// fork-specific UUID (matching `gui/Sources/macrdpcamera/main.swift`), with
/// the legacy upstream UUID kept as fallback so previously-activated extensions
/// continue to work without requiring immediate reinstallation.
#[cfg(target_os = "macos")]
pub(super) const MACRDP_CAMERA_DEVICE_UIDS: &[&str] = &[
    "9A4E2C1D-7B3F-4E8A-9C12-5D6E7F8A9B0C",
    "6F1B2C3D-4E5A-6B7C-8D9E-A0B1C2D3E4F0",
];

/// Cap on a single incoming H.264 access unit (4 MiB) so an untrusted client
/// cannot queue multi-hundred-MiB allocations in the decode worker.
#[cfg(target_os = "macos")]
const MAX_CAMERA_SAMPLE_BYTES: usize = 4 * 1024 * 1024;

/// Maximum accepted webcam frame dimensions (4K UHD) to prevent unbounded
/// decoder / PNG-dump allocations from spoofed media types.
#[cfg(target_os = "macos")]
const MAX_CAMERA_WIDTH: u32 = 4096;
#[cfg(target_os = "macos")]
const MAX_CAMERA_HEIGHT: u32 = 2160;

#[cfg(target_os = "macos")]
enum CameraWorkerCmd {
    Reset { width: u32, height: u32 },
    Frame(Vec<u8>),
}

/// Phase-2a/2b/3b decode worker: single persistent thread per `CameraSink` that
/// owns `H264Decoder` + `CameraFeed`. Media-type renegotiations enqueue a
/// `Reset` command so the old CMIO sink is always stopped before the new one
/// starts, WITHOUT blocking the Tokio async DVC task on `thread::join()`.
#[cfg(target_os = "macos")]
struct CameraDecodeWorker {
    queue: std::sync::Arc<(std::sync::Mutex<CameraDecodeQueue>, std::sync::Condvar)>,
}

#[cfg(target_os = "macos")]
struct CameraDecodeQueue {
    cmds: std::collections::VecDeque<CameraWorkerCmd>,
    closed: bool,
}

#[cfg(target_os = "macos")]
impl CameraDecodeWorker {
    const MAX_QUEUED_FRAMES: usize = 8;

    fn spawn(width: u32, height: u32) -> Self {
        let mut cmds = std::collections::VecDeque::with_capacity(Self::MAX_QUEUED_FRAMES + 1);
        cmds.push_back(CameraWorkerCmd::Reset { width, height });
        let queue = std::sync::Arc::new((
            std::sync::Mutex::new(CameraDecodeQueue {
                cmds,
                closed: false,
            }),
            std::sync::Condvar::new(),
        ));
        let worker_queue = std::sync::Arc::clone(&queue);
        let _ = std::thread::Builder::new()
            .name("macrdp-camera-decode".into())
            .spawn(move || {
                let mut decoder: Option<decode::H264Decoder> = None;
                loop {
                    let cmd = {
                        let (lock, cv) = &*worker_queue;
                        let mut q = lock.lock().unwrap_or_else(|e| e.into_inner());
                        while q.cmds.is_empty() && !q.closed {
                            q = cv.wait(q).unwrap_or_else(|e| e.into_inner());
                        }
                        if q.closed {
                            break;
                        }
                        q.cmds.pop_front()
                    };
                    match cmd {
                        Some(CameraWorkerCmd::Reset { width, height }) => {
                            // Drop old decoder + CMIO feed BEFORE opening the new one.
                            decoder = None;
                            if width == 0
                                || height == 0
                                || width > MAX_CAMERA_WIDTH
                                || height > MAX_CAMERA_HEIGHT
                            {
                                tracing::warn!(
                                    width,
                                    height,
                                    "camera: rejecting out-of-range dimensions"
                                );
                                continue;
                            }
                            let feed = match feed::CameraFeed::new() {
                                Ok(f) => Some(f),
                                Err(e) => {
                                    tracing::info!(
                                        error = %e,
                                        "camera Phase-3b: no sink feed (extension inactive?) — decoding only"
                                    );
                                    None
                                }
                            };
                            match decode::H264Decoder::new(width, height, feed) {
                                Ok(d) => decoder = Some(d),
                                Err(e) => {
                                    tracing::warn!(
                                        error = %e,
                                        "camera: VideoToolbox decoder init failed"
                                    );
                                }
                            }
                        }
                        Some(CameraWorkerCmd::Frame(au)) => {
                            if let Some(d) = decoder.as_mut() {
                                d.decode(&au);
                            }
                        }
                        None => {}
                    }
                }
                drop(decoder);
            });
        Self { queue }
    }

    fn reset(&self, width: u32, height: u32) {
        let (lock, cv) = &*self.queue;
        let mut q = lock.lock().unwrap_or_else(|e| e.into_inner());
        if q.closed {
            return;
        }
        q.cmds.clear();
        q.cmds.push_back(CameraWorkerCmd::Reset { width, height });
        cv.notify_one();
    }

    fn enqueue(&self, data: &[u8]) {
        if data.is_empty() || data.len() > MAX_CAMERA_SAMPLE_BYTES {
            return;
        }
        let (lock, cv) = &*self.queue;
        let mut q = lock.lock().unwrap_or_else(|e| e.into_inner());
        if q.closed {
            return;
        }
        // Evict the oldest pending Frame (never a pending Reset) when full.
        let frame_count = q
            .cmds
            .iter()
            .filter(|c| matches!(c, CameraWorkerCmd::Frame(_)))
            .count();
        if frame_count >= Self::MAX_QUEUED_FRAMES {
            if let Some(pos) = q
                .cmds
                .iter()
                .position(|c| matches!(c, CameraWorkerCmd::Frame(_)))
            {
                q.cmds.remove(pos);
            }
        }
        q.cmds.push_back(CameraWorkerCmd::Frame(data.to_vec()));
        cv.notify_one();
    }
}

#[cfg(target_os = "macos")]
impl Drop for CameraDecodeWorker {
    fn drop(&mut self) {
        let (lock, cv) = &*self.queue;
        let mut q = lock.lock().unwrap_or_else(|e| e.into_inner());
        q.closed = true;
        q.cmds.clear();
        cv.notify_all();
    }
}

struct CameraSink {
    format: u8,
    width: u32,
    height: u32,
    /// Raw-stream dump (Phase 2a). `None` once the session cap is hit or on open failure.
    dump: Option<std::fs::File>,
    /// Session-wide cumulative dumped bytes (never reset across `on_media_type`).
    dumped_bytes: u64,
    dump_files_created: u32,
    frames: u64,
    dump_path: std::path::PathBuf,
    #[cfg(target_os = "macos")]
    worker: Option<CameraDecodeWorker>,
}

/// Session-wide cap on the raw-stream dump (~10 MiB ≈ 25–30 s at 1080p20) so
/// renegotiation cycling cannot bypass the cap and exhaust disk.
const DUMP_CAP_BYTES: u64 = 10 * 1024 * 1024;
const MAX_DUMP_FILES: u32 = 8;

impl CameraSink {
    fn new() -> Self {
        Self {
            format: 0,
            width: 0,
            height: 0,
            dump: None,
            dumped_bytes: 0,
            dump_files_created: 0,
            frames: 0,
            dump_path: std::path::PathBuf::new(),
            #[cfg(target_os = "macos")]
            worker: None,
        }
    }
}

impl CameraSampleSink for CameraSink {
    fn on_media_type(&mut self, format: u8, width: u32, height: u32) {
        self.dump = None;
        self.format = format;
        self.width = width;
        self.height = height;
        // Opt-in raw-stream dump (H.264 only — MJPG/raw would need a different
        // container/verification). Off unless MACRDP_CAMERA_DUMP=1.
        if format == FORMAT_H264
            && camera_dump_enabled()
            && self.dumped_bytes < DUMP_CAP_BYTES
            && self.dump_files_created < MAX_DUMP_FILES
        {
            let nanos = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0);
            let path = std::env::temp_dir().join(format!(
                "macrdp-camera-{}-{}x{}-{nanos}.h264",
                std::process::id(),
                width,
                height
            ));
            let mut opts = std::fs::OpenOptions::new();
            opts.write(true).create_new(true);
            #[cfg(unix)]
            {
                use std::os::unix::fs::OpenOptionsExt;
                opts.mode(0o600).custom_flags(libc::O_NOFOLLOW);
            }
            match opts.open(&path) {
                Ok(f) => {
                    self.dump_files_created += 1;
                    tracing::info!(
                        path = %path.display(),
                        width,
                        height,
                        "camera Phase-2a: dumping the H.264 elementary stream (play with `ffplay <path>`)"
                    );
                    self.dump_path = path;
                    self.dump = Some(f);
                }
                Err(e) => tracing::warn!(error = %e, "camera: could not open the H.264 dump file"),
            }
        } else if camera_dump_enabled() && format != FORMAT_H264 {
            tracing::info!(
                format = format_args!("0x{format:02x}"),
                "camera: non-H.264 format — raw-stream dump skipped"
            );
        }
        // Phase 2b/3b (macOS): stand up or reset the persistent decode worker
        // without blocking Tokio on `thread::join()`.
        #[cfg(target_os = "macos")]
        if format == FORMAT_H264 {
            if let Some(w) = self.worker.as_ref() {
                w.reset(width, height);
            } else {
                self.worker = Some(CameraDecodeWorker::spawn(width, height));
            }
        } else {
            self.worker = None;
        }
    }

    fn on_sample(&mut self, data: &[u8]) {
        self.frames += 1;
        // Phase 2a: append the Annex-B access unit to the dump (until session cap).
        if let Some(f) = self.dump.as_mut() {
            use std::io::Write;
            if self.dumped_bytes < DUMP_CAP_BYTES {
                let remaining = (DUMP_CAP_BYTES - self.dumped_bytes) as usize;
                let slice = &data[..data.len().min(remaining)];
                if let Err(e) = f.write_all(slice) {
                    tracing::warn!(error = %e, "camera: H.264 dump write failed — stopping dump");
                    self.dump = None;
                } else {
                    self.dumped_bytes = self.dumped_bytes.saturating_add(slice.len() as u64);
                    if self.dumped_bytes >= DUMP_CAP_BYTES {
                        tracing::info!(
                            path = %self.dump_path.display(),
                            frames = self.frames,
                            bytes = self.dumped_bytes,
                            "camera Phase-2a: H.264 dump reached its session cap — play it to confirm a live image"
                        );
                        let _ = f.flush();
                        self.dump = None;
                    }
                }
            }
        }
        // Phase 2b (macOS): hand the access unit to the dedicated decode worker
        // so synchronous VideoToolbox decode never stalls the RDP event loop.
        #[cfg(target_os = "macos")]
        if let Some(w) = self.worker.as_ref() {
            w.enqueue(data);
        }
    }
}

/// The macrdp-side MS-RDPECAM factory (Phase 1). Holds the connection's
/// server-event sender so each built enumerator processor can request per-device
/// channel opens.
pub struct MacCamera {
    sender: Option<mpsc::UnboundedSender<ServerEvent>>,
}

impl MacCamera {
    pub fn new() -> Self {
        Self { sender: None }
    }
}

impl Default for MacCamera {
    fn default() -> Self {
        Self::new()
    }
}

impl ServerEventSender for MacCamera {
    fn set_sender(&mut self, sender: mpsc::UnboundedSender<ServerEvent>) {
        self.sender = Some(sender);
    }
}

impl RdCameraServerFactory for MacCamera {
    fn build_processor(&self) -> RdCameraServer {
        RdCameraServer::with_sender(self.sender.clone())
    }

    fn build_sample_sink(&self) -> Option<Box<dyn CameraSampleSink>> {
        Some(Box::new(CameraSink::new()))
    }
}

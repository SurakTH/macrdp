//! VideoToolbox H.264 encoder, fed from `BitmapUpdate`s and producing
//! compressed H.264 sample buffers for the EGFX (AVC420) path.
//!
//! Scoped to "Phase 2 Step 1" of the H.264 plan: get a working
//! `VTCompressionSession`, push BGRA frames in, collect compressed bytes
//! out via the output callback. Wiring the output into
//! `Avc420BitmapStream` and the `GfxServerFactory` bridge is the next
//! step and lives in `src/h264.rs`.
//!
//! Conventions follow `src/auth.rs::pam_impl`: direct `extern "C"`,
//! no wrapper crate — the call surface here is small. macOS-only.
//!
//! Bitstream format note. VideoToolbox emits *AVCC*-style sample data:
//! NAL units prefixed with a 4-byte big-endian length, and SPS+PPS
//! carried out-of-band in the `CMFormatDescription`. MS-RDPRFX-AVC420
//! wants *Annex-B*: NAL units prefixed with `00 00 00 01` start codes,
//! with SPS/PPS prepended to each keyframe. The conversion is straight-
//! forward (rewrite length prefixes → start codes, prepend
//! parameter-set NALs to keyframes) but lives outside this module —
//! this file's job is purely to surface the encoded NALs.

#![cfg(target_os = "macos")]

use std::ffi::c_void;
use std::sync::mpsc;

use crate::avc444::split_yuv444_to_yuv420_v1_chroma;
use anyhow::{anyhow, bail, Result};

/// One H.264 sample as emitted by VideoToolbox. The payload is AVCC-
/// formatted (length-prefixed NAL units, no start codes). When this is
/// a keyframe (`is_keyframe = true`), `parameter_sets` carries the
/// SPS/PPS NALs that the client needs to decode it — these come out of
/// the `CMFormatDescription` and are required only on keyframes for
/// Annex-B conversion downstream.
#[derive(Debug, Clone)]
pub struct EncodedFrame {
    pub data: Vec<u8>,
    pub is_keyframe: bool,
    #[allow(dead_code)]
    pub pts: i64,
    /// SPS / PPS NAL units (raw, no length prefix and no start code).
    /// Populated only on keyframes — empty on non-keyframes.
    pub parameter_sets: Vec<Vec<u8>>,
}

/// Every accepted picture produces an outcome, including encoder drops.
#[derive(Debug)]
pub enum EncodeOutput {
    Picture(EncodedFrame),
    Dropped { pts: i64 },
}

impl EncodeOutput {
    pub fn pts(&self) -> i64 {
        match self {
            Self::Picture(frame) => frame.pts,
            Self::Dropped { pts } => *pts,
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum PictureCodec {
    Avc420,
    Avc444,
    Hevc420,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum EncoderProfile {
    AvcBaseline,
    AvcMain,
    HevcMain,
}

struct OutputContext {
    tx: mpsc::Sender<EncodeOutput>,
    codec: PictureCodec,
    pending: std::sync::Mutex<std::collections::HashMap<i64, Option<std::time::Instant>>>,
}

impl OutputContext {
    fn begin(&self, pts: i64) {
        self.pending
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(
                pts,
                crate::stats::global().map(|_| std::time::Instant::now()),
            );
    }

    fn cancel(&self, pts: i64) {
        self.pending
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&pts);
    }

    fn complete(&self, output: EncodeOutput) {
        // VT can report a synchronous drop as well as call the callback.
        // Deliver exactly one outcome, whichever arrives first.
        let started = self
            .pending
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&output.pts());
        if let Some(started) = started {
            if let Some(stats) = crate::stats::global() {
                use std::sync::atomic::Ordering::Relaxed;
                match &output {
                    EncodeOutput::Picture(_) => {
                        stats.encoded_pictures.fetch_add(1, Relaxed);
                        if let Some(started) = started {
                            stats.record_encode(started.elapsed());
                        }
                    }
                    EncodeOutput::Dropped { .. } => {
                        stats.encode_output_errors.fetch_add(1, Relaxed);
                    }
                }
            }
            let _ = self.tx.send(output);
        }
    }
}

pub struct Encoder {
    inner: ffi::SessionGuard,
    /// VideoToolbox output channel. `Option` because the push pipeline
    /// (`h264.rs`) takes the receiver out via `take_receiver` and runs it on a
    /// dedicated ship thread; once taken, `drain`/`flush` are no-ops here. Tests
    /// keep it and use `flush`.
    rx: Option<mpsc::Receiver<EncodeOutput>>,
    /// Heap-allocated sender pointed at by VT's `outputCallbackRefCon`.
    /// Owned here so it outlives the session; freed when the session is
    /// invalidated in `Drop`.
    _tx_ctx: Box<OutputContext>,
    width: u16,
    height: u16,
    next_pts: i64,
    /// Frame duration as a `CMTime` ratio (numerator, denominator).
    /// VT uses this for rate control even when we drive PTS manually.
    fps: u32,
    /// When true (the default), convert BGRA → full-range (0-255) NV12 ourselves
    /// and feed VT a `420f` buffer, so the encoded stream is full-range. mstsc
    /// reads AVC420 luma as full-range regardless of the VUI flag, so
    /// video-range output (VT's default from a BGRA source) shows raised/washed
    /// blacks there. FreeRDP honors the range flag so it stays correct either
    /// way. Opt back out to video-range with `MACRDP_H264_FULL_RANGE=0`.
    full_range: bool,
    /// Periodic keyframe interval shared by the BGRA and NV12 input paths.
    keyframe_interval: u32,
    /// Frames encoded since the last keyframe, counting that keyframe.
    frames_since_keyframe: u32,
}

/// The `MaxKeyFrameInterval` handed to VideoToolbox at session creation: high
/// enough never to fire, so [`Encoder`] alone schedules the
/// periodic keyframes. VideoToolbox fixes the interval when the session is
/// created and silently ignores later changes: measured 2026-11-13, a session
/// made with a 6-frame interval still emitted a keyframe every 6 frames after
/// `MaxKeyFrameInterval` was set to 36000 (the set returned success). That made
/// the adaptive controller's keyframe backoff a no-op, so the periodic IDR kept
/// landing on a congested link. ~24 h at 60 fps; a backstop, not a schedule.
const VT_KEYFRAME_BACKSTOP: u32 = 5_000_000;

/// Whether the periodic keyframe is due: `frames_since_keyframe` counts the
/// last keyframe, so with an interval of N the keyframes land on frames
/// 0, N, 2N, … Pure; unit-tested.
fn keyframe_due(frames_since_keyframe: u32, interval: u32) -> bool {
    frames_since_keyframe >= interval.max(1)
}

/// One VideoToolbox H.264 session plus reusable conversion storage for an RDP
/// AVC444 v1 frame. AVC444 carries a normal 4:2:0 main view and a second 4:2:0
/// auxiliary view containing the chroma samples that the main view cannot
/// represent. MS-RDPEGFX requires both views to be encoded by the *same* H.264
/// encoder and decoded as one stream; using independent sessions corrupts the
/// reference chain as soon as inter frames begin.
pub struct Avc444Encoder {
    encoder: Encoder,
    scratch: Avc444Scratch,
    visible_width: u16,
    visible_height: u16,
    /// Stability-first mode: make both pictures in every logical frame IDRs.
    /// This removes all temporal references from AVC444 while retaining the
    /// protocol-required single encoder/decoder stream. It costs bandwidth and
    /// frame rate, but is the safest path for strict Microsoft decoders.
    all_intra: bool,
    /// Main uses an even PTS and its matching auxiliary view the following odd
    /// PTS. The single-session output path uses this invariant to pair views.
    next_pair_pts: i64,
}

struct Avc444Scratch {
    encoded_width: usize,
    encoded_height: usize,
    y444: Vec<u8>,
    u444: Vec<u8>,
    v444: Vec<u8>,
    main_u: Vec<u8>,
    main_v: Vec<u8>,
    aux_y: Vec<u8>,
    aux_u: Vec<u8>,
    aux_v: Vec<u8>,
}

impl Avc444Scratch {
    fn new(width: u16, height: u16) -> Result<Self> {
        let encoded_width = align_16(usize::from(width));
        let encoded_height = align_16(usize::from(height));
        let full = encoded_width
            .checked_mul(encoded_height)
            .ok_or_else(|| anyhow!("AVC444 dimensions overflow"))?;
        let chroma = full / 4;
        Ok(Self {
            encoded_width,
            encoded_height,
            y444: vec![0; full],
            u444: vec![128; full],
            v444: vec![128; full],
            main_u: vec![128; chroma],
            main_v: vec![128; chroma],
            aux_y: vec![128; full],
            aux_u: vec![128; chroma],
            aux_v: vec![128; chroma],
        })
    }

    fn prepare(&mut self, bgra: &[u8], stride: usize, width: usize, height: usize) -> Result<()> {
        // Padding margins outside the visible rectangle were initialized to
        // neutral full-range black (Y=0, U/V=128) in `Self::new` and are never
        // overwritten by the visible conversion below, avoiding ~37 MB/frame of
        // redundant full-plane fills. `aux_y`/`aux_u`/`aux_v` are completely
        // overwritten by `split_yuv444_to_yuv420_v1_chroma` for the 16-aligned
        // encoded dimensions.
        if ffi::bgra_to_yuv444_planar_vimage(
            bgra,
            stride,
            width,
            height,
            &mut self.y444,
            self.encoded_width,
            &mut self.u444,
            self.encoded_width,
            &mut self.v444,
            self.encoded_width,
        )
        .is_err()
        {
            ffi::bgra_to_yuv444_planar_scalar(
                bgra,
                stride,
                width,
                height,
                &mut self.y444,
                self.encoded_width,
                &mut self.u444,
                self.encoded_width,
                &mut self.v444,
                self.encoded_width,
            );
        }

        let half_width = self.encoded_width / 2;
        split_yuv444_to_yuv420_v1_chroma(
            &self.u444,
            &self.v444,
            self.encoded_width,
            self.encoded_width,
            &mut self.main_u,
            &mut self.main_v,
            half_width,
            half_width,
            &mut self.aux_y,
            &mut self.aux_u,
            &mut self.aux_v,
            self.encoded_width,
            half_width,
            half_width,
            self.encoded_width,
            self.encoded_height,
        );
        Ok(())
    }
}

fn align_16(value: usize) -> usize {
    value.saturating_add(15) & !15
}

impl Encoder {
    /// Create a new H.264 encoder. `bitrate_bps` is the target average
    /// bitrate; `fps` sets the frame-duration hint used by VT's rate
    /// controller. The first encoded frame will always be a keyframe.
    #[cfg(test)]
    pub fn new(
        width: u16,
        height: u16,
        fps: u32,
        bitrate_bps: u32,
        keyframe_secs: f32,
    ) -> Result<Self> {
        Self::new_with_codec(
            width,
            height,
            fps,
            bitrate_bps,
            keyframe_secs,
            PictureCodec::Avc420,
        )
    }

    pub(crate) fn new_with_codec(
        width: u16,
        height: u16,
        fps: u32,
        bitrate_bps: u32,
        keyframe_secs: f32,
        codec: PictureCodec,
    ) -> Result<Self> {
        let profile = match codec {
            PictureCodec::Hevc420 => EncoderProfile::HevcMain,
            PictureCodec::Avc420
                if std::env::var("MACRDP_H264_MAIN_PROFILE").as_deref() == Ok("1") =>
            {
                EncoderProfile::AvcMain
            }
            _ => EncoderProfile::AvcBaseline,
        };
        Self::new_with_profile(
            width,
            height,
            fps,
            bitrate_bps,
            keyframe_secs,
            codec,
            profile,
        )
    }

    fn new_with_profile(
        width: u16,
        height: u16,
        fps: u32,
        bitrate_bps: u32,
        keyframe_secs: f32,
        codec: PictureCodec,
        profile: EncoderProfile,
    ) -> Result<Self> {
        let (tx, rx) = mpsc::channel::<EncodeOutput>();
        // Keep the callback context alive until the compression session is invalidated.
        let tx_box = Box::new(OutputContext {
            tx,
            codec,
            pending: Default::default(),
        });
        let tx_ptr = Box::as_ref(&tx_box) as *const OutputContext as *mut c_void;

        // Default to full-range NV12 — verified to fix mstsc's washed/lighter
        // image while keeping FreeRDP correct. Opt back out to video-range (let
        // VT convert from BGRA) with MACRDP_H264_FULL_RANGE=0 for debugging.
        let full_range = codec != PictureCodec::Avc420
            || !matches!(
                std::env::var("MACRDP_H264_FULL_RANGE").as_deref(),
                Ok("0") | Ok("false") | Ok("FALSE")
            );
        // Keyframe interval is a frame count; derive it from the requested
        // seconds and the frame rate. At least 1 (every frame an IDR).
        let keyframe_frames = (f64::from(fps) * f64::from(keyframe_secs)).round().max(1.0) as u32;
        let create_session = |profile| {
            ffi::create_session(
                (width, height),
                fps,
                bitrate_bps,
                VT_KEYFRAME_BACKSTOP,
                tx_ptr,
                full_range,
                profile,
            )
        };
        let session = match create_session(profile) {
            Ok(session) => {
                if profile == EncoderProfile::AvcMain {
                    tracing::info!("H.264 AVC420 Main Profile encoder initialized");
                }
                session
            }
            Err(error) if profile == EncoderProfile::AvcMain => {
                tracing::warn!(%error, "H.264 Main Profile unavailable in VideoToolbox; using Baseline");
                create_session(EncoderProfile::AvcBaseline)?
            }
            Err(error) => return Err(error),
        };
        Ok(Self {
            inner: session,
            rx: Some(rx),
            _tx_ctx: tx_box,
            width,
            height,
            next_pts: 0,
            fps,
            full_range,
            keyframe_interval: keyframe_frames,
            // Due at once: the first frame is a keyframe either way.
            frames_since_keyframe: keyframe_frames,
        })
    }

    /// Take the VideoToolbox output receiver, to run it on a dedicated ship
    /// thread (the push pipeline). After this, `drain`/`flush` on this encoder
    /// return nothing; the encoder is submit-only. Returns `None` if already
    /// taken.
    pub fn take_receiver(&mut self) -> Option<mpsc::Receiver<EncodeOutput>> {
        self.rx.take()
    }

    /// Live-update the target average bitrate (bps) on the running session, for
    /// congestion-responsive rate control (`h264.rs`'s adaptive-bitrate
    /// controller). No encoder rebuild, so the H.264 reference chain is preserved.
    pub fn set_bitrate(&self, bitrate_bps: u32) -> Result<()> {
        // SAFETY: `self.inner.session` is valid for the lifetime of the Encoder.
        unsafe { ffi::set_average_bitrate(self.inner.session, bitrate_bps) }
    }

    /// Change the periodic keyframe (IDR) interval (in frames), for
    /// congestion-responsive IDR backoff (`h264.rs`): stretch it under congestion
    /// to suppress the periodic IDR, restore it on recovery. Takes effect on the
    /// next frame, because this encoder schedules the keyframes itself (see
    /// [`VT_KEYFRAME_BACKSTOP`] for why VideoToolbox can't). Shrinking it below the
    /// frames already encoded since the last keyframe makes the next frame one.
    pub fn set_keyframe_interval(&mut self, keyframe_frames: u32) {
        self.keyframe_interval = keyframe_frames.max(1);
    }

    fn should_force_keyframe(&self, requested: bool) -> bool {
        requested || keyframe_due(self.frames_since_keyframe, self.keyframe_interval)
    }

    fn record_submission(&mut self, keyframe: bool) {
        self.next_pts = self.next_pts.wrapping_add(1);
        self.frames_since_keyframe = if keyframe {
            1
        } else {
            self.frames_since_keyframe.saturating_add(1)
        };
    }

    /// Submit a BGRA frame for encoding. `stride` is in bytes per row
    /// of the source buffer — VideoToolbox is told the source pixel
    /// format is `kCVPixelFormatType_32BGRA`, so each pixel is 4 bytes
    /// in B, G, R, A order, matching what `capture.rs` produces.
    ///
    /// `force_keyframe` requests an IDR via VT's frame-property dict.
    /// Use it after dropping frames (e.g. recovering from EGFX
    /// backpressure) so the next encoded output restarts the H.264
    /// reference chain cleanly — otherwise P-frames after a drop refer
    /// to data the client never received and a region of the surface
    /// freezes.
    ///
    /// Returns immediately; encoded output arrives asynchronously via
    /// `drain()`. VT calls our output callback on its own thread, so
    /// the channel decouples producer and consumer cleanly.
    pub fn encode_bgra(&mut self, bgra: &[u8], stride: usize, force_keyframe: bool) -> Result<()> {
        let row_bytes = usize::from(self.width)
            .checked_mul(4)
            .ok_or_else(|| anyhow!("width*4 overflows usize"))?;
        if stride < row_bytes {
            bail!("BGRA stride too small: have {stride}, need {row_bytes}");
        }
        let expected = stride
            .checked_mul(self.height.into())
            .ok_or_else(|| anyhow!("stride*height overflows usize"))?;
        if bgra.len() < expected {
            bail!(
                "BGRA buffer too small: have {}, need {} (stride {} * height {})",
                bgra.len(),
                expected,
                stride,
                self.height
            );
        }
        let force_keyframe = self.should_force_keyframe(force_keyframe);
        ffi::encode_frame(
            &self.inner,
            bgra,
            self.width,
            self.height,
            stride,
            self.next_pts,
            self.fps,
            force_keyframe,
            self.full_range,
        )?;
        self.record_submission(force_keyframe);
        Ok(())
    }

    /// Submit a capture-owned full-range NV12 (`420f`) pixel buffer for
    /// encoding — the zero-conversion path, where ScreenCaptureKit did the
    /// BGRA→Y'CbCr conversion on the GPU. VT retains the buffer until the
    /// encode completes, so the caller can drop its reference right after.
    /// The buffer must match the encoder's size and be `420f`; anything else
    /// is refused rather than encoded wrong.
    pub fn encode_pixel_buffer(
        &mut self,
        pixel_buffer: &screencapturekit::cv::CVPixelBuffer,
        force_keyframe: bool,
    ) -> Result<()> {
        let pixel_buffer = pixel_buffer.as_ptr() as *const c_void;
        // SAFETY: `pixel_buffer` comes from a live, retained `CVPixelBuffer`
        // borrowed for the whole call.
        let (w, h, fmt) = unsafe {
            (
                ffi::CVPixelBufferGetWidth(pixel_buffer),
                ffi::CVPixelBufferGetHeight(pixel_buffer),
                ffi::CVPixelBufferGetPixelFormatType(pixel_buffer),
            )
        };
        if w != usize::from(self.width) || h != usize::from(self.height) {
            bail!(
                "NV12 pixel buffer is {w}x{h}, encoder is {}x{}",
                self.width,
                self.height
            );
        }
        if fmt != ffi::K_CV_PIXEL_FORMAT_TYPE_420F {
            bail!("pixel buffer format {fmt:#010x} is not full-range NV12 ('420f')");
        }
        let force_keyframe = self.should_force_keyframe(force_keyframe);
        ffi::submit_to_vt(
            &self.inner,
            pixel_buffer,
            self.next_pts,
            self.fps,
            force_keyframe,
        )?;
        self.record_submission(force_keyframe);
        Ok(())
    }

    /// Submit planar YUV420 with an explicit PTS. AVC444 uses this to label
    /// main/auxiliary views as adjacent even/odd frames in one H.264 stream.
    fn encode_yuv420_at_pts(
        &self,
        y: &[u8],
        u: &[u8],
        v: &[u8],
        pts: i64,
        force_keyframe: bool,
    ) -> Result<()> {
        let width = usize::from(self.width);
        let height = usize::from(self.height);
        let y_len = width
            .checked_mul(height)
            .ok_or_else(|| anyhow!("YUV420 dimensions overflow"))?;
        let chroma_len = y_len / 4;
        if y.len() < y_len || u.len() < chroma_len || v.len() < chroma_len {
            bail!(
                "YUV420 buffer too small: Y/U/V={}/{}/{}, need {}/{}/{}",
                y.len(),
                u.len(),
                v.len(),
                y_len,
                chroma_len,
                chroma_len
            );
        }
        ffi::encode_yuv420_frame(
            &self.inner,
            y,
            u,
            v,
            self.width,
            self.height,
            pts,
            self.fps,
            force_keyframe,
        )
    }

    /// Pull every encoded frame the callback has produced so far.
    /// Non-blocking; returns an empty vec if nothing is ready (or the receiver
    /// has been taken for the push pipeline).
    pub fn drain(&mut self) -> Vec<EncodedFrame> {
        let mut out = Vec::new();
        if let Some(rx) = self.rx.as_ref() {
            while let Ok(output) = rx.try_recv() {
                if let EncodeOutput::Picture(frame) = output {
                    out.push(frame);
                }
            }
        }
        out
    }

    /// Block until every frame submitted so far has been encoded and
    /// delivered to the output callback. The live pipeline uses the
    /// non-blocking `drain()`; `flush` is kept for shutdown / deterministic
    /// tests (and exercised by the encoder round-trip test).
    #[allow(dead_code)]
    pub fn flush(&mut self) -> Result<Vec<EncodedFrame>> {
        ffi::complete_frames(&self.inner)?;
        Ok(self.drain())
    }
}

impl Avc444Encoder {
    /// Create a dual-view AVC444 encoder. `bitrate_bps` is the combined wire
    /// target for the one continuous H.264 stream.
    pub fn new(
        width: u16,
        height: u16,
        fps: u32,
        bitrate_bps: u32,
        keyframe_secs: f32,
    ) -> Result<Self> {
        let scratch = Avc444Scratch::new(width, height)?;
        let encoded_width = u16::try_from(scratch.encoded_width)
            .map_err(|_| anyhow!("AVC444 padded width exceeds u16"))?;
        let encoded_height = u16::try_from(scratch.encoded_height)
            .map_err(|_| anyhow!("AVC444 padded height exceeds u16"))?;
        // Each logical desktop frame becomes two consecutive H.264 pictures.
        // Double the session rate so PTS duration and VT's rate-control model
        // still represent the requested logical frame rate.
        let stream_fps = fps
            .checked_mul(2)
            .ok_or_else(|| anyhow!("AVC444 frame rate overflow"))?;
        // AVC444 is defined in YUV, so it always uses full-range NV12 input;
        // the AVC420-only debug override must not change its buffer contract.
        let encoder = Encoder::new_with_codec(
            encoded_width,
            encoded_height,
            stream_fps,
            bitrate_bps,
            keyframe_secs,
            PictureCodec::Avc444,
        )?;
        let all_intra_env = std::env::var("MACRDP_AVC444_ALL_INTRA").ok();
        let all_intra = avc444_all_intra_setting(all_intra_env.as_deref());
        Ok(Self {
            encoder,
            scratch,
            visible_width: width,
            visible_height: height,
            all_intra,
            next_pair_pts: 0,
        })
    }

    pub fn all_intra(&self) -> bool {
        self.all_intra
    }

    pub fn take_receiver(&mut self) -> Option<mpsc::Receiver<EncodeOutput>> {
        self.encoder.take_receiver()
    }

    pub fn set_bitrate(&self, bitrate_bps: u32) -> Result<()> {
        self.encoder.set_bitrate(bitrate_bps)
    }

    pub fn set_keyframe_interval(&mut self, keyframe_frames: u32) {
        self.encoder
            .set_keyframe_interval(keyframe_frames.saturating_mul(2));
    }

    pub fn encode_bgra(&mut self, bgra: &[u8], stride: usize, force_keyframe: bool) -> Result<()> {
        let width = usize::from(self.visible_width);
        let height = usize::from(self.visible_height);
        let row_bytes = width
            .checked_mul(4)
            .ok_or_else(|| anyhow!("width*4 overflows usize"))?;
        if stride < row_bytes {
            bail!("BGRA stride too small for AVC444: have {stride}, need {row_bytes}");
        }
        let expected = stride
            .checked_mul(height)
            .ok_or_else(|| anyhow!("stride*height overflows usize"))?;
        if bgra.len() < expected {
            bail!(
                "BGRA buffer too small for AVC444: have {}, need {expected}",
                bgra.len()
            );
        }

        self.scratch.prepare(bgra, stride, width, height)?;
        let (main_pts, auxiliary_pts, next_pair_pts) = avc444_pair_pts(self.next_pair_pts);
        self.next_pair_pts = next_pair_pts;
        let force_keyframe = self.encoder.should_force_keyframe(force_keyframe);
        let (main_keyframe, auxiliary_keyframe) =
            avc444_pair_keyframes(force_keyframe, self.all_intra);
        self.encoder.encode_yuv420_at_pts(
            &self.scratch.y444,
            &self.scratch.main_u,
            &self.scratch.main_v,
            main_pts,
            main_keyframe,
        )?;
        self.encoder.record_submission(main_keyframe);
        let auxiliary_result = self.encoder.encode_yuv420_at_pts(
            &self.scratch.aux_y,
            &self.scratch.aux_u,
            &self.scratch.aux_v,
            auxiliary_pts,
            auxiliary_keyframe,
        );
        self.encoder.record_submission(auxiliary_keyframe);
        if let Err(error) = auxiliary_result {
            // Main was accepted. Retire this logical submission when the ship
            // loop receives the missing auxiliary outcome.
            tracing::warn!(?error, "AVC444 auxiliary submit failed");
            self.encoder._tx_ctx.begin(auxiliary_pts);
            self.encoder
                ._tx_ctx
                .complete(EncodeOutput::Dropped { pts: auxiliary_pts });
        }
        Ok(())
    }
}

fn avc444_pair_pts(next_pair_pts: i64) -> (i64, i64, i64) {
    (
        next_pair_pts,
        next_pair_pts.wrapping_add(1),
        next_pair_pts.wrapping_add(2),
    )
}

fn avc444_pair_keyframes(force_keyframe: bool, all_intra: bool) -> (bool, bool) {
    let force_pair = force_keyframe || all_intra;
    (force_pair, force_pair)
}

fn avc444_all_intra_setting(value: Option<&str>) -> bool {
    !matches!(value, Some("0" | "false" | "FALSE" | "no" | "NO"))
}

// VT's compression session is thread-safe according to Apple's docs
// (frames can be submitted from any thread). The Receiver is !Sync but
// that's fine — we only call `drain()` from the owning thread.
unsafe impl Send for Encoder {}

/// Convert a locked full-range BT.709 NV12 (`420f`) frame to tightly packed
/// BGRA (`width * 4` bytes per row) in `out`, resizing it as needed. Used by
/// the NV12 capture mode for frames that still ship as legacy bitmaps.
#[allow(clippy::too_many_arguments)]
pub fn nv12_full_range_to_bgra(
    y_plane: &[u8],
    y_stride: usize,
    cbcr_plane: &[u8],
    cbcr_stride: usize,
    width: usize,
    height: usize,
    out: &mut Vec<u8>,
) -> Result<()> {
    let dst_stride = width
        .checked_mul(4)
        .ok_or_else(|| anyhow!("NV12->BGRA width*4 overflows usize"))?;
    let total = dst_stride
        .checked_mul(height)
        .ok_or_else(|| anyhow!("NV12->BGRA buffer size overflows usize"))?;
    out.resize(total, 0);
    if ffi::nv12_full_range_to_bgra_vimage(
        y_plane,
        y_stride,
        cbcr_plane,
        cbcr_stride,
        width,
        height,
        out,
        dst_stride,
    )
    .is_err()
    {
        ffi::nv12_full_range_to_bgra_scalar(
            y_plane,
            y_stride,
            cbcr_plane,
            cbcr_stride,
            width,
            height,
            out,
            dst_stride,
        )?;
    }
    Ok(())
}

mod ffi {
    use super::{EncodeOutput, EncodedFrame, EncoderProfile, OutputContext, PictureCodec};
    use anyhow::{anyhow, bail, Result};
    use std::ffi::c_void;
    use std::ptr;

    pub(super) type OSStatus = i32;
    pub(super) type Boolean = u8;
    pub(super) type CFTypeRef = *const c_void;
    pub(super) type CFAllocatorRef = CFTypeRef;
    pub(super) type CFStringRef = CFTypeRef;
    pub(super) type CFNumberRef = CFTypeRef;
    pub(super) type CFBooleanRef = CFTypeRef;
    pub(super) type CFDictionaryRef = CFTypeRef;
    pub(super) type CFArrayRef = CFTypeRef;
    pub(super) type CVPixelBufferRef = CFTypeRef;
    type CVPixelBufferPoolRef = CFTypeRef;
    pub(super) type CVImageBufferRef = CFTypeRef;
    pub(super) type CMSampleBufferRef = CFTypeRef;
    pub(super) type CMBlockBufferRef = CFTypeRef;
    pub(super) type CMFormatDescriptionRef = CFTypeRef;
    pub(super) type VTCompressionSessionRef = CFTypeRef;
    pub(super) type VTEncodeInfoFlags = u32;
    pub(super) type OSType = u32;

    // Four-char codes are big-endian-packed on macOS.
    // 'B' 'G' 'R' 'A' = 0x42 0x47 0x52 0x41
    pub(super) const K_CV_PIXEL_FORMAT_TYPE_32_BGRA: OSType = 0x4247_5241; // 'BGRA'
                                                                           // '4' '2' '0' 'f' — bi-planar (NV12) Y'CbCr 4:2:0, FULL range (luma 0-255).
                                                                           // Used when the full-range path is enabled so mstsc — which reads AVC420
                                                                           // luma as full-range and washes video-range content lighter — gets data
                                                                           // whose range matches its assumption.
    pub(super) const K_CV_PIXEL_FORMAT_TYPE_420F: OSType = 0x3432_3066; // '420f'
                                                                        // 'a' 'v' 'c' '1' = 0x61 0x76 0x63 0x31
    pub(super) const K_CM_VIDEO_CODEC_TYPE_H264: OSType = 0x6176_6331; // 'avc1'

    #[repr(C)]
    #[derive(Copy, Clone, Debug)]
    pub(super) struct CMTime {
        pub value: i64,
        pub timescale: i32,
        pub flags: u32,
        pub epoch: i64,
    }
    pub(super) const K_CM_TIME_FLAGS_VALID: u32 = 1;

    pub(super) const KCF_NUMBER_INT32_TYPE: i32 = 3;

    /// Opaque stand-in for `CFDictionaryKeyCallBacks` /
    /// `CFDictionaryValueCallBacks`. We never read these structs — we
    /// only take the address of the linker-resolved `kCFType*` globals
    /// and pass it to `CFDictionaryCreate`. Size is padded large enough
    /// to outlive any future struct changes; reads would be UB but we
    /// don't do any.
    #[repr(C)]
    pub(super) struct CFCallbacksOpaque {
        _padding: [u8; 64],
    }

    /// Output callback type per `<VideoToolbox/VTCompressionSession.h>`:
    /// `void (*VTCompressionOutputCallback)(void *outputCallbackRefCon,
    ///   void *sourceFrameRefCon, OSStatus status, VTEncodeInfoFlags,
    ///   CMSampleBufferRef sampleBuffer);`
    pub(super) type VTCompressionOutputCallback = unsafe extern "C" fn(
        output_callback_ref_con: *mut c_void,
        source_frame_ref_con: *mut c_void,
        status: OSStatus,
        info_flags: VTEncodeInfoFlags,
        sample_buffer: CMSampleBufferRef,
    );

    // Each framework needs its own `#[link]`; clippy's duplicated_attributes
    // lint objects to the repeated `kind = "framework"`, which is unavoidable.
    #[allow(clippy::duplicated_attributes)]
    #[link(name = "CoreFoundation", kind = "framework")]
    #[link(name = "CoreVideo", kind = "framework")]
    #[link(name = "CoreMedia", kind = "framework")]
    #[link(name = "VideoToolbox", kind = "framework")]
    extern "C" {
        // CoreFoundation memory mgmt.
        pub(super) fn CFRelease(cf: CFTypeRef);
        pub(super) fn CFNumberCreate(
            allocator: CFAllocatorRef,
            the_type: i32,
            value_ptr: *const c_void,
        ) -> CFNumberRef;

        // Constant string handles for VT property keys + profile levels.
        // These are global symbols, dereferenced for the actual CFStringRef.
        pub(super) static kVTCompressionPropertyKey_RealTime: CFStringRef;
        pub(super) static kVTCompressionPropertyKey_ExpectedFrameRate: CFStringRef;
        pub(super) static kVTCompressionPropertyKey_AverageBitRate: CFStringRef;
        pub(super) static kVTCompressionPropertyKey_MaxKeyFrameInterval: CFStringRef;
        pub(super) static kVTCompressionPropertyKey_ProfileLevel: CFStringRef;
        pub(super) static kVTCompressionPropertyKey_AllowFrameReordering: CFStringRef;
        pub(super) static kVTCompressionPropertyKey_MaxFrameDelayCount: CFStringRef;
        static kVTProfileLevel_HEVC_Main_AutoLevel: CFStringRef;
        static kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality: CFStringRef;
        static kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: CFStringRef;
        static kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder: CFStringRef;
        pub(super) static kVTProfileLevel_H264_Baseline_AutoLevel: CFStringRef;
        static kVTProfileLevel_H264_Main_AutoLevel: CFStringRef;
        pub(super) static kVTEncodeFrameOptionKey_ForceKeyFrame: CFStringRef;
        // Color-space signaling so the encoded SPS VUI describes its color
        // space explicitly instead of leaving the decoder to guess (which is
        // why mstsc washed the image lighter while FreeRDP guessed right).
        pub(super) static kVTCompressionPropertyKey_ColorPrimaries: CFStringRef;
        pub(super) static kVTCompressionPropertyKey_TransferFunction: CFStringRef;
        pub(super) static kVTCompressionPropertyKey_YCbCrMatrix: CFStringRef;
        // BT.709 — the HD convention RDP H.264 clients expect. Symbols live in
        // CoreVideo (already linked below).
        pub(super) static kCVImageBufferColorPrimaries_ITU_R_709_2: CFStringRef;
        pub(super) static kCVImageBufferTransferFunction_ITU_R_709_2: CFStringRef;
        pub(super) static kCVImageBufferYCbCrMatrix_ITU_R_709_2: CFStringRef;
        pub(super) static kCFBooleanTrue: CFBooleanRef;
        pub(super) static kCFBooleanFalse: CFBooleanRef;

        // CFDictionary creation for VT frame-properties payloads.
        // `CFDictionaryKeyCallBacks` / `CFDictionaryValueCallBacks` are
        // opaque structs here — we never read their contents, only take
        // the address of the global "CF type" instances and hand it to
        // CFDictionaryCreate. The byte sizes don't matter for that.
        pub(super) static kCFTypeDictionaryKeyCallBacks: CFCallbacksOpaque;
        pub(super) static kCFTypeDictionaryValueCallBacks: CFCallbacksOpaque;
        pub(super) fn CFDictionaryCreate(
            allocator: CFAllocatorRef,
            keys: *const *const c_void,
            values: *const *const c_void,
            num_values: isize,
            key_callbacks: *const c_void,
            value_callbacks: *const c_void,
        ) -> CFDictionaryRef;

        // CVPixelBuffer.
        pub(super) static kCVPixelBufferWidthKey: CFStringRef;
        pub(super) static kCVPixelBufferHeightKey: CFStringRef;
        pub(super) static kCVPixelBufferPixelFormatTypeKey: CFStringRef;

        pub(super) fn CVPixelBufferPoolCreatePixelBuffer(
            allocator: CFAllocatorRef,
            pixel_buffer_pool: CVPixelBufferPoolRef,
            pixel_buffer_out: *mut CVPixelBufferRef,
        ) -> i32;
        pub(super) fn VTCompressionSessionGetPixelBufferPool(
            session: VTCompressionSessionRef,
        ) -> CVPixelBufferPoolRef;
        pub(super) fn CVPixelBufferCreate(
            allocator: CFAllocatorRef,
            width: usize,
            height: usize,
            pixel_format_type: OSType,
            pixel_buffer_attributes: CFDictionaryRef,
            pixel_buffer_out: *mut CVPixelBufferRef,
        ) -> i32;
        pub(super) fn CVPixelBufferGetWidth(pixel_buffer: CVPixelBufferRef) -> usize;
        pub(super) fn CVPixelBufferGetHeight(pixel_buffer: CVPixelBufferRef) -> usize;
        pub(super) fn CVPixelBufferGetPixelFormatType(pixel_buffer: CVPixelBufferRef) -> OSType;
        pub(super) fn CVPixelBufferLockBaseAddress(
            pixel_buffer: CVPixelBufferRef,
            lock_flags: u64,
        ) -> i32;
        pub(super) fn CVPixelBufferUnlockBaseAddress(
            pixel_buffer: CVPixelBufferRef,
            unlock_flags: u64,
        ) -> i32;
        pub(super) fn CVPixelBufferGetBaseAddress(pixel_buffer: CVPixelBufferRef) -> *mut c_void;
        pub(super) fn CVPixelBufferGetBytesPerRow(pixel_buffer: CVPixelBufferRef) -> usize;
        pub(super) fn CVPixelBufferGetBaseAddressOfPlane(
            pixel_buffer: CVPixelBufferRef,
            plane_index: usize,
        ) -> *mut c_void;
        pub(super) fn CVPixelBufferGetBytesPerRowOfPlane(
            pixel_buffer: CVPixelBufferRef,
            plane_index: usize,
        ) -> usize;

        // CMSampleBuffer accessors used in the output callback.
        pub(super) fn CMSampleBufferGetDataBuffer(sbuf: CMSampleBufferRef) -> CMBlockBufferRef;
        pub(super) fn CMSampleBufferGetFormatDescription(
            sbuf: CMSampleBufferRef,
        ) -> CMFormatDescriptionRef;
        pub(super) fn CMSampleBufferGetSampleAttachmentsArray(
            sbuf: CMSampleBufferRef,
            create_if_necessary: Boolean,
        ) -> CFArrayRef;
        pub(super) fn CMSampleBufferGetPresentationTimeStamp(sbuf: CMSampleBufferRef) -> CMTime;
        pub(super) fn CMBlockBufferGetDataLength(bbuf: CMBlockBufferRef) -> usize;
        pub(super) fn CMBlockBufferCopyDataBytes(
            bbuf: CMBlockBufferRef,
            offset: usize,
            length: usize,
            destination: *mut c_void,
        ) -> OSStatus;
        pub(super) fn CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            fmt: CMFormatDescriptionRef,
            param_set_index: usize,
            param_set_pointer_out: *mut *const u8,
            param_set_size_out: *mut usize,
            param_set_count_out: *mut usize,
            nal_unit_header_length_out: *mut i32,
        ) -> OSStatus;
        pub(super) fn CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            fmt: CMFormatDescriptionRef,
            param_set_index: usize,
            param_set_pointer_out: *mut *const u8,
            param_set_size_out: *mut usize,
            param_set_count_out: *mut usize,
            nal_unit_header_length_out: *mut i32,
        ) -> OSStatus;

        // CFArray (used to test the "NotSync" keyframe attachment).
        pub(super) fn CFArrayGetCount(arr: CFArrayRef) -> isize;
        pub(super) fn CFArrayGetValueAtIndex(arr: CFArrayRef, idx: isize) -> CFTypeRef;
        pub(super) fn CFDictionaryGetValue(
            dict: CFDictionaryRef,
            key: *const c_void,
        ) -> *const c_void;
        pub(super) static kCMSampleAttachmentKey_NotSync: CFStringRef;

        // VTCompressionSession.
        pub(super) fn VTCompressionSessionCreate(
            allocator: CFAllocatorRef,
            width: i32,
            height: i32,
            codec_type: OSType,
            encoder_specification: CFDictionaryRef,
            source_image_buffer_attributes: CFDictionaryRef,
            compressed_data_allocator: CFAllocatorRef,
            output_callback: Option<VTCompressionOutputCallback>,
            output_callback_ref_con: *mut c_void,
            compression_session_out: *mut VTCompressionSessionRef,
        ) -> OSStatus;
        fn VTSessionCopyProperty(
            session: VTCompressionSessionRef,
            property_key: CFStringRef,
            allocator: CFAllocatorRef,
            value_out: *mut CFTypeRef,
        ) -> OSStatus;
        pub(super) fn VTSessionSetProperty(
            session: VTCompressionSessionRef,
            property_key: CFStringRef,
            property_value: CFTypeRef,
        ) -> OSStatus;
        pub(super) fn VTCompressionSessionPrepareToEncodeFrames(
            session: VTCompressionSessionRef,
        ) -> OSStatus;
        pub(super) fn VTCompressionSessionEncodeFrame(
            session: VTCompressionSessionRef,
            image_buffer: CVImageBufferRef,
            presentation_timestamp: CMTime,
            duration: CMTime,
            frame_properties: CFDictionaryRef,
            source_frame_ref_con: *mut c_void,
            info_flags_out: *mut VTEncodeInfoFlags,
        ) -> OSStatus;
        #[allow(dead_code)] // only reached via Encoder::flush (shutdown / tests)
        pub(super) fn VTCompressionSessionCompleteFrames(
            session: VTCompressionSessionRef,
            complete_until_presentation_timestamp: CMTime,
        ) -> OSStatus;
        pub(super) fn VTCompressionSessionInvalidate(session: VTCompressionSessionRef);
    }

    /// RAII guard for the `VTCompressionSession`. `CFRelease` is the
    /// counterpart to `VTCompressionSessionCreate`'s implicit retain.
    pub(super) struct SessionGuard {
        output_context: *mut c_void,
        pub(super) session: VTCompressionSessionRef,
    }

    impl Drop for SessionGuard {
        fn drop(&mut self) {
            unsafe {
                if !self.session.is_null() {
                    VTCompressionSessionInvalidate(self.session);
                    CFRelease(self.session);
                }
            }
        }
    }
    // The session itself is documented as thread-safe.
    unsafe impl Send for SessionGuard {}

    pub(super) fn create_session(
        (width, height): (u16, u16),
        fps: u32,
        bitrate_bps: u32,
        keyframe_frames: u32,
        tx_ctx: *mut c_void,
        full_range: bool,
        profile: EncoderProfile,
    ) -> Result<SessionGuard> {
        // Supplying explicit source attributes makes VideoToolbox expose a
        // matching CVPixelBufferPool. Allocating frames from that pool lets VT
        // recycle its large backing stores after each asynchronous encode,
        // instead of asking CoreVideo for a fresh 1080p/4K allocation at 60 Hz.
        let pixel_format = if full_range {
            K_CV_PIXEL_FORMAT_TYPE_420F
        } else {
            K_CV_PIXEL_FORMAT_TYPE_32_BGRA
        };
        let width_i32 = i32::from(width);
        let height_i32 = i32::from(height);
        let pixel_format_i32 = pixel_format as i32;
        let width_number = unsafe {
            CFNumberCreate(
                ptr::null(),
                KCF_NUMBER_INT32_TYPE,
                &width_i32 as *const i32 as *const c_void,
            )
        };
        let height_number = unsafe {
            CFNumberCreate(
                ptr::null(),
                KCF_NUMBER_INT32_TYPE,
                &height_i32 as *const i32 as *const c_void,
            )
        };
        let pixel_format_number = unsafe {
            CFNumberCreate(
                ptr::null(),
                KCF_NUMBER_INT32_TYPE,
                &pixel_format_i32 as *const i32 as *const c_void,
            )
        };
        if width_number.is_null() || height_number.is_null() || pixel_format_number.is_null() {
            unsafe {
                for number in [width_number, height_number, pixel_format_number] {
                    if !number.is_null() {
                        CFRelease(number);
                    }
                }
            }
            bail!("CFNumberCreate failed for source pixel-buffer attributes");
        }
        let source_attributes = unsafe {
            let keys = [
                kCVPixelBufferWidthKey,
                kCVPixelBufferHeightKey,
                kCVPixelBufferPixelFormatTypeKey,
            ];
            let values = [width_number, height_number, pixel_format_number];
            CFDictionaryCreate(
                ptr::null(),
                keys.as_ptr().cast(),
                values.as_ptr().cast(),
                keys.len() as isize,
                &kCFTypeDictionaryKeyCallBacks as *const _ as *const c_void,
                &kCFTypeDictionaryValueCallBacks as *const _ as *const c_void,
            )
        };
        unsafe {
            CFRelease(width_number);
            CFRelease(height_number);
            CFRelease(pixel_format_number);
        }
        if source_attributes.is_null() {
            bail!("CFDictionaryCreate failed for source pixel-buffer attributes");
        }

        let hevc = profile == EncoderProfile::HevcMain;
        let specification = if hevc {
            unsafe {
                let key = kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder;
                let value = kCFBooleanTrue;
                CFDictionaryCreate(
                    ptr::null(),
                    &key,
                    &value,
                    1,
                    &kCFTypeDictionaryKeyCallBacks as *const _ as *const c_void,
                    &kCFTypeDictionaryValueCallBacks as *const _ as *const c_void,
                )
            }
        } else {
            ptr::null()
        };
        let mut session: VTCompressionSessionRef = ptr::null();
        let status = unsafe {
            VTCompressionSessionCreate(
                ptr::null(),
                i32::from(width),
                i32::from(height),
                if hevc {
                    u32::from_be_bytes(*b"hvc1")
                } else {
                    K_CM_VIDEO_CODEC_TYPE_H264
                },
                specification,
                source_attributes,
                ptr::null(),
                Some(output_callback),
                tx_ctx,
                &mut session,
            )
        };
        unsafe {
            CFRelease(source_attributes);
            if !specification.is_null() {
                CFRelease(specification);
            }
        }
        if status != 0 || session.is_null() {
            bail!("VTCompressionSessionCreate failed: OSStatus {status}");
        }
        let guard = SessionGuard {
            session,
            output_context: tx_ctx,
        };

        // Real-time low-latency profile. Disable frame reordering so
        // every emitted frame is immediately decodable in order — RDP
        // does not tolerate B-frames or reorder delay.
        unsafe {
            set_bool(session, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)?;
            // Let the encoder configure its real-time engine for the PTS
            // cadence before the first frame. Capture still controls pacing.
            let _ = set_i32(
                session,
                kVTCompressionPropertyKey_ExpectedFrameRate,
                fps.min(i32::MAX as u32) as i32,
            );
            set_bool(
                session,
                kVTCompressionPropertyKey_AllowFrameReordering,
                kCFBooleanFalse,
            )?;
            // Don't let the encoder hold frames waiting for future input — emit
            // each one as soon as it's coded. Without this VT buffers a frame
            // and only flushes it when the NEXT frame is submitted, so a single
            // change (keystroke / caret) renders "one behind" until you type
            // again. Best-effort: ignore if a VT version rejects the value.
            let _ = set_i32(session, kVTCompressionPropertyKey_MaxFrameDelayCount, 0);
            set_string(
                session,
                kVTCompressionPropertyKey_ProfileLevel,
                match profile {
                    EncoderProfile::AvcBaseline => kVTProfileLevel_H264_Baseline_AutoLevel,
                    EncoderProfile::AvcMain => kVTProfileLevel_H264_Main_AutoLevel,
                    EncoderProfile::HevcMain => kVTProfileLevel_HEVC_Main_AutoLevel,
                },
            )?;
            // Tag the bitstream's color space explicitly (BT.709). Without this
            // VideoToolbox leaves the SPS VUI under-specified and each decoder
            // guesses: FreeRDP guessed right, mstsc guessed wrong and raised the
            // black level so the whole image looked lighter/washed out once the
            // H.264 stream took over from the legacy bitmap seed. Best-effort —
            // ignore on a VT version that rejects a key rather than fail encode.
            let _ = set_string(
                session,
                kVTCompressionPropertyKey_ColorPrimaries,
                kCVImageBufferColorPrimaries_ITU_R_709_2,
            );
            let _ = set_string(
                session,
                kVTCompressionPropertyKey_TransferFunction,
                kCVImageBufferTransferFunction_ITU_R_709_2,
            );
            let _ = set_string(
                session,
                kVTCompressionPropertyKey_YCbCrMatrix,
                kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            );
            set_i32(
                session,
                kVTCompressionPropertyKey_AverageBitRate,
                bitrate_bps.clamp(1, i32::MAX as u32) as i32,
            )?;
            // Keyframe (IDR) interval — a heal-vs-smoothness knob. The transport
            // is reliable TLS/TCP, so this isn't for packet loss; it's so a
            // client that hits a transient *decode* glitch can resync without
            // reconnecting. mstsc in particular shows lingering macroblock
            // garbage (very visible on text) until the next IDR, because over a
            // long GOP a single bad P-frame is never corrected — the symptom
            // that "heals on redraw / after a while". An IDR does cost a brief
            // hitch (a large intra frame can trip EGFX backpressure), so lower =
            // faster recovery, higher = smoother typing. The session's first
            // keyframe is still forced explicitly by Encoder; this governs
            // only the periodic safety net. (Was fps*30 ≈ 30s, which let mstsc
            // corruption persist for half a minute.) Since 2026-11-13 the caller
            // passes VT_KEYFRAME_BACKSTOP here and Encoder schedules
            // the periodic keyframe itself, because VideoToolbox ignores a later
            // change to this property. The interval comes from --keyframe-interval
            // (seconds), already converted to a frame count by the caller.
            set_i32(
                session,
                kVTCompressionPropertyKey_MaxKeyFrameInterval,
                keyframe_frames.clamp(1, i32::MAX as u32) as i32,
            )?;
        }

        if hevc && std::env::var("MACRDP_HEVC_HIGH_SPEED").as_deref() == Ok("1") {
            match unsafe {
                set_bool(
                    session,
                    kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,
                    kCFBooleanTrue,
                )
            } {
                Ok(()) => tracing::info!("HEVC high-speed encoding enabled"),
                Err(error) => tracing::warn!(%error, "HEVC high-speed encoding unavailable"),
            }
        }

        let prepared = unsafe { VTCompressionSessionPrepareToEncodeFrames(session) };
        if prepared != 0 {
            bail!("VTCompressionSessionPrepareToEncodeFrames failed: OSStatus {prepared}");
        }
        if hevc {
            unsafe {
                let mut value = ptr::null();
                let status = VTSessionCopyProperty(
                    session,
                    kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                    ptr::null(),
                    &mut value,
                );
                if status == 0 && !value.is_null() {
                    tracing::info!(hardware = value == kCFBooleanTrue, "HEVC encoder ready");
                    CFRelease(value);
                }
            }
        }
        Ok(guard)
    }

    /// Live-update the target average bitrate on a running session — for
    /// congestion-responsive rate control. `kVTCompressionPropertyKey_AverageBitRate`
    /// is settable mid-session; VT's rate controller adapts within a frame or two,
    /// so we can lower it under loss and climb back when the link clears without
    /// rebuilding the encoder (which would force an IDR + lose the reference chain).
    pub(super) unsafe fn set_average_bitrate(
        session: VTCompressionSessionRef,
        bitrate_bps: u32,
    ) -> Result<()> {
        set_i32(
            session,
            kVTCompressionPropertyKey_AverageBitRate,
            bitrate_bps.clamp(1, i32::MAX as u32) as i32,
        )
    }

    unsafe fn set_bool(
        session: VTCompressionSessionRef,
        key: CFStringRef,
        value: CFBooleanRef,
    ) -> Result<()> {
        let status = VTSessionSetProperty(session, key, value);
        if status != 0 {
            bail!("VTSessionSetProperty(bool) failed: OSStatus {status}");
        }
        Ok(())
    }

    unsafe fn set_string(
        session: VTCompressionSessionRef,
        key: CFStringRef,
        value: CFStringRef,
    ) -> Result<()> {
        let status = VTSessionSetProperty(session, key, value);
        if status != 0 {
            bail!("VTSessionSetProperty(str) failed: OSStatus {status}");
        }
        Ok(())
    }

    unsafe fn set_i32(
        session: VTCompressionSessionRef,
        key: CFStringRef,
        value: i32,
    ) -> Result<()> {
        let number = CFNumberCreate(
            ptr::null(),
            KCF_NUMBER_INT32_TYPE,
            &value as *const i32 as *const c_void,
        );
        if number.is_null() {
            bail!("CFNumberCreate returned null");
        }
        let status = VTSessionSetProperty(session, key, number);
        CFRelease(number);
        if status != 0 {
            bail!("VTSessionSetProperty(i32 {value}) failed: OSStatus {status}");
        }
        Ok(())
    }

    /// Convert a BGRA frame to **full-range** (luma 0-255) BT.709 NV12, writing
    /// into the caller-provided Y plane and interleaved-CbCr plane. Full-range
    /// because mstsc reads AVC420 luma as full-range regardless of the
    /// bitstream's VUI range flag, so video-range output shows washed/raised
    /// blacks there; FreeRDP honors the flag and is correct either way. BGRA
    /// byte order is (B, G, R, A). Chroma is 4:2:0, averaged over each 2x2 block.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn bgra_to_nv12_full_range(
        bgra: &[u8],
        src_stride: usize,
        width: usize,
        height: usize,
        y_plane: &mut [u8],
        y_stride: usize,
        cbcr_plane: &mut [u8],
        cbcr_stride: usize,
    ) {
        const KR: f32 = 0.2126;
        const KG: f32 = 0.7152;
        const KB: f32 = 0.0722;
        // Luma: one sample per pixel.
        for y in 0..height {
            let src = &bgra[y * src_stride..];
            let yrow = &mut y_plane[y * y_stride..];
            for x in 0..width {
                let p = &src[x * 4..];
                let (b, g, r) = (f32::from(p[0]), f32::from(p[1]), f32::from(p[2]));
                let luma = KR * r + KG * g + KB * b; // 0..255, full range
                yrow[x] = luma.round().clamp(0.0, 255.0) as u8;
            }
        }
        // Chroma: average each 2x2 block, clamping the last row/col on odd
        // dimensions so recycled pool buffers never retain stale edge chroma.
        if width == 0 || height == 0 {
            return;
        }
        let cw = width.div_ceil(2);
        let ch = height.div_ceil(2);
        for cy in 0..ch {
            let row_start = cy * cbcr_stride;
            if row_start + cw * 2 > cbcr_plane.len() {
                break;
            }
            let crow = &mut cbcr_plane[row_start..];
            for cx in 0..cw {
                let (mut rs, mut gs, mut bs) = (0.0f32, 0.0f32, 0.0f32);
                for dy in 0..2 {
                    let sy = (cy * 2 + dy).min(height - 1);
                    let src = &bgra[sy * src_stride..];
                    for dx in 0..2 {
                        let sx = (cx * 2 + dx).min(width - 1);
                        let p = &src[sx * 4..];
                        bs += f32::from(p[0]);
                        gs += f32::from(p[1]);
                        rs += f32::from(p[2]);
                    }
                }
                let (r, g, b) = (rs / 4.0, gs / 4.0, bs / 4.0);
                let luma = KR * r + KG * g + KB * b;
                // Full-range Cb/Cr: deviation / 2*(1-Kb|Kr), bias 128.
                let cb = (b - luma) / 1.8556 + 128.0;
                let cr = (r - luma) / 1.5748 + 128.0;
                crow[cx * 2] = cb.round().clamp(0.0, 255.0) as u8;
                crow[cx * 2 + 1] = cr.round().clamp(0.0, 255.0) as u8;
            }
        }
    }

    // --- vImage (Accelerate) accelerated BGRA -> full-range NV12 -------------
    //
    // The scalar `bgra_to_nv12_full_range` above is correct and fine at 1080p,
    // but at 4K/60 (or on weak CPUs) it exceeds the frame budget. vImage does
    // the same RGB->Y'CbCr math on the CPU's vector units (NEON on Apple
    // Silicon), typically several times faster. All struct layouts/enum values
    // are transcribed from the macOS SDK's vImage headers; the conversion
    // descriptor is generated once (it's constant) and reused.

    /// `vImage_Buffer`. `height`/`width` are `vImagePixelCount` (unsigned long),
    /// `row_bytes` is `size_t` — all `usize` on 64-bit.
    #[repr(C)]
    struct VImageBuffer {
        data: *mut c_void,
        height: usize,
        width: usize,
        row_bytes: usize,
    }

    /// `vImage_YpCbCrPixelRange` (8 × int32). Full-range 8-bit values per the
    /// header's own example `{0,128,255,255,255,0,255,0}` (Y' 0-255, no clamp).
    #[repr(C)]
    struct VImageYpCbCrPixelRange {
        yp_bias: i32,
        cbcr_bias: i32,
        yp_range_max: i32,
        cbcr_range_max: i32,
        yp_max: i32,
        yp_min: i32,
        cbcr_max: i32,
        cbcr_min: i32,
    }

    /// `vImage_ARGBToYpCbCr` — opaque 128-byte, 16-aligned conversion descriptor.
    #[repr(C, align(16))]
    #[derive(Clone, Copy)]
    struct VImageArgbToYpCbCr {
        opaque: [u8; 128],
    }

    /// `vImage_ARGBToYpCbCrMatrix` — opaque to us; we only hold a pointer to the
    /// framework-provided BT.709 constant, never construct or read it.
    #[repr(C)]
    struct VImageArgbToYpCbCrMatrix {
        _private: [u8; 0],
    }

    const K_VIMAGE_NO_FLAGS: u32 = 0;
    const K_VIMAGE_ARGB8888: u32 = 0; // vImageARGBType::kvImageARGB8888
    const K_VIMAGE_420YP8_CBCR8: u32 = 4; // vImageYpCbCrType::kvImage420Yp8_CbCr8

    #[link(name = "Accelerate", kind = "framework")]
    extern "C" {
        /// `const vImage_ARGBToYpCbCrMatrix *` — the symbol itself is a pointer.
        static kvImage_ARGBToYpCbCrMatrix_ITU_R_709_2: *const VImageArgbToYpCbCrMatrix;
        fn vImageConvert_ARGBToYpCbCr_GenerateConversion(
            matrix: *const VImageArgbToYpCbCrMatrix,
            pixel_range: *const VImageYpCbCrPixelRange,
            out_info: *mut VImageArgbToYpCbCr,
            in_argb_type: u32,
            out_ypcbcr_type: u32,
            flags: u32,
        ) -> isize; // vImage_Error = ssize_t
        fn vImageConvert_ARGB8888To420Yp8_CbCr8(
            src: *const VImageBuffer,
            dest_yp: *const VImageBuffer,
            dest_cbcr: *const VImageBuffer,
            info: *const VImageArgbToYpCbCr,
            permute_map: *const u8,
            flags: u32,
        ) -> isize;
    }

    /// The conversion descriptor (709 + full-range, ARGB8888 -> NV12). Constant,
    /// so generate once and share — vImage docs say these are reusable across
    /// threads. `None` if generation failed (then callers fall back to scalar).
    fn vimage_conv_info() -> Option<&'static VImageArgbToYpCbCr> {
        static INFO: std::sync::OnceLock<Option<VImageArgbToYpCbCr>> = std::sync::OnceLock::new();
        INFO.get_or_init(|| {
            let range = VImageYpCbCrPixelRange {
                yp_bias: 0,
                cbcr_bias: 128,
                yp_range_max: 255,
                cbcr_range_max: 255,
                yp_max: 255,
                yp_min: 0,
                cbcr_max: 255,
                cbcr_min: 0,
            };
            let mut info = VImageArgbToYpCbCr { opaque: [0u8; 128] };
            let err = unsafe {
                vImageConvert_ARGBToYpCbCr_GenerateConversion(
                    kvImage_ARGBToYpCbCrMatrix_ITU_R_709_2,
                    &range,
                    &mut info,
                    K_VIMAGE_ARGB8888,
                    K_VIMAGE_420YP8_CBCR8,
                    K_VIMAGE_NO_FLAGS,
                )
            };
            (err == 0).then_some(info)
        })
        .as_ref()
    }

    /// vImage equivalent of `bgra_to_nv12_full_range`. `Err` if vImage isn't
    /// usable for this frame (descriptor generation failed, or the convert call
    /// errored — e.g. odd dimensions); callers fall back to the scalar path.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn bgra_to_nv12_full_range_vimage(
        bgra: &[u8],
        src_stride: usize,
        width: usize,
        height: usize,
        y_plane: &mut [u8],
        y_stride: usize,
        cbcr_plane: &mut [u8],
        cbcr_stride: usize,
    ) -> Result<()> {
        if !width.is_multiple_of(2) || !height.is_multiple_of(2) {
            bail!("vImage BGRA->NV12 requires even dimensions (got {width}x{height})");
        }
        let min_src_stride = width
            .checked_mul(4)
            .ok_or_else(|| anyhow!("BGRA->NV12 width*4 overflow"))?;
        let src_bytes = src_stride
            .checked_mul(height)
            .ok_or_else(|| anyhow!("BGRA->NV12 src_stride*height overflow"))?;
        let y_bytes = y_stride
            .checked_mul(height)
            .ok_or_else(|| anyhow!("BGRA->NV12 y_stride*height overflow"))?;
        let cbcr_bytes = cbcr_stride
            .checked_mul(height / 2)
            .ok_or_else(|| anyhow!("BGRA->NV12 cbcr_stride*(height/2) overflow"))?;
        if src_stride < min_src_stride
            || y_stride < width
            || cbcr_stride < width
            || bgra.len() < src_bytes
            || y_plane.len() < y_bytes
            || cbcr_plane.len() < cbcr_bytes
        {
            bail!("BGRA->NV12: stride or plane too small for {width}x{height}");
        }
        let info = vimage_conv_info().ok_or_else(|| anyhow!("vImage conv-info unavailable"))?;
        let src = VImageBuffer {
            data: bgra.as_ptr() as *mut c_void,
            height,
            width,
            row_bytes: src_stride,
        };
        let dest_yp = VImageBuffer {
            data: y_plane.as_mut_ptr() as *mut c_void,
            height,
            width,
            row_bytes: y_stride,
        };
        let dest_cbcr = VImageBuffer {
            data: cbcr_plane.as_mut_ptr() as *mut c_void,
            height: height / 2,
            width: width / 2,
            row_bytes: cbcr_stride,
        };
        // Source is BGRA (byte order B,G,R,A); vImage's ARGB8888 is A,R,G,B.
        // permuteMap[dest] = source index: A<-3, R<-2, G<-1, B<-0.
        let permute: [u8; 4] = [3, 2, 1, 0];
        let err = unsafe {
            vImageConvert_ARGB8888To420Yp8_CbCr8(
                &src,
                &dest_yp,
                &dest_cbcr,
                info,
                permute.as_ptr(),
                K_VIMAGE_NO_FLAGS,
            )
        };
        if err != 0 {
            bail!("vImageConvert_ARGB8888To420Yp8_CbCr8 failed: {err}");
        }
        Ok(())
    }

    // --- vImage full-range NV12 -> BGRA (legacy fallback for NV12 capture) ----
    //
    // When ScreenCaptureKit delivers NV12 (`--capture-nv12`), frames that still
    // go out as legacy BitmapUpdates (before EGFX is ready, or a no-AVC client)
    // need BGRA back. Inverse of the conversion above: same BT.709 matrix, same
    // full-range pixel range.

    /// `vImage_YpCbCrToARGB` — opaque 128-byte, 16-aligned conversion descriptor.
    #[repr(C, align(16))]
    #[derive(Clone, Copy)]
    struct VImageYpCbCrToArgb {
        opaque: [u8; 128],
    }

    /// `vImage_YpCbCrToARGBMatrix` — opaque; only a pointer to the framework's
    /// BT.709 constant is ever held.
    #[repr(C)]
    struct VImageYpCbCrToArgbMatrix {
        _private: [u8; 0],
    }

    #[link(name = "Accelerate", kind = "framework")]
    extern "C" {
        static kvImage_YpCbCrToARGBMatrix_ITU_R_709_2: *const VImageYpCbCrToArgbMatrix;
        fn vImageConvert_YpCbCrToARGB_GenerateConversion(
            matrix: *const VImageYpCbCrToArgbMatrix,
            pixel_range: *const VImageYpCbCrPixelRange,
            out_info: *mut VImageYpCbCrToArgb,
            in_ypcbcr_type: u32,
            out_argb_type: u32,
            flags: u32,
        ) -> isize;
        fn vImageConvert_420Yp8_CbCr8ToARGB8888(
            src_yp: *const VImageBuffer,
            src_cbcr: *const VImageBuffer,
            dest: *const VImageBuffer,
            info: *const VImageYpCbCrToArgb,
            permute_map: *const u8,
            alpha: u8,
            flags: u32,
        ) -> isize;
    }

    fn vimage_inverse_conv_info() -> Option<&'static VImageYpCbCrToArgb> {
        static INFO: std::sync::OnceLock<Option<VImageYpCbCrToArgb>> = std::sync::OnceLock::new();
        INFO.get_or_init(|| {
            let range = VImageYpCbCrPixelRange {
                yp_bias: 0,
                cbcr_bias: 128,
                yp_range_max: 255,
                cbcr_range_max: 255,
                yp_max: 255,
                yp_min: 0,
                cbcr_max: 255,
                cbcr_min: 0,
            };
            let mut info = VImageYpCbCrToArgb { opaque: [0u8; 128] };
            let err = unsafe {
                vImageConvert_YpCbCrToARGB_GenerateConversion(
                    kvImage_YpCbCrToARGBMatrix_ITU_R_709_2,
                    &range,
                    &mut info,
                    K_VIMAGE_420YP8_CBCR8,
                    K_VIMAGE_ARGB8888,
                    K_VIMAGE_NO_FLAGS,
                )
            };
            (err == 0).then_some(info)
        })
        .as_ref()
    }

    /// Full-range BT.709 NV12 -> BGRA (opaque alpha) via vImage.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn nv12_full_range_to_bgra_vimage(
        y_plane: &[u8],
        y_stride: usize,
        cbcr_plane: &[u8],
        cbcr_stride: usize,
        width: usize,
        height: usize,
        bgra: &mut [u8],
        dst_stride: usize,
    ) -> Result<()> {
        if !width.is_multiple_of(2) || !height.is_multiple_of(2) {
            bail!("vImage NV12->BGRA requires even dimensions (got {width}x{height})");
        }
        let min_dst_stride = width
            .checked_mul(4)
            .ok_or_else(|| anyhow!("NV12->BGRA width*4 overflow"))?;
        let y_bytes = y_stride
            .checked_mul(height)
            .ok_or_else(|| anyhow!("NV12->BGRA y_stride*height overflow"))?;
        let cbcr_bytes = cbcr_stride
            .checked_mul(height / 2)
            .ok_or_else(|| anyhow!("NV12->BGRA cbcr_stride*(height/2) overflow"))?;
        let dst_bytes = dst_stride
            .checked_mul(height)
            .ok_or_else(|| anyhow!("NV12->BGRA dst_stride*height overflow"))?;
        if y_stride < width
            || cbcr_stride < width
            || dst_stride < min_dst_stride
            || y_plane.len() < y_bytes
            || cbcr_plane.len() < cbcr_bytes
            || bgra.len() < dst_bytes
        {
            bail!("NV12->BGRA: stride, plane, or destination too small for {width}x{height}");
        }
        let info = vimage_inverse_conv_info()
            .ok_or_else(|| anyhow!("vImage inverse conv-info unavailable"))?;
        let src_yp = VImageBuffer {
            data: y_plane.as_ptr() as *mut c_void,
            height,
            width,
            row_bytes: y_stride,
        };
        let src_cbcr = VImageBuffer {
            data: cbcr_plane.as_ptr() as *mut c_void,
            height: height / 2,
            width: width / 2,
            row_bytes: cbcr_stride,
        };
        let dest = VImageBuffer {
            data: bgra.as_mut_ptr() as *mut c_void,
            height,
            width,
            row_bytes: dst_stride,
        };
        // vImage writes A,R,G,B; permuteMap[dest] = source channel, so
        // {3,2,1,0} lays the bytes out as B,G,R,A.
        let permute: [u8; 4] = [3, 2, 1, 0];
        let err = unsafe {
            vImageConvert_420Yp8_CbCr8ToARGB8888(
                &src_yp,
                &src_cbcr,
                &dest,
                info,
                permute.as_ptr(),
                255,
                K_VIMAGE_NO_FLAGS,
            )
        };
        if err != 0 {
            bail!("vImageConvert_420Yp8_CbCr8ToARGB8888 failed: {err}");
        }
        Ok(())
    }

    /// Scalar fallback for full-range BT.709 NV12 -> BGRA (handles odd sizes).
    #[allow(clippy::too_many_arguments)]
    pub(super) fn nv12_full_range_to_bgra_scalar(
        y_plane: &[u8],
        y_stride: usize,
        cbcr_plane: &[u8],
        cbcr_stride: usize,
        width: usize,
        height: usize,
        bgra: &mut [u8],
        dst_stride: usize,
    ) -> Result<()> {
        let min_dst_stride = width
            .checked_mul(4)
            .ok_or_else(|| anyhow!("NV12->BGRA scalar width*4 overflow"))?;
        let min_cbcr_stride = width.div_ceil(2) * 2;
        let ch = height.div_ceil(2);
        let y_bytes = y_stride
            .checked_mul(height)
            .ok_or_else(|| anyhow!("NV12->BGRA scalar y_stride*height overflow"))?;
        let cbcr_bytes = cbcr_stride
            .checked_mul(ch)
            .ok_or_else(|| anyhow!("NV12->BGRA scalar cbcr_stride*ch overflow"))?;
        let dst_bytes = dst_stride
            .checked_mul(height)
            .ok_or_else(|| anyhow!("NV12->BGRA scalar dst_stride*height overflow"))?;
        if y_stride < width
            || cbcr_stride < min_cbcr_stride
            || dst_stride < min_dst_stride
            || y_plane.len() < y_bytes
            || cbcr_plane.len() < cbcr_bytes
            || bgra.len() < dst_bytes
        {
            bail!("NV12->BGRA scalar: stride or plane too small for {width}x{height}");
        }
        for y in 0..height {
            let yrow = &y_plane[y * y_stride..];
            let crow = &cbcr_plane[(y / 2) * cbcr_stride..];
            let dst = &mut bgra[y * dst_stride..];
            for x in 0..width {
                let luma = f32::from(yrow[x]);
                let cb = f32::from(crow[(x / 2) * 2]) - 128.0;
                let cr = f32::from(crow[(x / 2) * 2 + 1]) - 128.0;
                let r = (luma + 1.5748 * cr).round().clamp(0.0, 255.0) as u8;
                let g = (luma - 0.187324 * cb - 0.468124 * cr)
                    .round()
                    .clamp(0.0, 255.0) as u8;
                let b = (luma + 1.8556 * cb).round().clamp(0.0, 255.0) as u8;
                let p = x * 4;
                dst[p] = b;
                dst[p + 1] = g;
                dst[p + 2] = r;
                dst[p + 3] = 255;
            }
        }
        Ok(())
    }

    // BGRA to full-range planar BT.709 for AVC444.

    /// Scalar BGRA -> three full-resolution planar Y/Cb/Cr buffers. The matrix
    /// matches `bgra_to_nv12_full_range` exactly — the only difference is no
    /// 2x2 averaging.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn bgra_to_yuv444_planar_scalar(
        bgra: &[u8],
        src_stride: usize,
        width: usize,
        height: usize,
        y_plane: &mut [u8],
        y_stride: usize,
        cb_plane: &mut [u8],
        cb_stride: usize,
        cr_plane: &mut [u8],
        cr_stride: usize,
    ) {
        const KR: f32 = 0.2126;
        const KG: f32 = 0.7152;
        const KB: f32 = 0.0722;
        for y in 0..height {
            let src = &bgra[y * src_stride..];
            let yrow = &mut y_plane[y * y_stride..];
            let cbrow = &mut cb_plane[y * cb_stride..];
            let crrow = &mut cr_plane[y * cr_stride..];
            for x in 0..width {
                let p = &src[x * 4..];
                let (b, g, r) = (f32::from(p[0]), f32::from(p[1]), f32::from(p[2]));
                let luma = KR * r + KG * g + KB * b;
                yrow[x] = luma.round().clamp(0.0, 255.0) as u8;
                // Full-range Cb/Cr: deviation / 2*(1-Kb|Kr), bias 128.
                let cb = (b - luma) / 1.8556 + 128.0;
                let cr = (r - luma) / 1.5748 + 128.0;
                cbrow[x] = cb.round().clamp(0.0, 255.0) as u8;
                crrow[x] = cr.round().clamp(0.0, 255.0) as u8;
            }
        }
    }

    extern "C" {
        /// `vImageMatrixMultiply_ARGB8888ToPlanar8` (vImage Transform.h). One call
        /// per output plane. The matrix is `int16_t[4]` in source byte order; we
        /// give BGRA bytes (B=byte0, G=byte1, R=byte2, A=byte3) so each
        /// coefficient is placed accordingly.
        fn vImageMatrixMultiply_ARGB8888ToPlanar8(
            src: *const VImageBuffer,
            dest: *const VImageBuffer,
            matrix: *const i16, // length 4
            divisor: i32,
            pre_bias: *const i16, // null = no pre-bias
            post_bias: i32,
            flags: u32,
        ) -> isize;
    }

    /// BT.709 full-range matrix in Q14 fixed-point, indexed by source BGRA byte
    /// order (matrix[0] = B, [1] = G, [2] = R, [3] = A=0).
    ///
    /// Derived from the scalar reference:
    /// - Y  =  0.2126 R + 0.7152 G + 0.0722 B
    /// - Cb = -0.114572 R - 0.385428 G + 0.500000 B + 128
    /// - Cr =  0.500000 R - 0.454153 G - 0.045847 B + 128
    const DIVISOR: i32 = 16384; // 2^14

    // Y plane coefficients: [B, G, R, A] * Q14, no post-bias.
    const Y_MATRIX: [i16; 4] = [1183, 11718, 3483, 0]; // 0.0722, 0.7152, 0.2126, 0
    const Y_POST_BIAS: i32 = DIVISOR / 2; // rounding offset

    // Cb plane coefficients + 128*Q14 bias to recenter.
    const CB_MATRIX: [i16; 4] = [8192, -6315, -1877, 0]; // 0.5, -0.385428, -0.114572, 0
    const CB_POST_BIAS: i32 = 128 * DIVISOR + DIVISOR / 2;

    // Cr plane.
    const CR_MATRIX: [i16; 4] = [-751, -7440, 8192, 0]; // -0.045847, -0.454153, 0.5, 0
    const CR_POST_BIAS: i32 = 128 * DIVISOR + DIVISOR / 2;

    /// vImage BGRA -> three full-resolution planar Y/Cb/Cr buffers via three
    /// `vImageMatrixMultiply_ARGB8888ToPlanar8` calls (one per plane).
    #[allow(clippy::too_many_arguments)]
    pub(super) fn bgra_to_yuv444_planar_vimage(
        bgra: &[u8],
        src_stride: usize,
        width: usize,
        height: usize,
        y_plane: &mut [u8],
        y_stride: usize,
        cb_plane: &mut [u8],
        cb_stride: usize,
        cr_plane: &mut [u8],
        cr_stride: usize,
    ) -> Result<()> {
        let src = VImageBuffer {
            data: bgra.as_ptr() as *mut c_void,
            height,
            width,
            row_bytes: src_stride,
        };
        for (plane, stride, matrix, post_bias) in [
            (&mut *y_plane, y_stride, &Y_MATRIX, Y_POST_BIAS),
            (&mut *cb_plane, cb_stride, &CB_MATRIX, CB_POST_BIAS),
            (&mut *cr_plane, cr_stride, &CR_MATRIX, CR_POST_BIAS),
        ] {
            let dest = VImageBuffer {
                data: plane.as_mut_ptr() as *mut c_void,
                height,
                width,
                row_bytes: stride,
            };
            let err = unsafe {
                vImageMatrixMultiply_ARGB8888ToPlanar8(
                    &src,
                    &dest,
                    matrix.as_ptr(),
                    DIVISOR,
                    std::ptr::null(),
                    post_bias,
                    K_VIMAGE_NO_FLAGS,
                )
            };
            if err != 0 {
                bail!("vImageMatrixMultiply_ARGB8888ToPlanar8 failed: {err}");
            }
        }
        Ok(())
    }

    pub(super) fn frame_buffer(
        guard: &SessionGuard,
        width: u16,
        height: u16,
        pixel_format: OSType,
    ) -> Result<CVPixelBufferRef> {
        let mut buffer = ptr::null();
        let pool = unsafe { VTCompressionSessionGetPixelBufferPool(guard.session) };
        if !pool.is_null() {
            let status =
                unsafe { CVPixelBufferPoolCreatePixelBuffer(ptr::null(), pool, &mut buffer) };
            if status == 0 && !buffer.is_null() {
                return Ok(buffer);
            }
        }

        let status = unsafe {
            CVPixelBufferCreate(
                ptr::null(),
                width.into(),
                height.into(),
                pixel_format,
                ptr::null(),
                &mut buffer,
            )
        };
        if status != 0 || buffer.is_null() {
            bail!("CVPixelBuffer allocation failed: {status}");
        }
        Ok(buffer)
    }

    #[allow(clippy::too_many_arguments)] // internal FFI helper; grouping into a struct adds no clarity
    pub(super) fn encode_frame(
        guard: &SessionGuard,
        bgra: &[u8],
        width: u16,
        height: u16,
        stride: usize,
        pts: i64,
        fps: u32,
        force_keyframe: bool,
        full_range: bool,
    ) -> Result<()> {
        // Full-range path feeds VT a `420f` (full-range NV12) buffer we fill
        // ourselves; otherwise hand VT BGRA and let it produce video-range YUV.
        let pixel_format = if full_range {
            K_CV_PIXEL_FORMAT_TYPE_420F
        } else {
            K_CV_PIXEL_FORMAT_TYPE_32_BGRA
        };
        let preparation = crate::stats::global().map(|s| (s, std::time::Instant::now()));
        let pbuf = frame_buffer(guard, width, height, pixel_format)?;

        // Pixel buffer ownership: VTCompressionSessionEncodeFrame
        // retains the CVPixelBuffer for the duration of the encode, so
        // we release our reference right after submit. The actual
        // CFRelease lives in the cleanup path below regardless of
        // success/failure so we don't leak on errors.
        let lock_status = unsafe { CVPixelBufferLockBaseAddress(pbuf, 0) };
        if lock_status != 0 {
            unsafe { CFRelease(pbuf) };
            bail!("CVPixelBufferLockBaseAddress failed: {lock_status}");
        }

        let populate_result: Result<()> = (|| unsafe {
            if full_range {
                // Two planes: Y (full size) + interleaved CbCr (half size).
                let y_base = CVPixelBufferGetBaseAddressOfPlane(pbuf, 0) as *mut u8;
                let y_stride = CVPixelBufferGetBytesPerRowOfPlane(pbuf, 0);
                let cbcr_base = CVPixelBufferGetBaseAddressOfPlane(pbuf, 1) as *mut u8;
                let cbcr_stride = CVPixelBufferGetBytesPerRowOfPlane(pbuf, 1);
                if y_base.is_null() || cbcr_base.is_null() {
                    bail!("CVPixelBuffer returned a null NV12 plane");
                }
                let min_cbcr_stride = usize::from(width).div_ceil(2) * 2;
                let cbcr_rows = usize::from(height).div_ceil(2);
                if y_stride < usize::from(width) || cbcr_stride < min_cbcr_stride {
                    bail!(
                        "CVPixelBuffer NV12 stride too small: Y {y_stride}, CbCr {cbcr_stride}, width {width}"
                    );
                }
                let y_plane =
                    std::slice::from_raw_parts_mut(y_base, y_stride * usize::from(height));
                let cbcr_plane = std::slice::from_raw_parts_mut(cbcr_base, cbcr_stride * cbcr_rows);
                // Prefer the vImage (SIMD) path; fall back to the scalar
                // conversion if vImage can't handle this frame (descriptor
                // generation failed, or odd dimensions). Both produce full-range
                // BT.709 NV12, so the fallback is transparent.
                if bgra_to_nv12_full_range_vimage(
                    bgra,
                    stride,
                    width.into(),
                    height.into(),
                    y_plane,
                    y_stride,
                    cbcr_plane,
                    cbcr_stride,
                )
                .is_err()
                {
                    bgra_to_nv12_full_range(
                        bgra,
                        stride,
                        width.into(),
                        height.into(),
                        y_plane,
                        y_stride,
                        cbcr_plane,
                        cbcr_stride,
                    );
                }
            } else {
                let dst = CVPixelBufferGetBaseAddress(pbuf) as *mut u8;
                let dst_stride = CVPixelBufferGetBytesPerRow(pbuf);
                let row_bytes = usize::from(width) * 4;
                if dst.is_null() {
                    bail!("CVPixelBuffer returned a null BGRA base address");
                }
                if dst_stride < row_bytes {
                    bail!(
                        "CVPixelBuffer BGRA stride too small: have {dst_stride}, need {row_bytes}"
                    );
                }
                // CVPixelBuffer may have a different stride than the source
                // (alignment to 64 bytes is common). Copy row by row.
                for row in 0..usize::from(height) {
                    let src_offset = row * stride;
                    let dst_offset = row * dst_stride;
                    ptr::copy_nonoverlapping(
                        bgra.as_ptr().add(src_offset),
                        dst.add(dst_offset),
                        row_bytes,
                    );
                }
            }
            Ok(())
        })();
        let unlock_status = unsafe { CVPixelBufferUnlockBaseAddress(pbuf, 0) };
        if let Err(error) = populate_result {
            unsafe { CFRelease(pbuf) };
            return Err(error);
        }
        if unlock_status != 0 {
            unsafe { CFRelease(pbuf) };
            bail!("CVPixelBufferUnlockBaseAddress failed: {unlock_status}");
        }

        if let Some((stats, started)) = preparation {
            stats.record_encode_preparation(started.elapsed());
        }

        let result = submit_to_vt(guard, pbuf, pts, fps, force_keyframe);
        unsafe { CFRelease(pbuf) };
        result
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) fn encode_yuv420_frame(
        guard: &SessionGuard,
        y: &[u8],
        u: &[u8],
        v: &[u8],
        width: u16,
        height: u16,
        pts: i64,
        fps: u32,
        force_keyframe: bool,
    ) -> Result<()> {
        let width_usize = usize::from(width);
        let height_usize = usize::from(height);
        let half_width = width_usize / 2;
        let half_height = height_usize / 2;

        let pbuf = frame_buffer(guard, width, height, K_CV_PIXEL_FORMAT_TYPE_420F)?;

        let lock_status = unsafe { CVPixelBufferLockBaseAddress(pbuf, 0) };
        if lock_status != 0 {
            unsafe { CFRelease(pbuf) };
            bail!("AVC444 CVPixelBufferLockBaseAddress failed: {lock_status}");
        }

        let populate_result: Result<()> = (|| unsafe {
            let y_base = CVPixelBufferGetBaseAddressOfPlane(pbuf, 0) as *mut u8;
            let y_stride = CVPixelBufferGetBytesPerRowOfPlane(pbuf, 0);
            let cbcr_base = CVPixelBufferGetBaseAddressOfPlane(pbuf, 1) as *mut u8;
            let cbcr_stride = CVPixelBufferGetBytesPerRowOfPlane(pbuf, 1);
            if y_base.is_null() || cbcr_base.is_null() {
                bail!("AVC444 CVPixelBuffer returned a null NV12 plane");
            }
            if y_stride < width_usize || cbcr_stride < width_usize {
                bail!(
                    "AVC444 NV12 stride too small: Y {y_stride}, CbCr {cbcr_stride}, width {width}"
                );
            }
            for row in 0..height_usize {
                ptr::copy_nonoverlapping(
                    y.as_ptr().add(row * width_usize),
                    y_base.add(row * y_stride),
                    width_usize,
                );
            }
            for row in 0..half_height {
                let dst = std::slice::from_raw_parts_mut(
                    cbcr_base.add(row * cbcr_stride),
                    half_width * 2,
                );
                let src_offset = row * half_width;
                let u_row = &u[src_offset..src_offset + half_width];
                let v_row = &v[src_offset..src_offset + half_width];
                let (u_chunks, u_rem) = u_row.as_chunks::<16>();
                let (v_chunks, v_rem) = v_row.as_chunks::<16>();
                let (dst_chunks, _) = dst.as_chunks_mut::<32>();
                for ((uc, vc), dc) in u_chunks
                    .iter()
                    .zip(v_chunks.iter())
                    .zip(dst_chunks.iter_mut())
                {
                    for i in 0..16 {
                        dc[i * 2] = uc[i];
                        dc[i * 2 + 1] = vc[i];
                    }
                }
                let tail_start = u_chunks.len() * 32;
                for (i, (&uv, &vv)) in u_rem.iter().zip(v_rem.iter()).enumerate() {
                    dst[tail_start + i * 2] = uv;
                    dst[tail_start + i * 2 + 1] = vv;
                }
            }
            Ok(())
        })();
        let unlock_status = unsafe { CVPixelBufferUnlockBaseAddress(pbuf, 0) };
        if let Err(error) = populate_result {
            unsafe { CFRelease(pbuf) };
            return Err(error);
        }
        if unlock_status != 0 {
            unsafe { CFRelease(pbuf) };
            bail!("AVC444 CVPixelBufferUnlockBaseAddress failed: {unlock_status}");
        }

        let result = submit_to_vt(guard, pbuf, pts, fps, force_keyframe);
        unsafe { CFRelease(pbuf) };
        result
    }

    /// Hand one pixel buffer to the VT session (async). VT retains `pbuf` for
    /// the encode, so the caller keeps ownership of its own reference.
    pub(super) fn submit_to_vt(
        guard: &SessionGuard,
        pbuf: CVPixelBufferRef,
        pts: i64,
        fps: u32,
        force_keyframe: bool,
    ) -> Result<()> {
        unsafe {
            let presentation = CMTime {
                value: pts,
                timescale: i32::try_from(fps).unwrap_or(30),
                flags: K_CM_TIME_FLAGS_VALID,
                epoch: 0,
            };
            let duration = CMTime {
                value: 1,
                timescale: i32::try_from(fps).unwrap_or(30),
                flags: K_CM_TIME_FLAGS_VALID,
                epoch: 0,
            };
            let frame_props: CFDictionaryRef = if force_keyframe {
                let key = kVTEncodeFrameOptionKey_ForceKeyFrame;
                let value = kCFBooleanTrue;
                CFDictionaryCreate(
                    ptr::null(),
                    &key as *const *const c_void,
                    &value as *const *const c_void,
                    1,
                    &kCFTypeDictionaryKeyCallBacks as *const _ as *const c_void,
                    &kCFTypeDictionaryValueCallBacks as *const _ as *const c_void,
                )
            } else {
                ptr::null()
            };

            let context = &*(guard.output_context as *const OutputContext);
            context.begin(pts);
            let mut info_flags: VTEncodeInfoFlags = 0;
            let encode_status = VTCompressionSessionEncodeFrame(
                guard.session,
                pbuf,
                presentation,
                duration,
                frame_props,
                pts as usize as *mut c_void,
                &mut info_flags,
            );
            if !frame_props.is_null() {
                CFRelease(frame_props);
            }
            if encode_status != 0 {
                context.cancel(pts);
                Err(anyhow!(
                    "VTCompressionSessionEncodeFrame failed: OSStatus {encode_status}"
                ))
            } else {
                if info_flags & 2 != 0 {
                    context.complete(EncodeOutput::Dropped { pts });
                }
                Ok(())
            }
        }
    }

    #[allow(dead_code)] // only reached via Encoder::flush (shutdown / tests)
    pub(super) fn complete_frames(guard: &SessionGuard) -> Result<()> {
        // Passing an invalid CMTime tells VT "complete *all* pending frames".
        // This is the documented sentinel value for "no deadline".
        let invalid = CMTime {
            value: 0,
            timescale: 0,
            flags: 0,
            epoch: 0,
        };
        let status = unsafe { VTCompressionSessionCompleteFrames(guard.session, invalid) };
        if status != 0 {
            bail!("VTCompressionSessionCompleteFrames failed: OSStatus {status}");
        }
        Ok(())
    }

    /// VT output callback. Runs on a VT-internal thread; gets a pointer
    /// back to the `OutputContext` we stashed in
    /// `outputCallbackRefCon`. The Encoder keeps it alive until session
    /// invalidation has finished all callbacks.
    unsafe extern "C" fn output_callback(
        output_callback_ref_con: *mut c_void,
        source_frame_ref_con: *mut c_void,
        status: OSStatus,
        info_flags: VTEncodeInfoFlags,
        sample_buffer: CMSampleBufferRef,
    ) {
        if output_callback_ref_con.is_null() {
            return;
        }
        let context = &*(output_callback_ref_con as *const OutputContext);
        // Opaque integer tag; never dereference sourceFrameRefCon.
        let pts = source_frame_ref_con as usize as i64;
        let result = if status != 0 || sample_buffer.is_null() || info_flags & 2 != 0 {
            Err(anyhow!(
                "VideoToolbox output unavailable: status={status}, flags={info_flags}"
            ))
        } else {
            extract_frame(sample_buffer, context.codec)
        };
        match result {
            Ok(mut frame) => {
                frame.pts = pts;
                context.complete(EncodeOutput::Picture(frame));
            }
            Err(error) => {
                tracing::warn!(
                    ?error,
                    pts,
                    "VideoToolbox dropped a picture; retiring submission and requesting IDR"
                );
                context.complete(EncodeOutput::Dropped { pts });
            }
        }
    }

    unsafe fn extract_frame(sbuf: CMSampleBufferRef, codec: PictureCodec) -> Result<EncodedFrame> {
        let bbuf = CMSampleBufferGetDataBuffer(sbuf);
        if bbuf.is_null() {
            bail!("CMSampleBufferGetDataBuffer returned null");
        }
        let len = CMBlockBufferGetDataLength(bbuf);
        let mut data = vec![0u8; len];
        let copy_status =
            CMBlockBufferCopyDataBytes(bbuf, 0, len, data.as_mut_ptr() as *mut c_void);
        if copy_status != 0 {
            bail!("CMBlockBufferCopyDataBytes failed: {copy_status}");
        }

        // Keyframe = the sample is NOT marked as "NotSync" in the
        // sample-attachments array. Per Apple docs, if the attachments
        // array is missing or empty, the sample is a sync (keyframe).
        let mut is_keyframe = true;
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sbuf, 0);
        if !attachments.is_null() && CFArrayGetCount(attachments) > 0 {
            let dict = CFArrayGetValueAtIndex(attachments, 0) as CFDictionaryRef;
            if !dict.is_null() {
                let not_sync = CFDictionaryGetValue(dict, kCMSampleAttachmentKey_NotSync);
                if !not_sync.is_null() {
                    // A present "NotSync" attachment means this is a
                    // non-keyframe. (Apple's API encodes the negation.)
                    is_keyframe = not_sync != kCFBooleanTrue;
                }
            }
        }

        // SPS/PPS come from the format description on keyframes.
        let mut parameter_sets = Vec::new();
        if is_keyframe {
            let fmt = CMSampleBufferGetFormatDescription(sbuf);
            if !fmt.is_null() {
                // Index 0 = SPS, 1 = PPS for H.264 (per Apple). We pull
                // until we run out, so the code still works if a future
                // SDK exposes more (e.g. SPS-Ext).
                let mut index = 0usize;
                loop {
                    let mut ptr_out: *const u8 = ptr::null();
                    let mut size_out: usize = 0;
                    let mut count_out: usize = 0;
                    let get_parameter_set = if codec == PictureCodec::Hevc420 {
                        CMVideoFormatDescriptionGetHEVCParameterSetAtIndex
                    } else {
                        CMVideoFormatDescriptionGetH264ParameterSetAtIndex
                    };
                    let st = get_parameter_set(
                        fmt,
                        index,
                        &mut ptr_out,
                        &mut size_out,
                        &mut count_out,
                        ptr::null_mut(),
                    );
                    if st != 0 || ptr_out.is_null() || size_out == 0 {
                        break;
                    }
                    let slice = std::slice::from_raw_parts(ptr_out, size_out);
                    // Windows 10 mstsc shows a black screen unless the SPS
                    // states the decode buffering (see h264_sps.rs).
                    parameter_sets.push(
                        if matches!(codec, PictureCodec::Avc420 | PictureCodec::Avc444) {
                            crate::h264_sps::fix_parameter_set(slice)
                        } else {
                            slice.to_vec()
                        },
                    );
                    index += 1;
                    if count_out > 0 && index >= count_out {
                        break;
                    }
                }
            }
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sbuf).value;
        Ok(EncodedFrame {
            data,
            is_keyframe,
            pts,
            parameter_sets,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Round-trip sanity test. Creates a session, encodes a single
    /// solid-color BGRA frame, drains the channel, and asserts that
    /// the first emitted frame is a keyframe carrying SPS+PPS. Doesn't
    /// validate the bitstream content beyond "non-empty" — that needs
    /// a real H.264 decoder, which is overkill for the scaffold.
    #[test]
    fn nv12_full_range_black_and_white() {
        use super::ffi::bgra_to_nv12_full_range;
        // 2x2 frame; fill solid black, then solid white. Full-range luma should
        // hit the extremes (0 / 255) — the whole point of full-range vs the
        // 16/235 video-range floors/ceilings that wash out on mstsc.
        let w = 2usize;
        let h = 2usize;
        let stride = w * 4;
        let mut y = vec![0u8; w * h];
        let mut cbcr = vec![0u8; w]; // one 2x2 chroma sample = 2 bytes
                                     // Black (B=G=R=0).
        let black = vec![0u8; stride * h];
        bgra_to_nv12_full_range(&black, stride, w, h, &mut y, w, &mut cbcr, w);
        assert!(
            y.iter().all(|&v| v == 0),
            "full-range black luma should be 0"
        );
        assert_eq!((cbcr[0], cbcr[1]), (128, 128), "neutral chroma");
        // White (B=G=R=255).
        let white = vec![0xFFu8; stride * h];
        bgra_to_nv12_full_range(&white, stride, w, h, &mut y, w, &mut cbcr, w);
        assert!(
            y.iter().all(|&v| v == 255),
            "full-range white luma should be 255 (video-range would cap at 235)"
        );
        assert_eq!((cbcr[0], cbcr[1]), (128, 128), "neutral chroma");
    }

    /// The vImage path must produce the same full-range BT.709 NV12 as the
    /// scalar reference (validates the FFI wiring, the BGRA->ARGB permute, and
    /// the full-range matrix/range). Solid colors so 4:2:0 subsampling is exact
    /// regardless of vImage's downsample filter, isolating the color math.
    #[test]
    fn vimage_matches_scalar_full_range() {
        use super::ffi::{bgra_to_nv12_full_range, bgra_to_nv12_full_range_vimage};
        // BGRA byte order [B, G, R, A]. A red channel swap (bad permute) would
        // diverge here on the pure-red / pure-blue cases.
        let colors: [[u8; 4]; 6] = [
            [0, 0, 0, 255],       // black
            [255, 255, 255, 255], // white
            [0, 0, 255, 255],     // red
            [0, 255, 0, 255],     // green
            [255, 0, 0, 255],     // blue
            [128, 128, 128, 255], // gray
        ];
        let (w, h) = (4usize, 4usize);
        let stride = w * 4;
        for c in colors {
            let mut bgra = vec![0u8; stride * h];
            for px in bgra.as_chunks_mut::<4>().0 {
                px.copy_from_slice(&c);
            }
            let (mut y_s, mut cbcr_s) = (vec![0u8; w * h], vec![0u8; w * (h / 2)]);
            let (mut y_v, mut cbcr_v) = (vec![0u8; w * h], vec![0u8; w * (h / 2)]);
            bgra_to_nv12_full_range(&bgra, stride, w, h, &mut y_s, w, &mut cbcr_s, w);
            bgra_to_nv12_full_range_vimage(&bgra, stride, w, h, &mut y_v, w, &mut cbcr_v, w)
                .expect("vImage conversion should succeed");
            let near = |a: u8, b: u8| (i32::from(a) - i32::from(b)).abs() <= 3;
            assert!(
                near(y_s[0], y_v[0]),
                "Y mismatch {c:?}: {} vs {}",
                y_s[0],
                y_v[0]
            );
            assert!(
                near(cbcr_s[0], cbcr_v[0]),
                "Cb mismatch {c:?}: {} vs {}",
                cbcr_s[0],
                cbcr_v[0]
            );
            assert!(
                near(cbcr_s[1], cbcr_v[1]),
                "Cr mismatch {c:?}: {} vs {}",
                cbcr_s[1],
                cbcr_v[1]
            );
        }
    }

    /// The NV12 capture mode's legacy fallback converts back to BGRA; it must
    /// invert the encoder's conversion. BGRA -> NV12 -> BGRA on solid colours
    /// (4:2:0 exact) lands within rounding of the original, which also pins the
    /// output byte order (a swapped permute turns red into blue here).
    #[test]
    fn nv12_to_bgra_inverts_the_encoder_conversion() {
        use super::ffi::bgra_to_nv12_full_range_vimage;
        let colors: [[u8; 4]; 7] = [
            [0, 0, 0, 255],
            [255, 255, 255, 255],
            [0, 0, 255, 255],
            [0, 255, 0, 255],
            [255, 0, 0, 255],
            [128, 128, 128, 255],
            [30, 140, 220, 255],
        ];
        let (w, h) = (6usize, 4usize);
        let stride = w * 4;
        for c in colors {
            let mut bgra = vec![0u8; stride * h];
            for px in bgra.as_chunks_mut::<4>().0 {
                px.copy_from_slice(&c);
            }
            let (mut y, mut cbcr) = (vec![0u8; w * h], vec![0u8; w * (h / 2)]);
            bgra_to_nv12_full_range_vimage(&bgra, stride, w, h, &mut y, w, &mut cbcr, w)
                .expect("forward conversion");
            let mut back = Vec::new();
            nv12_full_range_to_bgra(&y, w, &cbcr, w, w, h, &mut back).expect("inverse conversion");
            assert_eq!(back.len(), stride * h);
            for px in back.as_chunks::<4>().0 {
                for ch in 0..3 {
                    let d = (i32::from(px[ch]) - i32::from(c[ch])).abs();
                    assert!(d <= 3, "channel {ch} of {c:?} came back as {px:?}");
                }
                assert_eq!(px[3], 255, "opaque alpha");
            }
        }
    }

    /// Microbenchmark: scalar vs vImage BGRA->full-range-NV12. Ignored by
    /// default; run in RELEASE (debug is ~10x slower and misleading):
    ///   cargo test --release bench_nv12_full_range -- --ignored --nocapture
    #[test]
    #[ignore = "benchmark; run with --release -- --ignored --nocapture"]
    fn bench_nv12_full_range() {
        use super::ffi::{bgra_to_nv12_full_range, bgra_to_nv12_full_range_vimage};
        use std::hint::black_box;
        use std::time::{Duration, Instant};

        fn time_ms(mut f: impl FnMut()) -> f64 {
            for _ in 0..5 {
                f();
            }
            let mut iters = 0u64;
            let t = Instant::now();
            while t.elapsed() < Duration::from_millis(400) {
                f();
                iters += 1;
            }
            t.elapsed().as_secs_f64() * 1000.0 / iters as f64
        }

        println!("\nBGRA->NV12 (full-range BT.709) ms/frame, single thread");
        println!(
            "{:>26}  {:>12}  {:>12}  {:>8}",
            "resolution", "scalar ms", "vImage ms", "speedup"
        );
        for &(w, h, label) in &[
            (1470usize, 956usize, "1470x956 (Air native)"),
            (1920, 1080, "1920x1080"),
            (2560, 1440, "2560x1440"),
            (3840, 2160, "3840x2160 (4K)"),
        ] {
            let stride = w * 4;
            let bgra = vec![0x80u8; stride * h];
            let mut y = vec![0u8; w * h];
            let mut cbcr = vec![0u8; w * (h / 2)];

            let scalar_ms = time_ms(|| {
                bgra_to_nv12_full_range(black_box(&bgra), stride, w, h, &mut y, w, &mut cbcr, w);
            });
            let vimage_ms = time_ms(|| {
                let _ = bgra_to_nv12_full_range_vimage(
                    black_box(&bgra),
                    stride,
                    w,
                    h,
                    &mut y,
                    w,
                    &mut cbcr,
                    w,
                );
            });
            black_box(y[0]);
            black_box(cbcr[0]);
            println!(
                "{label:>26}  {scalar_ms:12.3}  {vimage_ms:12.3}  {:7.1}x",
                scalar_ms / vimage_ms
            );
        }
    }

    /// Microbenchmark for AVC444 scoping: BGRA -> full-resolution YUV444 planar
    /// (Option A's per-frame conversion). Compares scalar reference, the
    /// 3 x vImageMatrixMultiply_ARGB8888ToPlanar8 path, AND the current
    /// production NV12 vImage path so the AVC444 overhead is directly visible.
    /// Ignored by default; run in RELEASE:
    ///   cargo test --release bench_yuv444_full_range -- --ignored --nocapture
    #[test]
    #[ignore = "benchmark; run with --release -- --ignored --nocapture"]
    fn bench_yuv444_full_range() {
        use super::ffi::{
            bgra_to_nv12_full_range_vimage, bgra_to_yuv444_planar_scalar,
            bgra_to_yuv444_planar_vimage,
        };
        use std::hint::black_box;
        use std::time::{Duration, Instant};

        fn time_ms(mut f: impl FnMut()) -> f64 {
            for _ in 0..5 {
                f();
            }
            let mut iters = 0u64;
            let t = Instant::now();
            while t.elapsed() < Duration::from_millis(400) {
                f();
                iters += 1;
            }
            t.elapsed().as_secs_f64() * 1000.0 / iters as f64
        }

        println!("\nBGRA conversion ms/frame, single thread (lower = better)");
        println!(
            "{:>26}  {:>10}  {:>10}  {:>10}  {:>10}",
            "resolution", "NV12 vIm", "Y444 vIm", "Y444 scal", "v444/NV12"
        );
        for &(w, h, label) in &[
            (1470usize, 956usize, "1470x956 (Air native)"),
            (1920, 1080, "1920x1080"),
            (1920, 1088, "1920x1088 (16-pad)"),
            (2560, 1440, "2560x1440"),
            (3840, 2160, "3840x2160 (4K)"),
        ] {
            let stride = w * 4;
            let bgra = vec![0x80u8; stride * h];
            let mut y = vec![0u8; w * h];
            let mut cb = vec![0u8; w * h];
            let mut cr = vec![0u8; w * h];
            let mut cbcr = vec![0u8; w * (h / 2)];

            let nv12_vim_ms = time_ms(|| {
                let _ = bgra_to_nv12_full_range_vimage(
                    black_box(&bgra),
                    stride,
                    w,
                    h,
                    &mut y,
                    w,
                    &mut cbcr,
                    w,
                );
            });
            let y444_vim_ms = time_ms(|| {
                let _ = bgra_to_yuv444_planar_vimage(
                    black_box(&bgra),
                    stride,
                    w,
                    h,
                    &mut y,
                    w,
                    &mut cb,
                    w,
                    &mut cr,
                    w,
                );
            });
            let y444_scal_ms = time_ms(|| {
                bgra_to_yuv444_planar_scalar(
                    black_box(&bgra),
                    stride,
                    w,
                    h,
                    &mut y,
                    w,
                    &mut cb,
                    w,
                    &mut cr,
                    w,
                );
            });
            black_box(y[0]);
            black_box(cb[0]);
            black_box(cr[0]);
            black_box(cbcr[0]);
            println!(
                "{label:>26}  {nv12_vim_ms:10.3}  {y444_vim_ms:10.3}  {y444_scal_ms:10.3}  {:9.2}x",
                y444_vim_ms / nv12_vim_ms
            );
        }
    }

    /// AVC444 scoping: does VideoToolbox actually run two concurrent
    /// `VTCompressionSession`s in parallel on the dedicated hardware encoder,
    /// or does it serialize them at the hardware-block level? Submits N frames
    /// to one session as a baseline, then N frames to each of two sessions
    /// concurrently. Reports throughput ratio.
    ///
    /// Interpretation:
    ///   ratio ≈ 1.0  → VT serializes (AVC444 effectively doubles encode time
    ///                  per output frame; total per-frame budget tightens)
    ///   ratio ≈ 2.0  → VT parallelizes (AVC444 has no extra encode latency
    ///                  beyond the conversion overhead measured above)
    ///   1.0 < x < 2.0 → partial overlap (some pipeline stages share)
    ///
    /// Ignored by default; run in RELEASE:
    ///   cargo test --release bench_dual_vt_sessions -- --ignored --nocapture
    #[test]
    #[ignore = "benchmark; run with --release -- --ignored --nocapture"]
    fn bench_dual_vt_sessions() {
        use std::hint::black_box;
        use std::time::Instant;

        const W: u16 = 1920;
        const H: u16 = 1088;
        const FPS: u32 = 60;
        const BITRATE_BPS: u32 = 6_000_000;
        const KEYFRAME_S: f32 = 2.0;
        const N_FRAMES: usize = 60;

        let stride = usize::from(W) * 4;
        // Diagonal gradient — non-uniform content so the encoder actually does
        // motion-estimation work instead of short-circuiting on flat samples.
        let mut frame = vec![0u8; stride * usize::from(H)];
        for y in 0..usize::from(H) {
            for x in 0..usize::from(W) {
                let p = &mut frame[y * stride + x * 4..][..4];
                p[0] = ((x + y) & 0xff) as u8; // B
                p[1] = ((x ^ y) & 0xff) as u8; // G
                p[2] = ((x.wrapping_mul(7) + y) & 0xff) as u8; // R
                p[3] = 0xff;
            }
        }

        let drive_one = |enc: &mut Encoder| {
            for i in 0..N_FRAMES {
                enc.encode_bgra(black_box(&frame), stride, i == 0).unwrap();
            }
            let _ = enc.flush().unwrap();
        };

        // Warm up VT (first session boot is expensive; we don't want it skewing
        // the baseline).
        {
            let mut warm = Encoder::new(W, H, FPS, BITRATE_BPS, KEYFRAME_S).unwrap();
            drive_one(&mut warm);
        }

        // Baseline: single session, N frames.
        let mut e1 = Encoder::new(W, H, FPS, BITRATE_BPS, KEYFRAME_S).unwrap();
        let t = Instant::now();
        drive_one(&mut e1);
        let t_single = t.elapsed();

        // Dual: two sessions, N frames each, submissions interleaved, then both
        // flushed. If VT parallelizes, e_b's frames overlap with e_a's flush
        // wait and the second flush returns nearly instantly.
        let mut e_a = Encoder::new(W, H, FPS, BITRATE_BPS, KEYFRAME_S).unwrap();
        let mut e_b = Encoder::new(W, H, FPS, BITRATE_BPS, KEYFRAME_S).unwrap();
        let t = Instant::now();
        for i in 0..N_FRAMES {
            e_a.encode_bgra(black_box(&frame), stride, i == 0).unwrap();
            e_b.encode_bgra(black_box(&frame), stride, i == 0).unwrap();
        }
        let _ = e_a.flush().unwrap();
        let _ = e_b.flush().unwrap();
        let t_dual = t.elapsed();

        let single_fps = N_FRAMES as f64 / t_single.as_secs_f64();
        let dual_fps = (2 * N_FRAMES) as f64 / t_dual.as_secs_f64();
        let ratio = dual_fps / single_fps;

        println!("\nDual VTCompressionSession parallelism ({W}x{H}, {N_FRAMES} frames, {FPS}fps target, {} Mbps):", BITRATE_BPS / 1_000_000);
        println!(
            "  single session:  {:7.1} ms total → {:6.1} fps ({:5.2} ms/frame)",
            t_single.as_secs_f64() * 1000.0,
            single_fps,
            t_single.as_secs_f64() * 1000.0 / N_FRAMES as f64,
        );
        println!(
            "  dual sessions:   {:7.1} ms total → {:6.1} fps ({:5.2} ms/frame each, 2x frames)",
            t_dual.as_secs_f64() * 1000.0,
            dual_fps,
            t_dual.as_secs_f64() * 1000.0 / (2 * N_FRAMES) as f64,
        );
        println!(
            "  parallelism ratio: {ratio:.2}x  (1.0 = VT serializes; 2.0 = perfect parallelism)",
        );
    }

    /// Sanity check: vImage YUV444 matrix output must match the scalar
    /// reference on solid-color frames. Validates the Q14 matrix coefficients
    /// and BGRA byte-order assumption before we trust the benchmark numbers.
    #[test]
    fn vimage_yuv444_matches_scalar() {
        use super::ffi::{bgra_to_yuv444_planar_scalar, bgra_to_yuv444_planar_vimage};
        let colors: [[u8; 4]; 6] = [
            [0, 0, 0, 255],
            [255, 255, 255, 255],
            [0, 0, 255, 255],
            [0, 255, 0, 255],
            [255, 0, 0, 255],
            [128, 128, 128, 255],
        ];
        let (w, h) = (4usize, 4usize);
        let stride = w * 4;
        for c in colors {
            let mut bgra = vec![0u8; stride * h];
            for px in bgra.as_chunks_mut::<4>().0 {
                px.copy_from_slice(&c);
            }
            let mut y_s = vec![0u8; w * h];
            let mut cb_s = vec![0u8; w * h];
            let mut cr_s = vec![0u8; w * h];
            let mut y_v = vec![0u8; w * h];
            let mut cb_v = vec![0u8; w * h];
            let mut cr_v = vec![0u8; w * h];
            bgra_to_yuv444_planar_scalar(
                &bgra, stride, w, h, &mut y_s, w, &mut cb_s, w, &mut cr_s, w,
            );
            bgra_to_yuv444_planar_vimage(
                &bgra, stride, w, h, &mut y_v, w, &mut cb_v, w, &mut cr_v, w,
            )
            .expect("vImage YUV444 conversion should succeed");
            let near = |a: u8, b: u8| (i32::from(a) - i32::from(b)).abs() <= 3;
            assert!(
                near(y_s[0], y_v[0]),
                "Y mismatch {c:?}: {} vs {}",
                y_s[0],
                y_v[0]
            );
            assert!(
                near(cb_s[0], cb_v[0]),
                "Cb mismatch {c:?}: {} vs {}",
                cb_s[0],
                cb_v[0]
            );
            assert!(
                near(cr_s[0], cr_v[0]),
                "Cr mismatch {c:?}: {} vs {}",
                cr_s[0],
                cr_v[0]
            );
        }
    }

    #[test]
    fn encodes_a_keyframe() -> Result<()> {
        let w: u16 = 320;
        let h: u16 = 240;
        let stride = usize::from(w) * 4;
        let mut frame = vec![0u8; stride * usize::from(h)];
        for px in frame.as_chunks_mut::<4>().0 {
            px[0] = 0x33; // B
            px[1] = 0x77; // G
            px[2] = 0xcc; // R
            px[3] = 0xff; // A
        }

        let mut enc = Encoder::new(w, h, 30, 4_000_000, 5.0)?;
        enc.encode_bgra(&frame, stride, false)?;
        let frames = enc.flush()?;
        assert!(!frames.is_empty(), "expected at least one encoded frame");
        let first = &frames[0];
        assert!(first.is_keyframe, "first frame should be a keyframe");
        assert!(
            !first.data.is_empty(),
            "encoded payload should be non-empty"
        );
        assert!(
            !first.parameter_sets.is_empty(),
            "keyframe should carry SPS/PPS parameter sets"
        );
        Ok(())
    }

    #[test]
    fn keyframe_due_every_interval_frames() {
        // Interval 6: due once 6 frames (counting the last keyframe) are out.
        assert!(!keyframe_due(1, 6));
        assert!(!keyframe_due(5, 6));
        assert!(keyframe_due(6, 6));
        assert!(keyframe_due(7, 6));
        // A zero interval is treated as 1: every frame.
        assert!(keyframe_due(1, 0));
    }

    /// Encode `n` distinct frames and return which of them came out as
    /// keyframes (indices within this batch).
    fn keyframe_positions(enc: &mut Encoder, first: u32, n: u32) -> Result<Vec<u32>> {
        let (w, h) = (enc.width, enc.height);
        let stride = usize::from(w) * 4;
        let mut out = Vec::new();
        for f in first..first + n {
            let mut frame = vec![0u8; stride * usize::from(h)];
            for (i, px) in frame.as_chunks_mut::<4>().0.iter_mut().enumerate() {
                px[0] = ((i as u32 + f * 7) % 251) as u8;
                px[1] = (f * 13 % 255) as u8;
                px[2] = 0x40;
                px[3] = 0xff;
            }
            enc.encode_bgra(&frame, stride, false)?;
            for fr in enc.flush()? {
                if fr.is_keyframe {
                    out.push(f - first);
                }
            }
        }
        Ok(out)
    }

    /// THE 2026-11-13 BUG: VideoToolbox ignores a mid-session change to
    /// `MaxKeyFrameInterval`, so the adaptive controller's keyframe backoff
    /// did nothing. The encoder now schedules keyframes itself, so stretching
    /// the interval stops them and restoring it brings them back at once.
    #[test]
    fn the_keyframe_interval_can_be_changed_mid_session() -> Result<()> {
        let mut enc = Encoder::new(320, 240, 30, 2_000_000, 0.2)?; // 6 frames
        assert_eq!(keyframe_positions(&mut enc, 0, 18)?, vec![0, 6, 12]);

        enc.set_keyframe_interval(36_000); // the backoff's stretch
        assert_eq!(keyframe_positions(&mut enc, 18, 30)?, Vec::<u32>::new());

        enc.set_keyframe_interval(6); // restored: overdue, so at once
        assert_eq!(keyframe_positions(&mut enc, 48, 13)?, vec![0, 6, 12]);
        Ok(())
    }
}

#[cfg(test)]
fn prepared_nv12(encoder: &Encoder, bgra: &[u8]) -> Result<screencapturekit::cv::CVPixelBuffer> {
    use screencapturekit::cv::{CVPixelBuffer, CVPixelBufferLockFlags};

    let width = usize::from(encoder.width);
    let height = usize::from(encoder.height);
    let buffer = ffi::frame_buffer(
        &encoder.inner,
        encoder.width,
        encoder.height,
        ffi::K_CV_PIXEL_FORMAT_TYPE_420F,
    )?;
    // Adopt the +1 reference returned by the pool or Core Video allocation.
    let buffer = CVPixelBuffer::from_raw(buffer.cast_mut()).expect("non-null CVPixelBuffer");
    let mut lock = buffer
        .lock(CVPixelBufferLockFlags::NONE)
        .map_err(|error| anyhow!("locking NV12 fixture: {error}"))?;
    let y_stride = lock.bytes_per_row_of_plane(0);
    let uv_stride = lock.bytes_per_row_of_plane(1);
    let y = lock.base_address_of_plane_mut(0).expect("Y plane");
    let uv = lock.base_address_of_plane_mut(1).expect("UV plane");
    // SAFETY: the read/write lock holds two separate planes for these sizes.
    let y_plane = unsafe { std::slice::from_raw_parts_mut(y, y_stride * height) };
    let uv_plane = unsafe { std::slice::from_raw_parts_mut(uv, uv_stride * (height / 2)) };
    ffi::bgra_to_nv12_full_range_vimage(
        bgra,
        width * 4,
        width,
        height,
        y_plane,
        y_stride,
        uv_plane,
        uv_stride,
    )?;
    drop(lock);
    Ok(buffer)
}

#[cfg(test)]
mod version_comparison {
    use super::{prepared_nv12, EncodeOutput, Encoder, EncoderProfile, PictureCodec};
    use std::collections::VecDeque;
    use std::time::{Duration, Instant};

    fn motion_fixture(width: usize, height: usize) -> Vec<Vec<u8>> {
        (0..4)
            .map(|phase| {
                let mut frame = vec![0; width * height * 4];
                for (index, pixel) in frame.as_chunks_mut::<4>().0.iter_mut().enumerate() {
                    let x = index % width;
                    let y = index / width + phase * 13;
                    pixel.copy_from_slice(&[
                        (x ^ y) as u8,
                        (x + y / 4) as u8,
                        ((x / 16 + y / 12) % 2 * 200) as u8,
                        255,
                    ]);
                }
                frame
            })
            .collect()
    }

    // Identical workload for the baseline and the integration candidate.
    // Measures the CPU/VideoToolbox path without the RDP transport or a client.
    #[test]
    #[ignore = "requires the macOS hardware encoder; run in release mode"]
    fn bench_avc420_1080p_and_4k() -> anyhow::Result<()> {
        const WARMUP: usize = 12;
        const FRAMES: usize = 120;
        for (width, height, bitrate) in [(1920_u16, 1080_u16, 35_000_000), (3840, 2160, 60_000_000)]
        {
            let stride = usize::from(width) * 4;
            let frames = motion_fixture(width.into(), height.into());
            for direct_nv12 in [false, true] {
                let mut encoder = Encoder::new(width, height, 60, bitrate, 2.0)?;
                // Prepare the same pixels outside the timer, as ScreenCaptureKit
                // does for direct NV12 input in a desktop session.
                let nv12_frames = if direct_nv12 {
                    frames
                        .iter()
                        .map(|frame| prepared_nv12(&encoder, frame))
                        .collect::<anyhow::Result<Vec<_>>>()?
                } else {
                    Vec::new()
                };
                let outputs = encoder.take_receiver().expect("encoder output receiver");
                let mut times = Vec::with_capacity(FRAMES);
                let mut pictures = 0;
                for index in 0..(WARMUP + FRAMES) {
                    let frame_index = index % frames.len();
                    let started = Instant::now();
                    if direct_nv12 {
                        encoder.encode_pixel_buffer(&nv12_frames[frame_index], false)?;
                    } else {
                        encoder.encode_bgra(&frames[frame_index], stride, false)?;
                    }
                    let outcome = outputs.recv_timeout(Duration::from_secs(3))?;
                    if index >= WARMUP {
                        times.push(started.elapsed().as_secs_f64() * 1_000.0);
                        pictures += usize::from(matches!(outcome, EncodeOutput::Picture(_)));
                    }
                }
                times.sort_by(f64::total_cmp);
                let input = if direct_nv12 { "NV12" } else { "BGRA" };
                println!(
                    "AVC420 {input} {width}x{height}: {pictures}/{FRAMES} pictures, median {:.2} ms, p95 {:.2} ms",
                    times[FRAMES / 2],
                    times[(FRAMES * 95).div_ceil(100) - 1],
                );
                assert_eq!(pictures, FRAMES, "the hardware encoder dropped pictures");
            }
        }
        Ok(())
    }

    #[test]
    #[ignore = "requires a VideoToolbox encoder that supports H.264 Main Profile"]
    fn avc420_main_profile_preserves_explicit_idrs_and_picture_order() -> anyhow::Result<()> {
        let mut encoder = Encoder::new_with_profile(
            320,
            240,
            60,
            2_000_000,
            10.0,
            PictureCodec::Avc420,
            EncoderProfile::AvcMain,
        )?;
        let frame = prepared_nv12(&encoder, &vec![90; 320 * 240 * 4])?;
        let mut keyframes = Vec::new();
        for index in 0..8 {
            encoder.encode_pixel_buffer(&frame, index == 4)?;
            let output = encoder.flush()?;
            assert_eq!(output.len(), 1);
            assert_eq!(output[0].pts, index);
            if output[0].is_keyframe {
                keyframes.push(index);
                let sps = output[0]
                    .parameter_sets
                    .iter()
                    .find(|nal| nal.len() >= 2 && nal[0] & 0x1f == 7)
                    .expect("SPS for each keyframe");
                assert_eq!(sps[1], 77, "Main Profile SPS");
            }
        }
        assert_eq!(keyframes, [0, 4]);
        Ok(())
    }

    #[test]
    fn nv12_honors_periodic_and_forced_keyframes() -> anyhow::Result<()> {
        let mut encoder = Encoder::new(320, 240, 30, 2_000_000, 0.1)?;
        let frame = prepared_nv12(&encoder, &vec![90; 320 * 240 * 4])?;
        let mut keyframes = Vec::new();
        for index in 0..13 {
            if index == 5 {
                encoder.set_keyframe_interval(100);
            }
            if index == 9 {
                encoder.set_keyframe_interval(2);
            }
            encoder.encode_pixel_buffer(&frame, index == 7)?;
            for output in encoder.flush()? {
                if output.is_keyframe {
                    keyframes.push(output.pts);
                }
            }
        }
        assert_eq!(keyframes, [0, 3, 7, 9, 11]);
        Ok(())
    }

    #[test]
    #[ignore = "requires the macOS hardware encoder; run in release mode"]
    fn bench_4k_at_50_and_60hz_with_bounded_encoder_queue() -> anyhow::Result<()> {
        const WIDTH: usize = 3840;
        const HEIGHT: usize = 2160;
        const SECONDS: u32 = 3;

        let frames = motion_fixture(WIDTH, HEIGHT);

        for (fps, direct_nv12, depth) in [
            (60, false, 1),
            (60, true, 1),
            (60, true, 2),
            (60, true, 3),
            (50, true, 2),
        ] {
            let captures = SECONDS * fps;
            let tick_interval = Duration::from_nanos(1_000_000_000 / u64::from(fps));
            let mut encoder = Encoder::new(WIDTH as u16, HEIGHT as u16, fps, 60_000_000, 2.0)?;
            let nv12 = if direct_nv12 {
                frames
                    .iter()
                    .map(|frame| prepared_nv12(&encoder, frame))
                    .collect::<anyhow::Result<Vec<_>>>()?
            } else {
                Vec::new()
            };
            let submit = |encoder: &mut Encoder, index: usize| {
                if direct_nv12 {
                    encoder.encode_pixel_buffer(&nv12[index], false)
                } else {
                    encoder.encode_bgra(&frames[index], WIDTH * 4, false)
                }
            };
            submit(&mut encoder, 0)?;
            anyhow::ensure!(encoder.flush()?.len() == 1, "warmup picture missing");
            let outputs = encoder.take_receiver().expect("encoder output receiver");
            let start = Instant::now();
            let mut in_flight = VecDeque::<Instant>::new();
            let mut latency = Vec::new();
            let mut skips = 0;
            let mut drops = 0;
            for tick in 0..captures {
                let capture_at = start + tick_interval * tick;
                while !in_flight.is_empty() {
                    match outputs.recv_timeout(capture_at.saturating_duration_since(Instant::now()))
                    {
                        Ok(outcome) => {
                            let submitted_at = in_flight.pop_front().unwrap();
                            match outcome {
                                EncodeOutput::Picture(_) => {
                                    latency.push(submitted_at.elapsed().as_secs_f64() * 1_000.0);
                                }
                                EncodeOutput::Dropped { .. } => drops += 1,
                            }
                        }
                        Err(std::sync::mpsc::RecvTimeoutError::Timeout) => break,
                        Err(error) => return Err(error.into()),
                    }
                }
                std::thread::sleep(capture_at.saturating_duration_since(Instant::now()));
                if in_flight.len() < depth {
                    in_flight.push_back(Instant::now());
                    submit(&mut encoder, tick as usize % frames.len())?;
                } else {
                    skips += 1;
                }
            }
            while let Some(submitted_at) = in_flight.pop_front() {
                match outputs.recv_timeout(Duration::from_secs(3))? {
                    EncodeOutput::Picture(_) => {
                        latency.push(submitted_at.elapsed().as_secs_f64() * 1_000.0);
                    }
                    EncodeOutput::Dropped { .. } => drops += 1,
                }
            }
            anyhow::ensure!(!latency.is_empty(), "no pictures encoded");
            latency.sort_by(f64::total_cmp);
            let p95 = latency[(latency.len() * 95).div_ceil(100) - 1];
            let input = if direct_nv12 { "NV12" } else { "BGRA" };
            println!(
                "4K{fps} {input}, depth {depth}: {}/{} pictures ({:.1} fps), {skips} capture skips, {drops} encoder drops, p95 {p95:.2} ms",
                latency.len(),
                captures,
                latency.len() as f64 / (captures * tick_interval).as_secs_f64(),
            );
            assert_eq!(latency.len() as u32 + skips + drops, captures);
        }
        Ok(())
    }

    #[test]
    fn avc444_scratch_pads_aux_y_with_neutral_chroma() -> anyhow::Result<()> {
        // Non-16-aligned height (20 -> 32): padding rows in aux_y store chroma
        // samples and must stay centered at 128 rather than 0.
        let (w, h) = (32u16, 20u16);
        let mut scratch = crate::videotoolbox::Avc444Scratch::new(w, h)?;
        let bgra = vec![0u8; usize::from(w) * usize::from(h) * 4];
        scratch.prepare(&bgra, usize::from(w) * 4, usize::from(w), usize::from(h))?;
        assert!(
            scratch.aux_y.iter().all(|&v| v == 128),
            "black input + macroblock padding should leave all aux_y chroma samples at neutral 128"
        );
        Ok(())
    }
}

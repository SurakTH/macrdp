//! Windows→Mac file clipboard download + NSPasteboard publication.
//!
//! Originally tried via `NSFilePromiseProvider` so Finder could lazy-fetch
//! on paste, but Finder's Cmd-V does NOT invoke `NSFilePromiseReceiver`
//! (it's a drag-and-drop-only path); paste reads `NSPasteboardTypeFileURL`
//! directly and beeps when the URL is missing. So we eagerly download the
//! file bytes to a per-paste temp directory in `/tmp` the moment Windows
//! announces the copy, then publish the temp paths as real file URLs on
//! the pasteboard. Finder's paste then does a normal `cp` from /tmp to
//! the destination.
//!
//! Trade-offs vs. the promise approach:
//! - Network + disk happen eagerly even if the user never pastes. Cost is
//!   bounded by the cap in `clipboard.rs::MAX_INCOMING_PAYLOAD` analog
//!   (we don't enforce one yet — Phase 3 should add it).
//! - Finder paste is instantaneous once the temp file exists.
//! - Temp files outlive the paste; we clean them up on the next remote
//!   copy and on process exit. Stale files in `/tmp` are fine until then.
//!
//! Threading: download tasks run on the tokio runtime captured at
//! `on_remote_file_list` time. The `cocoa` helper in this module writes
//! to NSPasteboard from whichever thread the calling task is on —
//! NSPasteboard's API is documented thread-safe.

#![cfg(target_os = "macos")]

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicI64, AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use ironrdp_cliprdr::backend::ClipboardMessage;
use ironrdp_cliprdr::pdu::{FileContentsFlags, FileContentsRequest, FileContentsResponse};
use ironrdp_server::ServerEvent;
use objc2::rc::Retained;
use objc2::runtime::ProtocolObject;
use objc2_foundation::{NSArray, NSString, NSURL};
use tokio::sync::{mpsc, oneshot};
use tracing::{debug, info, warn};

/// Per-RANGE request size for the eager path. 1 MiB matches what mstsc
/// itself asks for when fetching files from us in the Mac→Windows
/// direction. Larger chunks (we tried 4 MiB) appeared to flood the SVC
/// channel and starve the display/audio path — the connection felt
/// unresponsive while a big download ran.
pub const EAGER_CHUNK_SIZE: u32 = 1024 * 1024;

/// Per-RANGE request size for the lazy path. 128 KiB combined with
/// `LAZY_PARALLEL_CHUNKS = 1` (serial fetch) keeps peak inbound
/// in-flight at 128 KiB. We tried bumping back to 256 KiB / 2 (peak
/// 512 KiB) after the `dispatch_audio` carve-out — paste was faster
/// (~73 s vs ~89 s for 500 MB) but TCP send-buffer pressure at that
/// in-flight level introduced a ~10 s audio/video stall near the end
/// of large pastes. The carve-out fixed the per-connection `Mutex<Self>`
/// contention, but at higher inbound bandwidth the bottleneck moved
/// down to the shared `SharedWriter` / kernel TCP send buffer itself.
/// Throughput tradeoff (~16 s slower for a 500 MB paste) is small
/// compared to the audio quality gain. If you want to revisit, see
/// option D in the audio-sync notes — splitting display writes from
/// audio at the SharedWriter level, or kernel send-buffer tuning.
pub const LAZY_CHUNK_SIZE: u32 = 128 * 1024;

/// Number of in-flight `FileContentsRequest` PDUs for the eager flow.
/// 8 × `EAGER_CHUNK_SIZE` of pending response data is enough to keep the
/// cliprdr round-trip pipelined on a LAN without head-of-line-blocking
/// other static virtual channels.
pub const EAGER_PARALLEL_CHUNKS: usize = 8;

/// Number of in-flight `FileContentsRequest` PDUs for the lazy flow.
/// Serial (1) — the lazy path runs *while the user is interacting*
/// (paste-time). Combined with `LAZY_CHUNK_SIZE = 128 KiB`, peak
/// inbound in-flight is 128 KiB. The `dispatch_audio` carve-out in
/// ironrdp-server fixed the per-connection `Mutex<Self>`
/// contention; at 2-in-flight 256 KiB we found TCP send-buffer
/// pressure introduces audio/video stalls. Serial fetch keeps inbound
/// pressure low enough that the shared writer / kernel buffer isn't
/// the bottleneck.
pub const LAZY_PARALLEL_CHUNKS: usize = 1;

/// Shared event sender used by both the cliprdr backend (for ack PDUs) and
/// any eager-download task.
pub type EventSender = Arc<Mutex<Option<mpsc::UnboundedSender<ServerEvent>>>>;

/// Tracks the NSPasteboard `changeCount` value we ourselves set after
/// publishing remote files. The change-count poller in `clipboard.rs`
/// reads this and skips if the current changeCount matches — otherwise
/// the poller would see "new files on Mac pasteboard!" and round-trip
/// them back to Windows as a fresh Mac→Windows copy.
pub type SelfChangeCount = Arc<AtomicI64>;

/// Routes `FileContentsResponse` PDUs back to whichever download task is
/// awaiting them, keyed by `stream_id`. One instance lives on
/// `MacCliprdr` (the factory) and is cloned into the backend (which calls
/// `deliver` on each response) and into each spawned download task
/// (which calls `register` to allocate stream-ids).
#[derive(Clone, Debug, Default)]
pub struct DownloadRouter {
    pending: Arc<Mutex<HashMap<u32, oneshot::Sender<FileContentsResponse<'static>>>>>,
    next_stream_id: Arc<AtomicU32>,
}

/// Hard cap on the number of entries accepted in a single remote file-list paste.
pub const MAX_REMOTE_FILE_ENTRIES: usize = 1_000;

/// Hard cap on a single remote pasted file's declared or fetched size (4 GiB).
pub const MAX_REMOTE_FILE_BYTES: u64 = 4 * 1024 * 1024 * 1024;

/// Hard cap on the aggregate size of all files in one remote paste batch (8 GiB).
pub const MAX_REMOTE_TOTAL_BYTES: u64 = 8 * 1024 * 1024 * 1024;

/// Stamp macOS `com.apple.quarantine` on an open file or directory descriptor
/// received from the remote RDP client so Gatekeeper evaluates downloaded
/// executables, scripts, and macOS bundles. Fails closed if `fsetxattr` errors.
pub fn apply_quarantine_fd(fd: std::os::fd::RawFd) -> std::io::Result<()> {
    let ts = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    // 0083 = kLSQuarantineTypeOtherDownload + user-visible quarantine flags.
    let val = format!("0083;{ts:08x};MacRDP;");
    let name = c"com.apple.quarantine";
    let rc = unsafe { libc::fsetxattr(fd, name.as_ptr(), val.as_ptr().cast(), val.len(), 0, 0) };
    if rc != 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}

/// Stamp `com.apple.quarantine` onto an existing directory (without following
/// symlinks) so pasted macOS bundles (`.app`, `.workflow`, `.scptd`, etc.)
/// carry quarantine on their bundle root as well as their leaf files.
pub fn apply_quarantine_dir(path: &Path) -> std::io::Result<()> {
    use std::ffi::CString;
    use std::os::unix::ffi::OsStrExt;
    let cpath = CString::new(path.as_os_str().as_bytes())
        .map_err(|_| std::io::Error::new(std::io::ErrorKind::InvalidInput, "NUL in path"))?;
    let fd = unsafe {
        libc::open(
            cpath.as_ptr(),
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
        )
    };
    if fd < 0 {
        return Err(std::io::Error::last_os_error());
    }
    let res = apply_quarantine_fd(fd);
    unsafe { libc::close(fd) };
    res
}

/// Create `dir` and any missing ancestors below `root` (refusing symlinks),
/// applying `com.apple.quarantine` to every directory created under `root`.
pub fn create_quarantined_dirs(root: &Path, target: &Path) -> std::io::Result<()> {
    use std::os::unix::fs::DirBuilderExt;
    let rel = target.strip_prefix(root).map_err(|_| {
        std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "directory outside paste root",
        )
    })?;
    let mut cur = root.to_path_buf();
    for comp in rel.components() {
        cur.push(comp);
        match std::fs::DirBuilder::new().mode(0o700).create(&cur) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
                let meta = std::fs::symlink_metadata(&cur)?;
                if meta.file_type().is_symlink() || !meta.is_dir() {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::PermissionDenied,
                        "paste path component is not a real directory",
                    ));
                }
            }
            Err(e) => return Err(e),
        }
        apply_quarantine_dir(&cur)?;
    }
    Ok(())
}

/// Create a private `0700` temp directory under `$TMPDIR` with a 128-bit CSPRNG
/// suffix using non-recursive `DirBuilder::create` (exclusive, refuses symlinks).
pub fn create_private_temp_dir(prefix: &str) -> std::io::Result<PathBuf> {
    use std::os::unix::fs::DirBuilderExt;
    let base = std::env::temp_dir();
    let pid = std::process::id();
    for _ in 0..8 {
        let mut rnd = [0u8; 16];
        if getrandom::getrandom(&mut rnd).is_err() {
            unsafe { libc::arc4random_buf(rnd.as_mut_ptr().cast(), rnd.len()) };
        }
        let mut hex = String::with_capacity(32);
        for b in rnd {
            use std::fmt::Write as _;
            let _ = write!(hex, "{b:02x}");
        }
        let dir = base.join(format!("{prefix}{pid}-{hex}"));
        match std::fs::DirBuilder::new().mode(0o700).create(&dir) {
            Ok(()) => return Ok(dir),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        }
    }
    Err(std::io::Error::new(
        std::io::ErrorKind::AlreadyExists,
        "could not create unique private temp directory",
    ))
}

/// Validate batch-level entry count and declared size limits before touching
/// the filesystem.
pub fn validate_batch_limits(entries: &[RemoteEntry]) -> Result<(), String> {
    if entries.len() > MAX_REMOTE_FILE_ENTRIES {
        return Err(format!(
            "remote file list has {} entries, exceeding cap of {MAX_REMOTE_FILE_ENTRIES}",
            entries.len()
        ));
    }
    let mut total: u64 = 0;
    for e in entries {
        if e.is_dir {
            continue;
        }
        if let Some(sz) = e.size {
            if sz > MAX_REMOTE_FILE_BYTES {
                return Err(format!(
                    "remote file '{}' size {sz} exceeds per-file cap of {MAX_REMOTE_FILE_BYTES}",
                    e.name
                ));
            }
            total = total
                .checked_add(sz)
                .ok_or_else(|| "remote file list total size overflowed u64".to_string())?;
            if total > MAX_REMOTE_TOTAL_BYTES {
                return Err(format!(
                    "remote file list total size {total} exceeds batch cap of {MAX_REMOTE_TOTAL_BYTES}"
                ));
            }
        }
    }
    Ok(())
}

/// Maximum time to wait for a single `FileContentsResponse` (SIZE or RANGE)
/// before failing the transfer and releasing the `DownloadRouter` entry.
const FILE_CONTENTS_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(30);

/// RAII guard that removes a `stream_id` from `DownloadRouter::pending` if the
/// awaiting future is dropped early (cancellation, `JoinSet::abort_all`, or
/// timeout) so stale oneshot senders never leak.
struct PendingGuard<'a> {
    router: &'a DownloadRouter,
    stream_id: u32,
}

impl Drop for PendingGuard<'_> {
    fn drop(&mut self) {
        self.router
            .pending
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&self.stream_id);
    }
}

impl DownloadRouter {
    /// Allocate a fresh stream-id and register the matching oneshot
    /// receiver. The id starts at 1 (mstsc treats 0 as "no stream") and
    /// skips zero on wrap-around.
    pub fn register(&self) -> (u32, oneshot::Receiver<FileContentsResponse<'static>>) {
        let mut sid = self.next_stream_id.fetch_add(1, Ordering::Relaxed);
        if sid == 0 {
            sid = self.next_stream_id.fetch_add(1, Ordering::Relaxed);
        }
        let (tx, rx) = oneshot::channel();
        self.pending
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(sid, tx);
        (sid, rx)
    }

    /// Backend's `on_file_contents_response` calls this; routes the
    /// response to whichever task is awaiting this `stream_id`. Dropped
    /// silently if no one's waiting (e.g. paste was cancelled).
    pub fn deliver(&self, response: FileContentsResponse<'static>) {
        let stream_id = response.stream_id();
        if let Some(tx) = self
            .pending
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&stream_id)
        {
            let _ = tx.send(response);
        } else {
            debug!(stream_id, "no awaiter for FileContentsResponse; dropping");
        }
    }

    #[cfg(test)]
    fn pending_len(&self) -> usize {
        self.pending.lock().unwrap_or_else(|e| e.into_inner()).len()
    }
}

/// One entry in a remote-copy batch — file OR directory. Directories
/// don't have an `index` worth fetching but DO have a path we need to
/// `mkdir -p` before any descendant file lands.
#[derive(Clone, Debug)]
pub struct RemoteEntry {
    pub index: i32,
    pub name: String,
    pub size: Option<u64>,
    pub is_dir: bool,
    /// MS-RDPECLIP relative directory path (using `\` as the separator),
    /// e.g. `MyFolder\sub`. `None` for top-level entries.
    pub relative_path: Option<String>,
}

/// Spawned by `on_remote_file_list`: downloads every entry in `entries`
/// into a fresh temp directory (recreating the directory structure from
/// the `relative_path` fields), then publishes the **top-level** paths
/// (entries where `relative_path` is `None`) to NSPasteboard so Finder
/// pastes the folder tree rather than 1000 leaf URLs.
pub fn spawn_remote_paste(
    entries: Vec<RemoteEntry>,
    router: DownloadRouter,
    sender: EventSender,
    current_temp_dir: Arc<Mutex<Option<PathBuf>>>,
    self_change_count: SelfChangeCount,
    rt_handle: tokio::runtime::Handle,
) {
    if entries.is_empty() {
        return;
    }
    if let Err(reason) = validate_batch_limits(&entries) {
        warn!("{reason}; rejecting remote paste");
        return;
    }
    static EAGER_PASTE_GEN: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let my_gen = EAGER_PASTE_GEN.fetch_add(1, std::sync::atomic::Ordering::SeqCst) + 1;
    rt_handle.spawn(async move {
        if EAGER_PASTE_GEN.load(std::sync::atomic::Ordering::SeqCst) != my_gen {
            return;
        }
        // Create the new temp dir off the Tokio worker threads.
        let dir = match tokio::task::spawn_blocking(make_temp_dir).await {
            Ok(Ok(d)) => d,
            Ok(Err(e)) => {
                warn!("failed to create paste temp dir: {e}");
                return;
            }
            Err(e) => {
                warn!("paste temp dir task panicked: {e}");
                return;
            }
        };
        // Swap into `current_temp_dir` only if we're still the latest generation;
        // otherwise delete our orphaned dir and exit without racing a newer paste.
        let superseded_old = {
            let mut slot = current_temp_dir.lock().unwrap_or_else(|e| e.into_inner());
            if EAGER_PASTE_GEN.load(std::sync::atomic::Ordering::SeqCst) != my_gen {
                drop(slot);
                let _ = tokio::task::spawn_blocking(move || std::fs::remove_dir_all(&dir)).await;
                return;
            }
            slot.replace(dir.clone())
        };
        if let Some(old) = superseded_old {
            let _ = tokio::task::spawn_blocking(move || std::fs::remove_dir_all(&old)).await;
        }

        // Remove `dir` if any error or cap-breach aborts the paste before
        // publishing to NSPasteboard so partial files never linger on disk.
        struct PasteAbortGuard {
            armed: bool,
            dir: PathBuf,
            slot: Arc<Mutex<Option<PathBuf>>>,
        }
        impl Drop for PasteAbortGuard {
            fn drop(&mut self) {
                if !self.armed {
                    return;
                }
                {
                    let mut guard = self.slot.lock().unwrap_or_else(|e| e.into_inner());
                    if guard.as_ref() == Some(&self.dir) {
                        *guard = None;
                    }
                }
                let dir = self.dir.clone();
                std::thread::spawn(move || {
                    let _ = std::fs::remove_dir_all(&dir);
                });
            }
        }
        let mut abort_guard = PasteAbortGuard {
            armed: true,
            dir: dir.clone(),
            slot: current_temp_dir.clone(),
        };

        // Compute every entry's full destination path up front. Path-
        // safety check rejects anything that escapes the temp root via
        // `..` or absolute components, and rejects case-insensitive path
        // collisions (macOS APFS is case-insensitive by default).
        let mut top_level: Vec<PathBuf> = Vec::new();
        let mut seen_folded: std::collections::HashSet<String> =
            std::collections::HashSet::with_capacity(entries.len());
        let mut planned: Vec<(RemoteEntry, PathBuf)> = Vec::with_capacity(entries.len());
        for e in entries {
            let dst = match resolve_dest(&dir, &e) {
                Some(p) => p,
                None => {
                    warn!(name = %e.name, "rejecting entry with unsafe relative_path");
                    return;
                }
            };
            let folded = dst.to_string_lossy().to_lowercase();
            if !seen_folded.insert(folded) {
                warn!(name = %e.name, "rejecting remote paste with duplicate/case-colliding path");
                return;
            }
            if e.relative_path.is_none() {
                top_level.push(dst.clone());
            }
            planned.push((e, dst));
        }

        // Create directories first (including parent dirs for files whose
        // clients omit intermediate dir descriptors) on the blocking pool,
        // stamping `com.apple.quarantine` on every directory created under `dir`.
        let mut dirs: Vec<PathBuf> = planned
            .iter()
            .filter_map(|(e, p)| {
                if e.is_dir {
                    Some(p.clone())
                } else {
                    p.parent().map(Path::to_path_buf)
                }
            })
            .collect();
        dirs.sort_by_key(|p| p.components().count());
        dirs.dedup();
        let root_for_dirs = dir.clone();
        if let Err(err) = tokio::task::spawn_blocking(move || -> std::io::Result<()> {
            for d in dirs {
                if d == root_for_dirs {
                    continue;
                }
                create_quarantined_dirs(&root_for_dirs, &d)?;
            }
            Ok(())
        })
        .await
        .map_err(|e| std::io::Error::other(e.to_string()))
        .and_then(|r| r)
        {
            warn!("create_quarantined_dirs failed: {err}");
            return;
        }

        // Now fetch files. Sequential per-file (each file uses parallel
        // chunks internally), one failure aborts. Enforce cumulative batch cap
        // BEFORE writing each file even when descriptors omitted `file_size`.
        let mut cumulative_bytes: u64 = 0;
        for (e, dst) in &planned {
            if e.is_dir {
                continue;
            }
            let remaining = MAX_REMOTE_TOTAL_BYTES.saturating_sub(cumulative_bytes);
            match fetch_one_file_with_cap(
                e.index,
                e.size,
                dst,
                &router,
                &sender,
                EAGER_PARALLEL_CHUNKS,
                EAGER_CHUNK_SIZE,
                remaining,
            )
            .await
            {
                Ok(written_bytes) => {
                    cumulative_bytes = cumulative_bytes.saturating_add(written_bytes);
                    debug!(name = %e.name, dest = ?dst, "downloaded remote file");
                }
                Err(err) => {
                    warn!(name = %e.name, "download failed: {err}");
                    return;
                }
            }
        }

        if EAGER_PASTE_GEN.load(std::sync::atomic::Ordering::SeqCst) != my_gen {
            return;
        }
        abort_guard.armed = false;
        publish_to_pasteboard(&top_level, &self_change_count);
        info!(
            files = planned.iter().filter(|(e, _)| !e.is_dir).count(),
            roots = top_level.len(),
            "published remote paste to NSPasteboard"
        );
        ready_signal();
    });
}

/// Compute the on-disk destination for a remote entry, joining its
/// `relative_path` components under `root` while rejecting any
/// path-traversal attempts. Returns `None` on unsafe input so the caller
/// can abort the whole paste.
///
/// Shared with `file_promise_lazy` so both paths apply the same
/// `..`/forward-slash rejection rules — a malicious remote could
/// otherwise craft a `relative_path` that writes outside the temp dir.
pub fn resolve_dest(root: &Path, entry: &RemoteEntry) -> Option<PathBuf> {
    let mut p = root.to_path_buf();
    if let Some(rp) = &entry.relative_path {
        if rp.contains('\0') {
            return None;
        }
        for component in rp.split('\\') {
            if component.is_empty() {
                continue;
            }
            if component == "." || component == ".." || component.contains('/') {
                return None;
            }
            p.push(component);
        }
    }
    if entry.name.is_empty()
        || entry.name == "."
        || entry.name == ".."
        || entry.name.contains('/')
        || entry.name.contains('\\')
        || entry.name.contains('\0')
    {
        return None;
    }
    p.push(&entry.name);
    Some(p)
}

/// Audible "paste is ready" cue once an eager download has been published to
/// `NSPasteboard`. We deliberately do NOT synthesize `Cmd-V` via `osascript` —
/// the chime signals readiness and the user pastes explicitly.
fn ready_signal() {
    play_glass();
}

fn play_glass() {
    tokio::task::spawn_blocking(|| {
        match std::process::Command::new("/usr/bin/afplay")
            .arg("/System/Library/Sounds/Glass.aiff")
            .status()
        {
            Ok(_) => {}
            Err(e) => debug!("afplay failed: {e}"),
        }
    });
}

fn make_temp_dir() -> std::io::Result<PathBuf> {
    create_private_temp_dir("macrdp-paste-")
}

/// Reap eager-paste temp dirs (`$TMPDIR/macrdp-paste-<pid>-<nanos>`) left by a
/// PRIOR macrdp process that died uncleanly (SIGKILL/panic skip the backend's
/// Drop + the signal handler's cleanup). Dead-pid-gated, never our own, so it's
/// safe with another instance live. Best-effort; called once at startup.
pub fn reap_stale() {
    crate::reaper::for_each_stale(
        &std::env::temp_dir(),
        "macrdp-paste-",
        false,
        std::process::id() as i32,
        &crate::reaper::process_is_alive,
        &mut |dir| {
            let _ = std::fs::remove_dir_all(dir);
            debug!(stale_dir = ?dir, "eager paste: reaped temp dir from a dead prior macrdp process");
        },
    );
}

fn publish_to_pasteboard(paths: &[PathBuf], self_change_count: &SelfChangeCount) {
    if paths.is_empty() {
        return;
    }
    let urls: Vec<Retained<NSURL>> = paths
        .iter()
        .filter_map(|p| {
            let s = p.to_str()?;
            let ns = NSString::from_str(s);
            unsafe { NSURL::fileURLWithPath(&ns) }.into()
        })
        .collect();
    if urls.is_empty() {
        return;
    }
    // NSPasteboard.writeObjects takes NSArray<NSPasteboardWriting>; NSURL
    // conforms to NSPasteboardWriting (under the `NSPasteboard` feature
    // we already enable).
    let writers: Vec<Retained<ProtocolObject<dyn objc2_app_kit::NSPasteboardWriting>>> = urls
        .into_iter()
        .map(ProtocolObject::from_retained)
        .collect();
    let array = NSArray::from_vec(writers);
    // Serialize against the advertise poller + every other pasteboard toucher
    // (NSPasteboard is not thread-safe). The changeCount read stays inside the
    // guard so no other writer can bump it between our write and the capture.
    let _pb_guard = crate::clipboard::pasteboard_guard();
    let new_change_count = unsafe {
        let pb = crate::clipboard::pasteboard();
        crate::clipboard::begin_local_write(&pb);
        pb.writeObjects(&array);
        pb.changeCount() as i64
    };
    // Tell the Mac-side poller "we just wrote these; ignore the next
    // changeCount tick."
    self_change_count.store(new_change_count, Ordering::Relaxed);
}

/// Download a single file as a fan-out of RANGE chunks. Up to
/// `max_parallel_chunks` requests are in flight at once; each completes
/// independently and writes its slice into the pre-allocated destination
/// at the matching offset. Returns `Ok(())` once every chunk has been
/// written.
///
/// Each chunk task opens its own `File` handle and `seek`s to its
/// position before writing. On Unix that's race-free: each open fd has
/// its own offset, and `pwrite`-like behavior via `seek+write` works as
/// long as no two tasks write the same byte range (which by construction
/// they don't — chunks are disjoint by `position`).
/// Download a single remote file's bytes into `dst`, parallelized as a
/// fan-out of RANGE requests. The destination is pre-allocated to the
/// final size so concurrent chunk writers don't race on extending it,
/// and all chunks share a single `Arc<File>` and write via `pwrite`
/// (`FileExt::write_at`) — race-free because the offset is per-call,
/// not per-fd, and it avoids the open+seek+close-per-chunk syscall
/// overhead of the earlier seek+write_all design.
///
/// Used by the eager paste flow (sequential per file, parallel chunks
/// internally) and by `file_promise_lazy::LazyPresenter` (one call per
/// file on the read-coordination block).
pub async fn fetch_one_file(
    index: i32,
    size_hint: Option<u64>,
    dst: &Path,
    router: &DownloadRouter,
    sender: &EventSender,
    max_parallel_chunks: usize,
    chunk_size: u32,
) -> Result<u64, String> {
    fetch_one_file_with_cap(
        index,
        size_hint,
        dst,
        router,
        sender,
        max_parallel_chunks,
        chunk_size,
        MAX_REMOTE_FILE_BYTES,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn fetch_one_file_with_cap(
    index: i32,
    size_hint: Option<u64>,
    dst: &Path,
    router: &DownloadRouter,
    sender: &EventSender,
    max_parallel_chunks: usize,
    chunk_size: u32,
    max_allowed_bytes: u64,
) -> Result<u64, String> {
    use std::os::fd::AsRawFd;

    let total = match size_hint {
        Some(s) => s,
        None => fetch_size(index, router, sender).await?,
    };
    let effective_cap = max_allowed_bytes.min(MAX_REMOTE_FILE_BYTES);
    if total > effective_cap {
        return Err(format!(
            "remote file size {total} exceeds remaining cap of {effective_cap}"
        ));
    }

    // Open + pre-allocate the file to its final size once on the blocking pool
    // and stamp `com.apple.quarantine` on the open descriptor before any bytes
    // land (failing closed if quarantine cannot be applied). `set_len` writes a
    // sparse hole on APFS; blocks materialize as chunks land.
    let dst_owned = dst.to_path_buf();
    let file = tokio::task::spawn_blocking(move || -> Result<std::fs::File, String> {
        let mut opts = std::fs::OpenOptions::new();
        opts.write(true).create(true).truncate(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600).custom_flags(libc::O_NOFOLLOW);
        }
        let file = opts
            .open(&dst_owned)
            .map_err(|e| format!("create {dst_owned:?}: {e}"))?;
        if let Err(e) = apply_quarantine_fd(file.as_raw_fd()) {
            drop(file);
            let _ = std::fs::remove_file(&dst_owned);
            return Err(format!("quarantine {dst_owned:?}: {e}"));
        }
        file.set_len(total)
            .map_err(|e| format!("set_len {dst_owned:?}: {e}"))?;
        Ok(file)
    })
    .await
    .map_err(|e| format!("create task panicked: {e}"))??;
    let file = Arc::new(file);

    if total == 0 {
        return Ok(0);
    }

    // Stream chunk offsets incrementally instead of materializing an upfront
    // plan Vec (which could allocate millions of entries on multi-GB files).
    let mut set: tokio::task::JoinSet<Result<(), String>> = tokio::task::JoinSet::new();
    let mut next_pos = 0u64;
    let step = u64::from(chunk_size.max(1));

    while next_pos < total && set.len() < max_parallel_chunks.max(1) {
        let sz = (total - next_pos).min(step) as u32;
        set.spawn(chunk_task(
            index,
            next_pos,
            sz,
            router.clone(),
            sender.clone(),
            file.clone(),
        ));
        next_pos += u64::from(sz);
    }

    // As each chunk completes, refill the window until `next_pos == total`;
    // collect any error and abort the rest.
    while let Some(joined) = set.join_next().await {
        match joined {
            Ok(Ok(())) => {}
            Ok(Err(e)) => {
                set.abort_all();
                return Err(e);
            }
            Err(join_err) => {
                set.abort_all();
                return Err(format!("chunk task panicked: {join_err}"));
            }
        }
        if next_pos < total {
            let sz = (total - next_pos).min(step) as u32;
            set.spawn(chunk_task(
                index,
                next_pos,
                sz,
                router.clone(),
                sender.clone(),
                file.clone(),
            ));
            next_pos += u64::from(sz);
        }
    }
    Ok(total)
}

async fn chunk_task(
    index: i32,
    position: u64,
    requested_size: u32,
    router: DownloadRouter,
    sender: EventSender,
    file: Arc<std::fs::File>,
) -> Result<(), String> {
    use std::os::unix::fs::FileExt;
    // Loop on short reads so a client that returns smaller-than-requested
    // slices never leaves silent zero-padded holes in the pre-allocated file.
    let mut offset_in_chunk: u32 = 0;
    while offset_in_chunk < requested_size {
        let remaining = requested_size - offset_in_chunk;
        let cur_pos = position
            .checked_add(u64::from(offset_in_chunk))
            .ok_or_else(|| "chunk position overflow".to_string())?;
        let bytes = fetch_range(index, cur_pos, remaining, &router, &sender).await?;
        if bytes.is_empty() {
            return Err(format!(
                "short read at {cur_pos}; expected {remaining} remaining bytes, got 0"
            ));
        }
        if bytes.len() > remaining as usize {
            return Err(format!(
                "oversized range response at {cur_pos}: got {} bytes, requested at most {remaining}",
                bytes.len()
            ));
        }
        let got_len = bytes.len() as u32;
        let file_clone = Arc::clone(&file);
        // Offload positional `pwrite` (`write_at`) to the blocking pool so disk
        // flushes never stall Tokio worker threads.
        tokio::task::spawn_blocking(move || {
            let mut written = 0usize;
            while written < bytes.len() {
                let n = file_clone
                    .write_at(&bytes[written..], cur_pos + written as u64)
                    .map_err(|e| format!("write_at @ {}: {e}", cur_pos + written as u64))?;
                if n == 0 {
                    return Err(format!(
                        "write_at @ {} returned 0 bytes",
                        cur_pos + written as u64
                    ));
                }
                written += n;
            }
            Ok::<(), String>(())
        })
        .await
        .map_err(|e| format!("write_at task panicked: {e}"))??;
        offset_in_chunk += got_len;
    }
    Ok(())
}

async fn fetch_size(
    index: i32,
    router: &DownloadRouter,
    sender: &EventSender,
) -> Result<u64, String> {
    let (stream_id, rx) = router.register();
    let _guard = PendingGuard { router, stream_id };
    push_request(
        sender,
        FileContentsRequest {
            stream_id,
            index,
            flags: FileContentsFlags::SIZE,
            position: 0,
            requested_size: 8,
            data_id: None,
        },
    )?;
    let resp = tokio::time::timeout(FILE_CONTENTS_TIMEOUT, rx)
        .await
        .map_err(|_| "size: timed out waiting for remote response".to_string())?
        .map_err(|_| "size: channel closed".to_string())?;
    if resp.is_error() {
        return Err("size: remote returned CB_RESPONSE_FAIL".into());
    }
    resp.data_as_size().map_err(|e| format!("size decode: {e}"))
}

async fn fetch_range(
    index: i32,
    position: u64,
    requested_size: u32,
    router: &DownloadRouter,
    sender: &EventSender,
) -> Result<Vec<u8>, String> {
    let (stream_id, rx) = router.register();
    let _guard = PendingGuard { router, stream_id };
    push_request(
        sender,
        FileContentsRequest {
            stream_id,
            index,
            flags: FileContentsFlags::RANGE,
            position,
            requested_size,
            data_id: None,
        },
    )?;
    let resp = tokio::time::timeout(FILE_CONTENTS_TIMEOUT, rx)
        .await
        .map_err(|_| format!("range at {position}: timed out waiting for remote response"))?
        .map_err(|_| "range: channel closed".to_string())?;
    if resp.is_error() {
        return Err(format!(
            "range at {position}: remote returned CB_RESPONSE_FAIL"
        ));
    }
    Ok(resp.data().to_vec())
}

fn push_request(sender: &EventSender, req: FileContentsRequest) -> Result<(), String> {
    let guard = sender.lock().unwrap();
    let s = guard
        .as_ref()
        .ok_or_else(|| "event sender unavailable (server shutting down?)".to_string())?;
    s.send(ServerEvent::Clipboard(
        ClipboardMessage::SendFileContentsRequest(req),
    ))
    .map_err(|_| "event channel closed".to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(name: &str, rp: Option<&str>) -> RemoteEntry {
        RemoteEntry {
            index: 0,
            name: name.to_owned(),
            size: None,
            is_dir: false,
            relative_path: rp.map(|s| s.to_owned()),
        }
    }

    #[test]
    fn resolve_dest_top_level_file() {
        let root = std::path::Path::new("/tmp/root");
        assert_eq!(
            resolve_dest(root, &entry("a.txt", None)).unwrap(),
            std::path::PathBuf::from("/tmp/root/a.txt")
        );
    }

    #[test]
    fn resolve_dest_joins_backslash_relative_path() {
        let root = std::path::Path::new("/tmp/root");
        assert_eq!(
            resolve_dest(root, &entry("foo.txt", Some("MyFolder\\sub"))).unwrap(),
            std::path::PathBuf::from("/tmp/root/MyFolder/sub/foo.txt")
        );
    }

    #[test]
    fn resolve_dest_rejects_dot_dot_in_relative_path() {
        let root = std::path::Path::new("/tmp/root");
        assert!(resolve_dest(root, &entry("p.txt", Some("..\\evil"))).is_none());
    }

    #[test]
    fn resolve_dest_rejects_dot_dot_in_name() {
        let root = std::path::Path::new("/tmp/root");
        assert!(resolve_dest(root, &entry("..", Some("MyFolder"))).is_none());
    }

    #[test]
    fn resolve_dest_rejects_forward_slash_in_component() {
        // A remote whose relative_path contains a literal `/` is trying
        // to smuggle an extra path component past our `\`-split. Reject.
        let root = std::path::Path::new("/tmp/root");
        assert!(resolve_dest(root, &entry("p.txt", Some("MyFolder/sub"))).is_none());
    }

    #[test]
    fn resolve_dest_handles_empty_relative_path() {
        let root = std::path::Path::new("/tmp/root");
        // Some clients send "" for top-level entries instead of None.
        assert_eq!(
            resolve_dest(root, &entry("a.txt", Some(""))).unwrap(),
            std::path::PathBuf::from("/tmp/root/a.txt")
        );
    }

    #[test]
    fn pending_guard_cleans_up_on_drop() {
        let router = DownloadRouter::default();
        let (sid, _rx) = router.register();
        assert_eq!(router.pending_len(), 1);
        {
            let _guard = PendingGuard {
                router: &router,
                stream_id: sid,
            };
            assert_eq!(router.pending_len(), 1);
        }
        assert_eq!(
            router.pending_len(),
            0,
            "PendingGuard::drop must remove canceled stream_id from DownloadRouter"
        );
    }

    #[test]
    fn resolve_dest_rejects_empty_and_nul_names() {
        let root = std::path::Path::new("/tmp/root");
        assert!(resolve_dest(root, &entry("", None)).is_none());
        assert!(resolve_dest(root, &entry("bad\0.txt", None)).is_none());
        assert!(resolve_dest(root, &entry("a\\b.txt", None)).is_none());
        assert!(resolve_dest(root, &entry("ok.txt", Some("dir\0sub"))).is_none());
    }

    #[test]
    fn validate_batch_limits_enforces_entry_count_and_size_caps() {
        let too_many: Vec<RemoteEntry> = (0..=MAX_REMOTE_FILE_ENTRIES)
            .map(|i| entry(&format!("f{i}.txt"), None))
            .collect();
        assert!(validate_batch_limits(&too_many).is_err());

        let mut huge = entry("huge.bin", None);
        huge.size = Some(MAX_REMOTE_FILE_BYTES + 1);
        assert!(validate_batch_limits(&[huge]).is_err());

        let mut half = entry("big.bin", None);
        half.size = Some(MAX_REMOTE_FILE_BYTES);
        assert!(validate_batch_limits(&[half.clone(), half.clone()]).is_ok());
        assert!(validate_batch_limits(&[half.clone(), half.clone(), half]).is_err());
    }
}

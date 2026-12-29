//! Tracing sink + size-based log rotation.
//!
//! By default macrdp writes tracing to **stdout** (great for `cargo run`). Under
//! the LaunchAgent there is no terminal, so we instead write to a **self-owned,
//! size-bounded rotating file** at `~/Library/Logs/s-macrdp.log` — without it the
//! launchd-redirected log grew unbounded. The live file keeps the **stable name**
//! `s-macrdp.log` (the GUI controller reads that exact path and detects crashes by
//! the substring `"panicked"`), rotating logrotate-style to `s-macrdp.log.1`, `.2`,
//! … up to `max_files`, dropping the oldest.
//!
//! Hot-path logging is **non-blocking**: each event is formatted into a small
//! buffer and pushed onto a bounded queue (4,096 lines) drained by a dedicated
//! background OS thread (`macrdp-log`). When the queue is full, excess lines are
//! dropped and counted rather than stalling Tokio workers or the video/audio/input
//! threads; the worker records a dropped-line summary once space frees up.
//! [`flush_sync`] performs a bounded synchronous flush barrier (called from the
//! panic hook and the `SIGINT`/`SIGTERM` shutdown handler before `process::exit`).
//!
//! Sink selection (see [`init`]): an explicit `--log-dir` always wins; otherwise
//! we log to a file when stdout is **not** a TTY (the headless/launchd case) and
//! to stdout when it is (interactive). On the file path we also install a panic
//! hook so Rust's panic message lands in `s-macrdp.log` (preserving the GUI's crash
//! detection now that stderr no longer goes to that file).

use std::collections::VecDeque;
use std::fs::{File, OpenOptions};
use std::io::{self, IsTerminal, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Condvar, Mutex, OnceLock, Weak};
use std::thread::ThreadId;
use std::time::{Duration, Instant};

use tracing_subscriber::fmt::MakeWriter;
use tracing_subscriber::EnvFilter;

/// The stable live-log filename. Archives are `s-macrdp.log.1`, `.2`, …
const BASE: &str = "s-macrdp.log";

const DEFAULT_MAX_BYTES: u64 = 10 * 1024 * 1024; // 10 MiB
const DEFAULT_MAX_FILES: usize = 5;

/// Maximum queued formatted log lines before shedding load on the hot path.
const MAX_QUEUED_LINES: usize = 4096;

/// Backoff after a failed log rotation so a persistent filesystem error (e.g.
/// disk full or permission denied) doesn't retry `rename` on every single event.
const ROTATE_ERROR_BACKOFF: Duration = Duration::from_secs(30);

/// Maximum time [`flush_sync`] waits per log sink before returning so shutdown
/// or panic handling can never hang on a wedged disk.
const FLUSH_SYNC_TIMEOUT: Duration = Duration::from_millis(500);

static ACTIVE_SINKS: OnceLock<Mutex<Vec<Weak<LogChannel>>>> = OnceLock::new();

fn active_sinks() -> &'static Mutex<Vec<Weak<LogChannel>>> {
    ACTIVE_SINKS.get_or_init(|| Mutex::new(Vec::new()))
}

fn register_sink(sink: &Arc<LogChannel>) {
    let mut sinks = active_sinks().lock().unwrap_or_else(|e| e.into_inner());
    sinks.retain(|w| w.strong_count() > 0);
    sinks.push(Arc::downgrade(sink));
}

/// Synchronously flush all active background file log sinks (bounded by
/// [`FLUSH_SYNC_TIMEOUT`] per sink). Called from the panic hook and from the
/// `SIGINT`/`SIGTERM` handler immediately before `std::process::exit(0)`.
pub fn flush_sync() {
    let sinks: Vec<Arc<LogChannel>> = {
        let mut guard = active_sinks().lock().unwrap_or_else(|e| e.into_inner());
        guard.retain(|w| w.strong_count() > 0);
        guard.iter().filter_map(Weak::upgrade).collect()
    };
    for sink in sinks {
        sink.flush_sync(FLUSH_SYNC_TIMEOUT);
    }
}

/// Initialize the global tracing subscriber.
///
/// `filter` is the already-resolved [`EnvFilter`]. `log_dir_override` is the
/// `--log-dir` / `LOG_DIR` value, if any. Main-sink resolution:
/// - `Some(dir)` → rotating file in `dir` (explicit override, even interactively).
/// - else stdout-is-a-TTY → stdout (interactive / `cargo run`).
/// - else → rotating file in `~/Library/Logs` (headless under launchd).
///
/// `audit_file` is the optional dedicated **JSON audit stream** (`--audit-file` /
/// `AUDIT_FILE` / `MACRDP_AUDIT_JSON`, off by default). When `Some`, the
/// `macrdp::audit` target is *additionally* written there as one JSON object per
/// line — independent of `RUST_LOG` (a `Targets` per-layer filter pins it to
/// `INFO`, so a quiet operational filter never suppresses security events) — for
/// a SIEM collector to tail. The human-readable audit lines still appear in the
/// main log unchanged. **When `audit_file` is `None` the setup is byte-identical
/// to before** (the audit-off path below).
///
/// Any failure to set up a file sink falls back to stdout with an `eprintln!`
/// note (which, under launchd, lands in `StandardErrorPath` = `macrdp.err.log`);
/// an unopenable audit file disables only the JSON stream, never startup.
pub fn init(filter: EnvFilter, log_dir_override: Option<&Path>, audit_file: Option<&Path>) {
    let dir = resolve_main_dir(log_dir_override);

    // Audit-off (default): the exact prior single-sink behavior, unchanged.
    let Some(audit_file) = audit_file else {
        init_main_only(filter, dir);
        return;
    };

    // Audit-on: add a JSON `macrdp::audit` layer alongside the main sink. If the
    // audit file can't be opened, fall back to main-only — telemetry setup must
    // never fail startup.
    let audit_layer = match build_audit_layer(audit_file) {
        Ok(layer) => layer,
        Err(e) => {
            eprintln!("macrdp: cannot open audit file {audit_file:?}: {e}; audit JSON disabled");
            init_main_only(filter, dir);
            return;
        }
    };

    use tracing_subscriber::layer::SubscriberExt;
    use tracing_subscriber::util::SubscriberInitExt;
    use tracing_subscriber::Layer;

    // Build the main layer (stdout or rotating file) as a boxed layer so both
    // sub-cases share one registry init. The `EnvFilter` is a per-layer filter on
    // the main layer only, so it governs operational verbosity without touching
    // the audit stream. A `Vec<Box<dyn Layer>>` collapses the heterogeneous
    // main+audit layers into one — the canonical way to compose a dynamic set.
    let mut main_is_file = false;
    let main_layer: Box<dyn Layer<tracing_subscriber::Registry> + Send + Sync> = match &dir {
        None => tracing_subscriber::fmt::layer().with_filter(filter).boxed(),
        Some(d) => match make_file_writer(d) {
            Some(writer) => {
                main_is_file = true;
                tracing_subscriber::fmt::layer()
                    .with_writer(writer)
                    .with_ansi(false)
                    .with_filter(filter)
                    .boxed()
            }
            None => tracing_subscriber::fmt::layer().with_filter(filter).boxed(),
        },
    };

    let layers: Vec<Box<dyn Layer<tracing_subscriber::Registry> + Send + Sync>> =
        vec![main_layer, audit_layer];
    tracing_subscriber::registry().with(layers).init();

    if main_is_file {
        install_panic_hook();
        tracing::info!(dir = ?dir, "logging to rotating file ({BASE})");
    }
    tracing::info!(audit_file = ?audit_file, "JSON audit stream enabled (macrdp::audit)");
}

/// Resolve the main-sink directory (see [`init`]): explicit `--log-dir` wins,
/// else a file when headless (stdout not a TTY), else stdout (interactive).
fn resolve_main_dir(log_dir_override: Option<&Path>) -> Option<PathBuf> {
    match log_dir_override {
        Some(d) => Some(d.to_path_buf()),
        None => {
            if std::io::stdout().is_terminal() {
                None
            } else {
                default_log_dir()
            }
        }
    }
}

/// The prior audit-off setup: a single sink (stdout or rotating file) with the
/// `EnvFilter` global. Kept verbatim so the default path is byte-identical.
fn init_main_only(filter: EnvFilter, dir: Option<PathBuf>) {
    let Some(dir) = dir else {
        // Interactive / no HOME: plain stdout, ANSI on. Unchanged dev behavior.
        tracing_subscriber::fmt().with_env_filter(filter).init();
        return;
    };

    if let Err(e) = std::fs::create_dir_all(&dir) {
        eprintln!("macrdp: cannot create log dir {dir:?}: {e}; logging to stdout");
        tracing_subscriber::fmt().with_env_filter(filter).init();
        return;
    }

    let writer = match RotatingWriter::new(&dir) {
        Ok(w) => w,
        Err(e) => {
            eprintln!("macrdp: cannot open log file in {dir:?}: {e}; logging to stdout");
            tracing_subscriber::fmt().with_env_filter(filter).init();
            return;
        }
    };

    tracing_subscriber::fmt()
        .with_writer(writer)
        .with_ansi(false)
        .with_env_filter(filter)
        .init();
    install_panic_hook();
    tracing::info!(dir = ?dir, "logging to rotating file ({BASE})");
}

/// Create the main rotating-file writer for the audit-on path, or `None` (with an
/// `eprintln!`) so the caller falls back to a stdout main layer.
fn make_file_writer(dir: &Path) -> Option<RotatingWriter> {
    if let Err(e) = std::fs::create_dir_all(dir) {
        eprintln!("macrdp: cannot create log dir {dir:?}: {e}; logging to stdout");
        return None;
    }
    match RotatingWriter::new(dir) {
        Ok(w) => Some(w),
        Err(e) => {
            eprintln!("macrdp: cannot open log file in {dir:?}: {e}; logging to stdout");
            None
        }
    }
}

/// Split an audit-file path into `(parent_dir, filename)`, defaulting a bare
/// filename to the current dir and a **directory** target (an existing dir, or a
/// path written with a trailing separator) to `<dir>/s-macrdp-audit.log`.
fn split_audit_path(path: &Path) -> (PathBuf, String) {
    const DEFAULT: &str = "s-macrdp-audit.log";
    // Treat the whole path as a directory when it's an existing dir or was written
    // with a trailing separator (e.g. `/var/log/`) — otherwise `file_name()` would
    // pick the last component (`log`) and write `/var/log/log`.
    let looks_like_dir = path.is_dir()
        || path
            .as_os_str()
            .to_string_lossy()
            .ends_with(std::path::MAIN_SEPARATOR);
    if looks_like_dir {
        return (path.to_path_buf(), DEFAULT.to_string());
    }
    let base = path
        .file_name()
        .map(|s| s.to_string_lossy().into_owned())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| DEFAULT.to_string());
    let dir = match path.parent() {
        Some(p) if !p.as_os_str().is_empty() => p.to_path_buf(),
        _ => PathBuf::from("."),
    };
    (dir, base)
}

/// Build the JSON `macrdp::audit` layer: a self-rotating file, one JSON object per
/// line, filtered to the `macrdp::audit` target at `INFO` **independent of
/// `RUST_LOG`**. Boxed so it composes with either main-sink variant.
fn build_audit_layer(
    audit_file: &Path,
) -> io::Result<Box<dyn tracing_subscriber::Layer<tracing_subscriber::Registry> + Send + Sync>> {
    use tracing_subscriber::filter::{LevelFilter, Targets};
    use tracing_subscriber::Layer;

    let (dir, base) = split_audit_path(audit_file);
    std::fs::create_dir_all(&dir)?;
    let max_bytes = env_u64("MACRDP_AUDIT_LOG_MAX_BYTES", DEFAULT_MAX_BYTES);
    let max_files = env_usize("MACRDP_AUDIT_LOG_MAX_FILES", DEFAULT_MAX_FILES);
    let writer = RotatingWriter::with_base_format(&dir, base, max_bytes, max_files, true)?;

    let layer = tracing_subscriber::fmt::layer()
        .json()
        .flatten_event(true)
        .with_current_span(false)
        .with_span_list(false)
        .with_ansi(false)
        .with_writer(writer)
        .with_filter(Targets::new().with_target("macrdp::audit", LevelFilter::INFO))
        .boxed();
    Ok(layer)
}

/// `~/Library/Logs` (mirrors `main::default_cert_dir`'s HOME resolution).
fn default_log_dir() -> Option<PathBuf> {
    std::env::var_os("HOME").map(|h| PathBuf::from(h).join("Library/Logs"))
}

/// Route Rust panics through tracing so the message reaches `s-macrdp.log` (its
/// `Display` contains `"panicked at"`, which the GUI scans for), flush the
/// background log writer synchronously so the message is on disk before the
/// process exits, then chain the previous hook. **Observability only** — does
/// NOT run cleanup (a panicking tokio task unwinds without killing the process;
/// teardown is the startup reaper's job, see `crate::reaper`).
fn install_panic_hook() {
    let prev = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        tracing::error!("{info}");
        flush_sync();
        prev(info);
    }));
}

fn env_u64(key: &str, default: u64) -> u64 {
    std::env::var(key)
        .ok()
        .and_then(|s| s.parse::<u64>().ok())
        .filter(|&v| v > 0)
        .unwrap_or(default)
}

fn env_usize(key: &str, default: usize) -> usize {
    // 0 is a legal value here (no archives kept), so don't filter it out.
    std::env::var(key)
        .ok()
        .and_then(|s| s.parse::<usize>().ok())
        .unwrap_or(default)
}

/// Open a log file with owner-only `0600` permissions (and tighten any
/// pre-existing file created under an older version with default umask).
fn open_private_log(path: &Path, truncate: bool) -> io::Result<File> {
    let mut opts = OpenOptions::new();
    opts.create(true);
    if truncate {
        opts.write(true).truncate(true);
    } else {
        opts.append(true);
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600).custom_flags(libc::O_NOFOLLOW);
    }
    let file = opts.open(path)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = file.set_permissions(std::fs::Permissions::from_mode(0o600));
    }
    Ok(file)
}

/// The rotating file owned exclusively by the dedicated background log thread.
/// Tracking `written` in-memory avoids a `stat` per event. **The rotation/write
/// code must never emit a tracing event** — errors are reported via `eprintln!`.
struct Rotator {
    dir: PathBuf,
    /// The live filename (e.g. `s-macrdp.log` or `s-macrdp-audit.log`); archives
    /// are `<base>.1`, `.2`, … . Parameterized so the same rotation code backs
    /// both the operational log and the dedicated JSON audit stream.
    base: String,
    file: File,
    written: u64,
    max_bytes: u64,
    max_files: usize,
    rotate_backoff_until: Option<Instant>,
}

impl Rotator {
    fn open(dir: PathBuf, base: String, max_bytes: u64, max_files: usize) -> io::Result<Self> {
        let path = dir.join(&base);
        // Append + seed the counter from the existing length so a KeepAlive
        // restart continues the same file instead of truncating it.
        let file = open_private_log(&path, false)?;
        let written = file.metadata().map(|m| m.len()).unwrap_or(0);
        Ok(Self {
            dir,
            base,
            file,
            written,
            max_bytes,
            max_files,
            rotate_backoff_until: None,
        })
    }

    /// `<base> → .1 → .2 → … → .max_files` (oldest dropped), then reopen a fresh
    /// empty `<base>`. `rename` replaces the destination atomically on unix, so
    /// the cascade alone drops the oldest.
    fn rotate(&mut self) -> io::Result<()> {
        self.file.flush()?;
        let base = self.dir.join(&self.base);
        for n in (1..self.max_files).rev() {
            let from = self.dir.join(format!("{}.{n}", self.base));
            if from.exists() {
                std::fs::rename(&from, self.dir.join(format!("{}.{}", self.base, n + 1)))?;
            }
        }
        if self.max_files >= 1 {
            std::fs::rename(&base, self.dir.join(format!("{}.1", self.base)))?;
        } else {
            std::fs::remove_file(&base)?;
        }
        self.file = open_private_log(&base, true)?;
        self.written = 0;
        Ok(())
    }
}

impl Write for Rotator {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        // Rotate before an event that would push us over the cap (but never on an
        // empty file — an oversized single event then writes whole, one big file,
        // rather than looping forever). Back off after a rotation failure so a
        // persistent disk/permission error doesn't retry on every single write.
        if self.written > 0 && self.written + buf.len() as u64 > self.max_bytes {
            let backed_off = self
                .rotate_backoff_until
                .is_some_and(|until| Instant::now() < until);
            if !backed_off {
                match self.rotate() {
                    Ok(()) => self.rotate_backoff_until = None,
                    Err(e) => {
                        self.rotate_backoff_until = Some(Instant::now() + ROTATE_ERROR_BACKOFF);
                        // Best-effort: keep writing to the current file rather than drop
                        // logs. eprintln lands in macrdp.err.log under launchd.
                        eprintln!("macrdp: log rotation failed (backing off 30s): {e}");
                    }
                }
            }
        }
        let n = self.file.write(buf)?;
        self.written += n as u64;
        Ok(n)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.file.flush()
    }
}

struct LogQueue {
    buf: VecDeque<Vec<u8>>,
    dropped: u64,
    flush_req: u64,
    flush_done: u64,
    closed: bool,
}

struct LogChannel {
    queue: Mutex<LogQueue>,
    not_empty: Condvar,
    flushed_cv: Condvar,
    max_queued: usize,
    worker_tid: OnceLock<ThreadId>,
}

impl LogChannel {
    fn spawn(mut rot: Rotator, max_queued: usize, json_format: bool) -> io::Result<Arc<Self>> {
        let ch = Arc::new(Self {
            queue: Mutex::new(LogQueue {
                buf: VecDeque::with_capacity(64),
                dropped: 0,
                flush_req: 0,
                flush_done: 0,
                closed: false,
            }),
            not_empty: Condvar::new(),
            flushed_cv: Condvar::new(),
            max_queued: max_queued.max(1),
            worker_tid: OnceLock::new(),
        });
        let worker_ch = Arc::clone(&ch);
        let thread_name = format!("macrdp-log-{}", rot.base);
        let handle = std::thread::Builder::new()
            .name(thread_name)
            .spawn(move || {
                let _ = worker_ch.worker_tid.set(std::thread::current().id());
                let mut last_flushed = 0u64;
                loop {
                    let (batch, dropped, target_flush, closed) = {
                        let mut q = worker_ch.queue.lock().unwrap_or_else(|e| e.into_inner());
                        while q.buf.is_empty()
                            && q.dropped == 0
                            && q.flush_req == last_flushed
                            && !q.closed
                        {
                            q = worker_ch
                                .not_empty
                                .wait(q)
                                .unwrap_or_else(|e| e.into_inner());
                        }
                        let batch = std::mem::take(&mut q.buf);
                        let dropped = std::mem::take(&mut q.dropped);
                        (batch, dropped, q.flush_req, q.closed)
                    };

                    if dropped > 0 {
                        let notice = if json_format {
                            format!(
                                "{{\"level\":\"WARN\",\"target\":\"macrdp::audit\",\"event\":\"log_queue_dropped\",\"dropped\":{dropped}}}\n"
                            )
                        } else {
                            format!(
                                "[macrdp] dropped {dropped} log event(s) because the log queue was full\n"
                            )
                        };
                        let _ = rot.write_all(notice.as_bytes());
                    }
                    for line in batch {
                        let _ = rot.write_all(&line);
                    }
                    let _ = rot.flush();

                    if target_flush > last_flushed {
                        last_flushed = target_flush;
                        let mut q = worker_ch.queue.lock().unwrap_or_else(|e| e.into_inner());
                        q.flush_done = last_flushed;
                        worker_ch.flushed_cv.notify_all();
                    }

                    if closed {
                        break;
                    }
                }
            })?;
        let _ = ch.worker_tid.set(handle.thread().id());
        Ok(ch)
    }

    fn enqueue(&self, line: Vec<u8>) {
        if line.is_empty() {
            return;
        }
        let mut q = self.queue.lock().unwrap_or_else(|e| e.into_inner());
        if q.closed {
            return;
        }
        if q.buf.len() < self.max_queued {
            q.buf.push_back(line);
            self.not_empty.notify_one();
        } else {
            q.dropped = q.dropped.saturating_add(1);
        }
    }

    fn flush_sync(&self, timeout: Duration) {
        // Avoid self-deadlocking for 500 ms if the panic hook fires on this
        // sink's own background writer thread.
        if self.worker_tid.get() == Some(&std::thread::current().id()) {
            return;
        }
        let deadline = Instant::now() + timeout;
        let mut q = self.queue.lock().unwrap_or_else(|e| e.into_inner());
        if q.closed {
            return;
        }
        q.flush_req = q.flush_req.saturating_add(1);
        let target = q.flush_req;
        self.not_empty.notify_one();
        while q.flush_done < target && !q.closed {
            let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
                break;
            };
            let (guard, res) = self
                .flushed_cv
                .wait_timeout(q, remaining)
                .unwrap_or_else(|e| e.into_inner());
            q = guard;
            if res.timed_out() {
                break;
            }
        }
    }

    #[cfg(test)]
    fn close(&self) {
        let mut q = self.queue.lock().unwrap_or_else(|e| e.into_inner());
        q.closed = true;
        self.not_empty.notify_one();
        self.flushed_cv.notify_all();
    }
}

/// `MakeWriter` handle. Cloneable + `'static` so the fmt subscriber can own it.
/// Writes are buffered per event and dispatched non-blockingly to a dedicated
/// background OS writer thread.
#[derive(Clone)]
pub struct RotatingWriter(Arc<LogChannel>);

impl RotatingWriter {
    /// Open `dir/s-macrdp.log` (append), reading `MACRDP_LOG_MAX_BYTES`
    /// (default 10 MiB) and `MACRDP_LOG_MAX_FILES` (default 5).
    pub fn new(dir: &Path) -> io::Result<Self> {
        let max_bytes = env_u64("MACRDP_LOG_MAX_BYTES", DEFAULT_MAX_BYTES);
        let max_files = env_usize("MACRDP_LOG_MAX_FILES", DEFAULT_MAX_FILES);
        Self::with_base(dir, BASE.to_string(), max_bytes, max_files)
    }

    /// Open `dir/<base>` (append) with explicit rotation limits — used for the
    /// dedicated JSON audit stream (`s-macrdp-audit.log`), independent of the
    /// operational log's size/count knobs.
    pub fn with_base(
        dir: &Path,
        base: String,
        max_bytes: u64,
        max_files: usize,
    ) -> io::Result<Self> {
        Self::with_base_format(dir, base, max_bytes, max_files, false)
    }

    fn with_base_format(
        dir: &Path,
        base: String,
        max_bytes: u64,
        max_files: usize,
        json_format: bool,
    ) -> io::Result<Self> {
        let rot = Rotator::open(dir.to_path_buf(), base, max_bytes, max_files)?;
        let ch = LogChannel::spawn(rot, MAX_QUEUED_LINES, json_format)?;
        register_sink(&ch);
        Ok(Self(ch))
    }

    /// Flush this writer synchronously up to [`FLUSH_SYNC_TIMEOUT`].
    #[cfg(test)]
    pub fn flush_sync(&self) {
        self.0.flush_sync(FLUSH_SYNC_TIMEOUT);
    }
}

/// Per-event buffer: collects one formatted tracing event and pushes it to the
/// background log thread on `Drop` without doing any disk I/O on the caller's
/// thread.
pub struct QueuedLogWriter<'a> {
    channel: &'a LogChannel,
    buf: Vec<u8>,
}

impl Write for QueuedLogWriter<'_> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.buf.extend_from_slice(buf);
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

impl Drop for QueuedLogWriter<'_> {
    fn drop(&mut self) {
        let buf = std::mem::take(&mut self.buf);
        self.channel.enqueue(buf);
    }
}

impl<'a> MakeWriter<'a> for RotatingWriter {
    type Writer = QueuedLogWriter<'a>;
    fn make_writer(&'a self) -> Self::Writer {
        QueuedLogWriter {
            channel: &self.0,
            buf: Vec::with_capacity(256),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn unique_dir(tag: &str) -> PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let dir = std::env::temp_dir().join(format!(
            "macrdp-logtest-{tag}-{}-{nanos}",
            std::process::id()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn rotates_at_threshold() {
        let dir = unique_dir("rotate");
        let mut r = Rotator::open(dir.clone(), BASE.to_string(), 100, 5).unwrap();
        // Two ~80-byte writes: the first fits, the second crosses 100 → rotates.
        r.write_all(&[b'a'; 80]).unwrap();
        assert!(!dir.join("s-macrdp.log.1").exists());
        r.write_all(&[b'b'; 80]).unwrap();
        r.flush().unwrap();
        assert!(dir.join("s-macrdp.log.1").exists(), "archive should exist");
        // The live file now holds only the second write.
        let live = std::fs::read(dir.join("s-macrdp.log")).unwrap();
        assert_eq!(live.len(), 80);
        assert_eq!(live[0], b'b');
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn respects_max_files_cap() {
        let dir = unique_dir("cap");
        let max_files = 2;
        let mut r = Rotator::open(dir.clone(), BASE.to_string(), 50, max_files).unwrap();
        // Force several rotations.
        for _ in 0..6 {
            r.write_all(&[b'x'; 60]).unwrap();
        }
        r.flush().unwrap();
        assert!(dir.join("s-macrdp.log").exists());
        assert!(dir.join("s-macrdp.log.1").exists());
        assert!(dir.join("s-macrdp.log.2").exists());
        assert!(
            !dir.join(format!("s-macrdp.log.{}", max_files + 1)).exists(),
            "must not keep more than max_files archives"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn appends_and_seeds_counter_on_open() {
        let dir = unique_dir("seed");
        std::fs::write(dir.join("s-macrdp.log"), b"preexisting-content").unwrap();
        let r = Rotator::open(dir.clone(), BASE.to_string(), 1024, 5).unwrap();
        assert_eq!(r.written, "preexisting-content".len() as u64);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn env_parsing_falls_back_to_defaults() {
        // Absent / unset → defaults (these env vars are not set in the test env).
        assert_eq!(
            env_u64("MACRDP_LOG_MAX_BYTES_NOPE", DEFAULT_MAX_BYTES),
            DEFAULT_MAX_BYTES
        );
        assert_eq!(
            env_usize("MACRDP_LOG_MAX_FILES_NOPE", DEFAULT_MAX_FILES),
            DEFAULT_MAX_FILES
        );
    }

    #[test]
    fn custom_base_rotates_under_its_own_name() {
        let dir = unique_dir("audit-base");
        let mut r = Rotator::open(dir.clone(), "s-macrdp-audit.log".to_string(), 100, 5).unwrap();
        r.write_all(&[b'a'; 80]).unwrap();
        r.write_all(&[b'b'; 80]).unwrap(); // crosses 100 → rotates
        r.flush().unwrap();
        assert!(
            dir.join("s-macrdp-audit.log.1").exists(),
            "archives under base"
        );
        assert!(
            !dir.join("s-macrdp.log").exists(),
            "must not touch the main-log name"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn split_audit_path_variants() {
        let (d, b) = split_audit_path(Path::new("/var/log/s-macrdp-audit.log"));
        assert_eq!(d, PathBuf::from("/var/log"));
        assert_eq!(b, "s-macrdp-audit.log");
        // Bare filename → current dir.
        let (d, b) = split_audit_path(Path::new("audit.log"));
        assert_eq!(d, PathBuf::from("."));
        assert_eq!(b, "audit.log");
        // Trailing-separator directory → default filename inside it (not `/var/log/log`).
        let (d, b) = split_audit_path(Path::new("/var/log/"));
        assert_eq!(d, PathBuf::from("/var/log/"));
        assert_eq!(b, "s-macrdp-audit.log");
    }

    /// The load-bearing guarantee: the audit JSON sink receives `macrdp::audit`
    /// events at INFO **even when the operational filter is `warn`** — i.e.
    /// `RUST_LOG` can't suppress security events from the SIEM stream.
    #[test]
    fn audit_layer_bypasses_operational_filter() {
        use std::sync::{Arc, Mutex};
        use tracing_subscriber::filter::{LevelFilter, Targets};
        use tracing_subscriber::fmt::MakeWriter;
        use tracing_subscriber::layer::SubscriberExt;
        use tracing_subscriber::{EnvFilter, Layer};

        #[derive(Clone)]
        struct Buf(Arc<Mutex<Vec<u8>>>);
        struct BufW(Arc<Mutex<Vec<u8>>>);
        impl<'a> MakeWriter<'a> for Buf {
            type Writer = BufW;
            fn make_writer(&'a self) -> BufW {
                BufW(self.0.clone())
            }
        }
        impl Write for BufW {
            fn write(&mut self, b: &[u8]) -> io::Result<usize> {
                self.0.lock().unwrap().extend_from_slice(b);
                Ok(b.len())
            }
            fn flush(&mut self) -> io::Result<()> {
                Ok(())
            }
        }

        let main_buf = Buf(Arc::new(Mutex::new(Vec::new())));
        let audit_buf = Buf(Arc::new(Mutex::new(Vec::new())));

        let main_layer = tracing_subscriber::fmt::layer()
            .with_writer(main_buf.clone())
            .with_ansi(false)
            .with_filter(EnvFilter::new("warn"));
        let audit_layer = tracing_subscriber::fmt::layer()
            .json()
            .flatten_event(true)
            .with_writer(audit_buf.clone())
            .with_filter(Targets::new().with_target("macrdp::audit", LevelFilter::INFO));

        let subscriber = tracing_subscriber::registry()
            .with(main_layer)
            .with(audit_layer);
        tracing::subscriber::with_default(subscriber, || {
            tracing::info!(target: "macrdp::audit", event = "accept", src_ip = "203.0.113.5");
            tracing::info!("an operational info line");
        });

        let audit = String::from_utf8(audit_buf.0.lock().unwrap().clone()).unwrap();
        let main = String::from_utf8(main_buf.0.lock().unwrap().clone()).unwrap();
        // Reached the audit sink as JSON despite the `warn` operational filter.
        assert!(
            audit.contains("\"event\":\"accept\"") && audit.contains("203.0.113.5"),
            "audit sink should carry the event as JSON: {audit}"
        );
        // The `warn` main filter dropped both info lines from the operational sink.
        assert!(
            !main.contains("accept") && !main.contains("operational info line"),
            "main warn filter must drop info-level lines: {main}"
        );
    }

    #[test]
    fn async_writer_flushes_on_sync_and_enforces_0600() {
        let dir = unique_dir("async-flush");
        let writer = RotatingWriter::with_base(&dir, BASE.to_string(), 4096, 2).unwrap();
        {
            let mut w = writer.make_writer();
            w.write_all(b"hello async log\n").unwrap();
        }
        writer.flush_sync();
        let path = dir.join(BASE);
        let content = std::fs::read_to_string(&path).unwrap();
        assert_eq!(content, "hello async log\n");

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&path).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600, "log file must be owner-only 0600");
        }
        writer.0.close();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn async_queue_counts_and_reports_dropped_lines() {
        let dir = unique_dir("drop-count");
        let rot = Rotator::open(dir.clone(), BASE.to_string(), 64 * 1024, 2).unwrap();
        // Hold the queue lock while enqueuing past capacity (2) so drops are deterministic.
        let ch = LogChannel::spawn(rot, 2, false).unwrap();
        {
            let mut q = ch.queue.lock().unwrap();
            q.buf.push_back(b"line1\n".to_vec());
            q.buf.push_back(b"line2\n".to_vec());
            // Queue is at capacity (2); simulate shedding 3 extra events.
            q.dropped += 3;
            ch.not_empty.notify_one();
        }
        ch.flush_sync(FLUSH_SYNC_TIMEOUT);
        let content = std::fs::read_to_string(dir.join(BASE)).unwrap();
        assert!(
            content.contains("dropped 3 log event(s)"),
            "expected dropped-line notice in log, got: {content}"
        );
        assert!(content.contains("line1\n") && content.contains("line2\n"));
        ch.close();
        let _ = std::fs::remove_dir_all(&dir);
    }
}

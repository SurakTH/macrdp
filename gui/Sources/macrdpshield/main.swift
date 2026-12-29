// macrdpshield — the black shield-window helper for --shield-primary.
//
// WHY A SEPARATE PROCESS: AppKit windows are main-thread-only and need a
// pumped runloop, and macrdp's main thread is owned by tokio. Same constraint
// that forced macrdphud into its own process; this helper is deliberately
// built to the same shape (helper is the IPC *server*, macrdp is the client,
// parent-pid watchdog, no argv, env-only config).
//
// WHY A WINDOW INSTEAD OF GAMMA: the previous blanking wrote an all-black
// gamma LUT (CGSetDisplayTransferByFormula). macOS **resets the gamma tables
// on every display reconfiguration**, so a live re-mode (the client maximizing
// or moving to a different-resolution monitor) un-blanked the panel, and a
// gamma write issued *during* the reconfiguration does not stick — leaving an
// irreducible ~250 ms desktop flash that no amount of re-asserting could beat.
// A window is not gamma: it survives the reconfiguration, so there is nothing
// to re-assert and no flash.
//
// Protocol (opcode u8 + big-endian fields). Every command gets a REPLY, which
// is the part that matters: a bare write() succeeding proves only that bytes
// reached a socket buffer — not that any display was actually covered. The
// caller needs the achieved count back to decide whether it is safe to proceed.
//   SHOW(1): [exclude_count:u16] then exclude_count x [display_id:u32]
//            Shield EVERY screen except the excluded ones (i.e. except the
//            virtual display the remote client is watching). Idempotent.
//            Reply: [status:u8=0][shielded_count:u16]
//   HIDE(3): no payload. Tear every shield down.
//            Reply: [status:u8=0][shielded_count:u16=0]
//
// SHOW is phrased as an EXCLUDE list, not an include list, on purpose. An
// include list is a snapshot: a monitor plugged in (or a display waking, or one
// whose CGDirectDisplayID changed across sleep) mid-session would never be
// covered, and would quietly show the live remote desktop. Excluding the vd
// instead makes "everything else" the invariant, so the helper re-derives the
// full set from NSScreen.screens on every screen-layout change.
//
// Unknown opcode -> drop the connection so the stream resyncs (same rule as
// macrdphud). Nothing here is persistent state: no gamma, no display capture,
// so if this process dies the shields simply vanish and the panel is normal.
//
// TRUST BOUNDARY: listens on an owner-only (0600) AF_UNIX socket inside macrdp's
// 0700 per-process IPC directory (`MACRDP_SHIELD_SOCKET`), enforcing kernel peer
// UID checks (`getpeereid`). Other local users and sandboxed apps cannot reach or
// spoof shield commands; same-user unsandboxed processes remain within the local
// user trust boundary documented in docs/macos-gotchas.md.

import Cocoa
import Darwin

// Ignore SIGPIPE before any global initializers can write to stderr.
let _ignoreSigpipe: Void = {
    signal(SIGPIPE, SIG_IGN)
}()

func writeStderr(_ s: String) {
    let data = Data(s.utf8)
    data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var written = 0
        while written < raw.count {
            let n = Darwin.write(STDERR_FILENO, base.advanced(by: written), raw.count - written)
            if n > 0 {
                written += n
            } else if n < 0, errno == EINTR {
                continue
            } else {
                break
            }
        }
    }
}

let SHIELD_SOCKET_PATH: String = {
    if let s = ProcessInfo.processInfo.environment["MACRDP_SHIELD_SOCKET"], !s.isEmpty {
        return s
    }
    writeStderr("macrdpshield: MACRDP_SHIELD_SOCKET is not set — exiting\n")
    exit(1)
}()

let PARENT_PID: Int32? = ProcessInfo.processInfo.environment["MACRDP_SHIELD_PARENT"]
    .flatMap { Int32($0) }

let MAX_EXCLUDE_COUNT = 32
let COMMAND_DEADLINE_SECS: Double = 5.0

func monotonicNow() -> Double {
    var ts = timespec()
    clock_gettime(CLOCK_MONOTONIC, &ts)
    return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1_000_000_000.0
}

func logLine(_ s: String) {
    writeStderr("macrdpshield: \(s)\n")
}

// MARK: - Shield windows

/// Borderless black panel pinned above everything except the login window.
///
/// `canBecomeKey`/`canBecomeMain` are false and the style mask carries
/// `.nonactivatingPanel`: the shield must NEVER take key focus, because the
/// RDP session's synthesized keystrokes (CGEventPost) go to whatever app is
/// focused system-wide — a focus-stealing shield would swallow the remote
/// user's typing.
final class ShieldPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class ShieldController {
    private var shields: [CGDirectDisplayID: ShieldPanel] = [:]
    /// Displays never to shield — the virtual display the client is watching.
    private var excluded: Set<CGDirectDisplayID> = []
    /// Whether shielding is currently meant to be active. Held so the
    /// screen-parameters observer knows whether a layout change should
    /// re-derive shields or stay down.
    private var active = false

    /// Activate shielding, excluding `excludeIDs`. Returns the achieved count.
    func show(excluding excludeIDs: Set<CGDirectDisplayID>) -> Int {
        excluded = excludeIDs
        active = true
        return applyShields()
    }

    func hideAll() -> Int {
        active = false
        for (_, panel) in shields { panel.orderOut(nil) }
        shields.removeAll()
        logLine("HIDE -> all shields down")
        return 0
    }

    /// Re-derive the shield set from the CURRENT screen list. Called on SHOW and
    /// on every screen-parameters change, so a monitor attached mid-session (or
    /// a display waking, or one whose id changed) gets covered instead of
    /// quietly displaying the live remote desktop.
    @discardableResult
    func applyShields() -> Int {
        guard active else { return 0 }

        var live: [CGDirectDisplayID: NSScreen] = [:]
        for s in NSScreen.screens {
            let key = NSDeviceDescriptionKey("NSScreenNumber")
            guard let n = s.deviceDescription[key] as? NSNumber else { continue }
            let id = CGDirectDisplayID(n.uint32Value)
            if !excluded.contains(id) { live[id] = s }
        }

        // Drop shields for displays that are gone or newly excluded.
        for (id, panel) in shields where live[id] == nil {
            panel.orderOut(nil)
            shields.removeValue(forKey: id)
        }
        // Add/refit the rest.
        for (id, screen) in live {
            if let existing = shields[id] {
                existing.setFrame(screen.frame, display: true)
                existing.orderFrontRegardless()
            } else {
                let panel = makePanel(on: screen)
                shields[id] = panel
                logLine("shielded display \(id)")
            }
        }
        logLine("SHOW -> \(shields.count) shield(s) up, \(excluded.count) excluded")
        return shields.count
    }

    private func makePanel(on screen: NSScreen) -> ShieldPanel {
        let panel = ShieldPanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false,
            screen: screen
        )
        panel.backgroundColor = .black
        panel.isOpaque = true
        panel.hasShadow = false
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        // Swallow local clicks so someone at the machine cannot poke the
        // desktop that is still being composited underneath the shield.
        // NOTE this only covers clicks landing ON the shield: the pointer is no
        // longer confined (that was the capture's doing), so it can still be
        // walked onto the virtual display, which is deliberately not shielded.
        panel.ignoresMouseEvents = false
        panel.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        panel.collectionBehavior = [
            .canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary,
        ]
        panel.setFrame(screen.frame, display: true)
        // orderFrontRegardless, never makeKey — see ShieldPanel's note.
        panel.orderFrontRegardless()
        return panel
    }
}

// MARK: - IPC (this process is the SERVER; macrdp connects as a client)

enum ShieldCommand {
    case show(Set<CGDirectDisplayID>)
    case hide
}

final class IpcServer {
    /// Returns the achieved shield count, which is sent back as the reply.
    private let onCommand: (ShieldCommand) -> Int

    init(onCommand: @escaping (ShieldCommand) -> Int) {
        self.onCommand = onCommand
    }

    func start() {
        Thread.detachNewThread { [weak self] in self?.run() }
    }

    private func run() {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            logLine("socket(AF_UNIX) failed — exiting")
            exit(1)
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(SHIELD_SOCKET_PATH.utf8)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard !pathBytes.isEmpty && pathBytes.count <= maxPathLen else {
            logLine("socket path too long (\(pathBytes.count) > \(maxPathLen)) — exiting")
            close(fd)
            exit(1)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for i in 0..<pathBytes.count {
                raw[i] = pathBytes[i]
            }
        }
        // Only unlink a pre-existing Unix socket (refuse to unlink regular files
        // or symlinks if invoked standalone with a custom MACRDP_SHIELD_SOCKET).
        var existingStat = stat()
        if lstat(SHIELD_SOCKET_PATH, &existingStat) == 0 {
            guard (existingStat.st_mode & S_IFMT) == S_IFSOCK else {
                logLine("refusing to unlink non-socket at \(SHIELD_SOCKET_PATH) — exiting")
                close(fd)
                exit(1)
            }
            _ = unlink(SHIELD_SOCKET_PATH)
        }

        // Set umask 0177 around bind() so the socket is created 0600 atomically.
        let prevMask = umask(0o177)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        _ = umask(prevMask)
        guard bound == 0 else {
            logLine("bind(\(SHIELD_SOCKET_PATH)) failed: \(String(cString: strerror(errno))) — exiting")
            close(fd)
            exit(1)
        }
        guard chmod(SHIELD_SOCKET_PATH, 0o600) == 0 else {
            logLine("chmod 0600 on \(SHIELD_SOCKET_PATH) failed — exiting")
            _ = unlink(SHIELD_SOCKET_PATH)
            close(fd)
            exit(1)
        }
        guard listen(fd, 4) == 0 else {
            logLine("listen() failed — exiting")
            _ = unlink(SHIELD_SOCKET_PATH)
            close(fd)
            exit(1)
        }
        logLine("listening on \(SHIELD_SOCKET_PATH)")

        let myUid = geteuid()
        while true {
            let conn = accept(fd, nil, nil)
            if conn < 0 {
                if errno == EBADF || errno == EINVAL {
                    logLine("listen fd closed/invalid — exiting")
                    exit(1)
                }
                Thread.sleep(forTimeInterval: 0.05)
                continue
            }
            var peerUid: uid_t = 0
            var peerGid: gid_t = 0
            guard getpeereid(conn, &peerUid, &peerGid) == 0 && peerUid == myUid else {
                logLine("rejected peer with mismatched UID")
                close(conn)
                continue
            }
            var one: Int32 = 1
            setsockopt(conn, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            var rtv = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(conn, SOL_SOCKET, SO_RCVTIMEO, &rtv, socklen_t(MemoryLayout<timeval>.size))
            var stv = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(conn, SOL_SOCKET, SO_SNDTIMEO, &stv, socklen_t(MemoryLayout<timeval>.size))
            serve(conn)
            close(conn)
        }
    }

    private func readFull(_ fd: Int32, _ count: Int, deadline: Double) -> [UInt8]? {
        if count == 0 { return [] }
        var buf = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            if monotonicNow() > deadline { return nil }
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                recv(fd, raw.baseAddress!.advanced(by: got), count - got, 0)
            }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return nil }
            got += n
        }
        return buf
    }

    private func be16(_ b: [UInt8], _ i: Int) -> UInt16 {
        (UInt16(b[i]) << 8) | UInt16(b[i + 1])
    }

    private func be32(_ b: [UInt8], _ i: Int) -> UInt32 {
        (UInt32(b[i]) << 24) | (UInt32(b[i + 1]) << 16) | (UInt32(b[i + 2]) << 8) | UInt32(b[i + 3])
    }

    private func reply(_ fd: Int32, count: Int) {
        let c = UInt16(clamping: count)
        let out: [UInt8] = [0, UInt8(c >> 8), UInt8(c & 0xff)]
        _ = out.withUnsafeBytes { raw in send(fd, raw.baseAddress!, raw.count, 0) }
    }

    private func serve(_ conn: Int32) {
        while true {
            let deadline = monotonicNow() + COMMAND_DEADLINE_SECS
            guard let op = readFull(conn, 1, deadline: deadline) else { return }
            switch op[0] {
            case 1:  // SHOW
                guard let head = readFull(conn, 2, deadline: deadline) else { return }
                let count = Int(be16(head, 0))
                guard count <= MAX_EXCLUDE_COUNT else {
                    logLine("SHOW rejected: exclude_count \(count) exceeds \(MAX_EXCLUDE_COUNT)")
                    return
                }
                var ids = Set<CGDirectDisplayID>()
                for _ in 0..<count {
                    guard let raw = readFull(conn, 4, deadline: deadline) else { return }
                    ids.insert(CGDirectDisplayID(be32(raw, 0)))
                }
                reply(conn, count: emit(.show(ids)))
            case 3:  // HIDE
                reply(conn, count: emit(.hide))
            default:
                // Unknown opcode: drop the connection so the stream resyncs.
                return
            }
        }
    }

    /// Run the command on the main thread (AppKit is main-thread-only) and wait
    /// for its result, so the reply carries the ACHIEVED count rather than an
    /// optimistic acknowledgement. `sync` is safe here: this runs on the IPC
    /// thread, never on main.
    private func emit(_ cmd: ShieldCommand) -> Int {
        var result = 0
        DispatchQueue.main.sync { result = self.onCommand(cmd) }
        return result
    }
}

// MARK: - Parent watchdog

/// Exit immediately if macrdp dies (via kqueue EVFILT_PROC NOTE_EXIT), so a
/// crashed parent cannot leave a black screen stranded over the user's desktop
/// with no way to dismiss it. This is the single most safety-critical line in
/// the helper.
func watchParent(_ pid: Int32) {
    let initialPPID = getppid()
    if initialPPID == 1 && pid != 1 {
        logLine("parent \(pid) is gone — exiting")
        _ = unlink(SHIELD_SOCKET_PATH)
        _exit(0)
    }
    let enforcePPID = (initialPPID == pid)
    Thread.detachNewThread {
        let kq = kqueue()
        if kq >= 0 {
            var ev = kevent(
                ident: UInt(pid),
                filter: Int16(EVFILT_PROC),
                flags: UInt16(EV_ADD | EV_ONESHOT),
                fflags: UInt32(NOTE_EXIT),
                data: 0,
                udata: nil
            )
            var out = kevent()
            let reg = kevent(kq, &ev, 1, nil, 0, nil)
            let alive = reg == 0 && kill(pid, 0) == 0 && (!enforcePPID || getppid() == pid)
            if alive {
                while true {
                    let n = kevent(kq, nil, 0, &out, 1, nil)
                    if n > 0 || (n < 0 && errno != EINTR) {
                        break
                    }
                }
            }
            close(kq)
            logLine("parent \(pid) is gone — exiting")
            _ = unlink(SHIELD_SOCKET_PATH)
            _exit(0)
        }
        while true {
            if kill(pid, 0) != 0 || (enforcePPID && getppid() != pid) {
                logLine("parent \(pid) is gone — exiting")
                _ = unlink(SHIELD_SOCKET_PATH)
                _exit(0)
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
    }
}

// MARK: - Entry

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let controller = ShieldController()

// Re-derive shields whenever the screen layout changes: a display attached,
// removed, woken, or re-moded. This is what covers a monitor plugged in
// mid-session. macrdp ALSO pushes a SHOW from its capture path after a
// virtual-display re-mode, because the private CGVirtualDisplay applySettings
// is known not to emit a public reconfiguration event (see the removed-callback
// NOTE in src/virtual_display/mod.rs) and this notification may likewise not
// fire for it.
NotificationCenter.default.addObserver(
    forName: NSApplication.didChangeScreenParametersNotification,
    object: nil,
    queue: .main
) { _ in
    controller.applyShields()
}

let server = IpcServer { cmd in
    switch cmd {
    case .show(let excluded): return controller.show(excluding: excluded)
    case .hide: return controller.hideAll()
    }
}
server.start()

if let pid = PARENT_PID { watchParent(pid) }

app.run()

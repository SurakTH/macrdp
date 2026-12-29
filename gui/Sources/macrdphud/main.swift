// macrdp app-switcher HUD helper.
//
// A tiny AppKit process that draws a non-activating overlay panel showing the
// macrdp app switcher (Cmd+Tab / Option+Tab). macrdp captures the whole display
// via ScreenCaptureKit with NO window exclusions, so this real on-screen panel is
// captured for free and the remote RDP client sees it — at zero per-frame cost to
// macrdp's capture loop (unlike the old in-frame composited overlay).
//
// It must be a separate process because AppKit UI needs the main thread + a pumped
// runloop, and macrdp's main thread is owned by tokio with no AppKit runloop.
//
// IPC: listens on an owner-only (0600) AF_UNIX socket at $MACRDP_HUD_SOCKET
// inside macrdp's 0700 per-process IPC directory, verifying peer UID via
// getpeereid. macrdp connects and pushes framed commands (opcode u8, big-endian):
//   SHOW(1):    [display_id:u32][cursor:u16][count:u16] then count×([pid:i32][name_len:u16][name_utf8])
//   ADVANCE(2): [cursor:u16]
//   HIDE(3):    (no payload)
// Best-effort: macrdp fire-and-forgets; if we're down the switch still works.

import AppKit
import Darwin
import UniformTypeIdentifiers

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

let HUD_SOCKET_PATH: String = {
    if let s = ProcessInfo.processInfo.environment["MACRDP_HUD_SOCKET"], !s.isEmpty {
        return s
    }
    writeStderr("hud: MACRDP_HUD_SOCKET is not set — exiting\n")
    exit(1)
}()

// Parent (macrdp) pid to watch; if set and the parent dies, we exit so no stray
// helper lingers. macrdp passes MACRDP_HUD_PARENT.
let PARENT_PID: pid_t? = ProcessInfo.processInfo.environment["MACRDP_HUD_PARENT"].flatMap { Int32($0) }

let MAX_HUD_APPS = 128
let MAX_HUD_NAME_BYTES = 256
let HUD_COMMAND_DEADLINE_SECS: Double = 5.0

func monotonicNow() -> Double {
    var ts = timespec()
    clock_gettime(CLOCK_MONOTONIC, &ts)
    return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1_000_000_000.0
}

struct AppEntry {
    let pid: pid_t
    let name: String
}

enum HudCommand {
    case show(displayID: CGDirectDisplayID, cursor: Int, apps: [AppEntry])
    case advance(cursor: Int)
    case hide
}

// MARK: - Overlay view (icon row, native Cmd+Tab look)

struct HudItem {
    let name: String
    let icon: NSImage
}

final class HudView: NSView {
    var items: [HudItem] = []
    var cursor: Int = 0

    // Icon edge is chosen per-SHOW so the row always fits the display (native
    // Cmd+Tab shrinks the icons when many apps are open); see `iconEdge(for:in:)`.
    var iconEdge: CGFloat = defaultIcon

    static let defaultIcon: CGFloat = 144 // few-apps size (native uses a large icon)
    static let minIcon: CGFloat = 32     // floor when many apps are open
    static let cellPad: CGFloat = 12     // padding around each icon (also the highlight inset)
    static let gap: CGFloat = 8
    static let outer: CGFloat = 20       // panel margin
    static let nameH: CGFloat = 28       // selected-name label strip below the row
    static let corner: CGFloat = 28      // panel corner radius (matches the blur mask)

    var cell: CGFloat { iconEdge + Self.cellPad * 2 }

    func size(for count: Int) -> NSSize {
        let n = max(count, 1)
        let w = Self.outer * 2 + CGFloat(n) * cell + CGFloat(n - 1) * Self.gap
        return NSSize(width: w, height: Self.outer * 2 + cell + Self.nameH)
    }

    // Largest icon edge (<= defaultIcon) that keeps `count` cells within `avail`
    // px of width, floored at minIcon. Invert the width formula for the icon:
    //   avail = outer*2 + count*(icon + cellPad*2) + (count-1)*gap
    static func iconEdge(for count: Int, in avail: CGFloat) -> CGFloat {
        let n = CGFloat(max(count, 1))
        let fixed = outer * 2 + (n - 1) * gap + n * cellPad * 2
        let fit = (avail - fixed) / n
        return max(minIcon, min(defaultIcon, fit))
    }

    override var isFlipped: Bool { false } // bottom-left origin

    override func draw(_ dirtyRect: NSRect) {
        let n = items.count
        guard n > 0 else { return }
        let rowY = Self.outer + Self.nameH // icons sit above the name strip
        for (i, item) in items.enumerated() {
            let cx = Self.outer + CGFloat(i) * (cell + Self.gap)
            let cellRect = NSRect(x: cx, y: rowY, width: cell, height: cell)
            if i == cursor {
                // Dark rounded tile BEHIND the icon: it fills the icon's own
                // transparent margin (so there's no light gap around the icon) and
                // extends `border` px past the icon as the ring. Drawn before the
                // icon so the icon sits on top of it. border=0 => the visible dark
                // is just the icon's built-in padding (thinnest with no gap).
                let border: CGFloat = 0
                let tileRect = cellRect.insetBy(dx: Self.cellPad - border, dy: Self.cellPad - border)
                let radius = cell * 0.2
                let fill = NSBezierPath(roundedRect: tileRect, xRadius: radius, yRadius: radius)
                NSColor(white: 0.22, alpha: 0.6).setFill() // dark, translucent
                fill.fill()
            }
            let iconRect = cellRect.insetBy(dx: Self.cellPad, dy: Self.cellPad)
            item.icon.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1.0)
        }
        // Selected app's name, in dark text centered UNDER the selected icon
        // (native light-switcher behavior), clamped within the panel.
        if cursor >= 0, cursor < n {
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            style.lineBreakMode = .byTruncatingTail
            let attrs: [NSAttributedString.Key: Any] = [
                .foregroundColor: NSColor(white: 0.0, alpha: 0.85),
                .font: NSFont.systemFont(ofSize: 15, weight: .medium),
                .paragraphStyle: style,
            ]
            // Vertically center the single line in the bottom name strip.
            let lineH = (attrs[.font] as! NSFont).ascender - (attrs[.font] as! NSFont).descender
            let stripY = Self.outer + (Self.nameH - lineH) / 2
            let selCenterX = Self.outer + CGFloat(cursor) * (cell + Self.gap) + cell / 2
            // Size the label to the actual text and center it EXACTLY under the
            // selected icon; only clamp when the text would overflow the panel
            // (so a long name near an edge still centers on the icon otherwise).
            let name = items[cursor].name as NSString
            let maxW = bounds.width - Self.outer * 2
            let textW = min(name.size(withAttributes: attrs).width.rounded(.up), maxW)
            var tx = selCenterX - textW / 2
            tx = max(Self.outer, min(tx, bounds.width - Self.outer - textW))
            let strip = NSRect(x: tx, y: stripY, width: textW, height: lineH)
            name.draw(in: strip, withAttributes: attrs)
        }
    }
}

// MARK: - Non-activating panel

final class HudPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Controller

final class HudController {
    private var panel: HudPanel?
    private let view = HudView()
    // Bounded LRU icon cache keyed by bundle path/ID rather than raw PID so
    // long-running sessions never leak icons and PID reuse never serves stale icons.
    private static let maxIconCacheEntries = 64
    private var iconCache: [String: NSImage] = [:]
    private var iconCacheOrder: [String] = []
    private lazy var genericIcon: NSImage = NSWorkspace.shared.icon(for: .applicationBundle)

    private func touchIconCacheKey(_ key: String) {
        if let idx = iconCacheOrder.firstIndex(of: key) {
            iconCacheOrder.remove(at: idx)
        }
        iconCacheOrder.append(key)
    }

    private func storeIcon(_ image: NSImage, forKey key: String) {
        iconCache[key] = image
        touchIconCacheKey(key)
        while iconCacheOrder.count > Self.maxIconCacheEntries {
            let evicted = iconCacheOrder.removeFirst()
            iconCache.removeValue(forKey: evicted)
        }
    }

    private func icon(forPid pid: pid_t) -> NSImage {
        guard let app = NSRunningApplication(processIdentifier: pid) else {
            return genericIcon
        }
        let bundlePath = app.bundleURL?.path
        let cacheKey = bundlePath ?? app.bundleIdentifier
        if let key = cacheKey, let cached = iconCache[key] {
            touchIconCacheKey(key)
            return cached
        }
        var img: NSImage?
        if let path = bundlePath {
            img = NSWorkspace.shared.icon(forFile: path) // reliable, non-nil for a real path
        }
        if img == nil { img = app.icon } // fallback for bundle-less procs
        let resolved = img ?? genericIcon
        if let key = cacheKey {
            storeIcon(resolved, forKey: key)
        }
        return resolved
    }

    func apply(_ cmd: HudCommand) {
        switch cmd {
        case let .show(displayID, cursor, apps):
            show(displayID: displayID, cursor: cursor, apps: apps)
        case let .advance(cursor):
            view.cursor = cursor
            view.needsDisplay = true
        case .hide:
            panel?.orderOut(nil)
        }
    }

    private func ensurePanel() -> HudPanel {
        if let p = panel { return p }
        let p = HudPanel(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 80),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)
        p.level = .popUpMenu
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]

        // Rounded translucent light slab, styled to read as the native Cmd+Tab
        // switcher: continuous (squircle) corner + a faint hairline border.
        let blur = NSVisualEffectView()
        blur.material = .popover // light translucent panel (matches the native switcher)
        blur.appearance = NSAppearance(named: .vibrantLight) // keep it light regardless of desktop
        blur.state = .active
        blur.blendingMode = .behindWindow
        blur.alphaValue = 0.72 // more see-through than .popover's default (icons/text stay solid)
        blur.wantsLayer = true
        blur.layer?.cornerRadius = HudView.corner
        blur.layer?.cornerCurve = .continuous
        blur.layer?.masksToBounds = true
        blur.layer?.borderWidth = 1
        blur.layer?.borderColor = NSColor(white: 0.0, alpha: 0.10).cgColor
        blur.translatesAutoresizingMaskIntoConstraints = false
        view.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(blur)
        container.addSubview(view)
        NSLayoutConstraint.activate([
            blur.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            blur.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            blur.topAnchor.constraint(equalTo: container.topAnchor),
            blur.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        p.contentView = container
        panel = p
        return p
    }

    private func screen(for displayID: CGDirectDisplayID) -> NSScreen? {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return NSScreen.screens.first {
            ($0.deviceDescription[key] as? NSNumber)?.uint32Value == displayID
        }
    }

    private func show(displayID: CGDirectDisplayID, cursor: Int, apps: [AppEntry]) {
        let p = ensurePanel()
        // Resolve each app's icon (main thread) via the cache → bundle on disk.
        let items = apps.map { HudItem(name: $0.name, icon: icon(forPid: $0.pid)) }
        view.items = items
        view.cursor = min(max(cursor, 0), max(items.count - 1, 0))

        // NSScreen.frame is already global Cocoa (bottom-left) coords — no
        // CG→Cocoa conversion needed. Fall back to the main screen.
        let scr = screen(for: displayID) ?? NSScreen.main ?? NSScreen.screens.first
        let f = scr?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        // Shrink the icons so the switcher stays within ~80% of the display width
        // when many apps are open (native behavior); large icons for a few apps.
        view.iconEdge = HudView.iconEdge(for: items.count, in: f.width * 0.8)
        view.needsDisplay = true

        let size = view.size(for: items.count)
        let origin = NSPoint(x: f.midX - size.width / 2, y: f.midY - size.height / 2)
        p.setFrame(NSRect(origin: origin, size: size), display: true)
        // orderFrontRegardless, never makeKey — must not steal focus from the
        // app macrdp just AX-activated.
        p.orderFrontRegardless()
    }
}

// MARK: - Loopback IPC server (BSD sockets on a background thread)

final class IpcServer {
    private let onCommand: (HudCommand) -> Void

    init(onCommand: @escaping (HudCommand) -> Void) {
        self.onCommand = onCommand
    }

    func start() {
        Thread.detachNewThread { [weak self] in self?.run() }
    }

    private func run() {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            writeStderr("hud: socket(AF_UNIX) failed — exiting\n")
            exit(1)
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(HUD_SOCKET_PATH.utf8)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard !pathBytes.isEmpty && pathBytes.count <= maxPathLen else {
            writeStderr("hud: socket path too long — exiting\n")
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
        // or symlinks if invoked standalone with a custom MACRDP_HUD_SOCKET).
        var existingStat = stat()
        if lstat(HUD_SOCKET_PATH, &existingStat) == 0 {
            guard (existingStat.st_mode & S_IFMT) == S_IFSOCK else {
                writeStderr("hud: refusing to unlink non-socket at \(HUD_SOCKET_PATH) — exiting\n")
                close(fd)
                exit(1)
            }
            _ = unlink(HUD_SOCKET_PATH)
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
            writeStderr("hud: bind(\(HUD_SOCKET_PATH)) failed: \(String(cString: strerror(errno))) — exiting\n")
            close(fd)
            exit(1)
        }
        guard chmod(HUD_SOCKET_PATH, 0o600) == 0 else {
            writeStderr("hud: chmod 0600 failed — exiting\n")
            _ = unlink(HUD_SOCKET_PATH)
            close(fd)
            exit(1)
        }
        guard listen(fd, 4) == 0 else {
            writeStderr("hud: listen() failed — exiting\n")
            _ = unlink(HUD_SOCKET_PATH)
            close(fd)
            exit(1)
        }
        writeStderr("hud: listening on \(HUD_SOCKET_PATH)\n")

        let myUid = geteuid()
        while true {
            let conn = accept(fd, nil, nil)
            if conn < 0 {
                if errno == EBADF || errno == EINVAL {
                    exit(1)
                }
                Thread.sleep(forTimeInterval: 0.05)
                continue
            }
            var peerUid: uid_t = 0
            var peerGid: gid_t = 0
            guard getpeereid(conn, &peerUid, &peerGid) == 0 && peerUid == myUid else {
                close(conn)
                continue
            }
            var one: Int32 = 1
            setsockopt(conn, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            var stv = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(conn, SOL_SOCKET, SO_SNDTIMEO, &stv, socklen_t(MemoryLayout<timeval>.size))
            serve(conn)
            close(conn)
        }
    }

    private func setRecvTimeout(_ fd: Int32, seconds: Int) {
        var rtv = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &rtv, socklen_t(MemoryLayout<timeval>.size))
    }

    private func readOpcodeIdle(_ fd: Int32) -> UInt8? {
        setRecvTimeout(fd, seconds: 0)
        var byte: UInt8 = 0
        while true {
            let n = recv(fd, &byte, 1, 0)
            if n == 1 { return byte }
            if n < 0 && errno == EINTR { continue }
            return nil
        }
    }

    private func readFull(_ fd: Int32, _ count: Int, deadline: Double) -> Data? {
        if count == 0 { return Data() }
        var buf = Data(count: count)
        var got = 0
        let ok = buf.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Bool in
            let base = raw.baseAddress!
            while got < count {
                if monotonicNow() > deadline { return false }
                let n = recv(fd, base + got, count - got, 0)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                got += n
            }
            return true
        }
        return ok ? buf : nil
    }

    private func be16(_ d: Data, _ off: Int) -> Int { Int(d[off]) << 8 | Int(d[off + 1]) }
    private func be32(_ d: Data, _ off: Int) -> UInt32 {
        (UInt32(d[off]) << 24) | (UInt32(d[off + 1]) << 16) | (UInt32(d[off + 2]) << 8) | UInt32(d[off + 3])
    }
    private func i32(_ d: Data, _ off: Int) -> Int32 { Int32(bitPattern: be32(d, off)) }

    private func serve(_ fd: Int32) {
        while true {
            // Wait indefinitely between commands so macrdp's persistent
            // UnixStream stays open across idle periods; once an opcode arrives,
            // enforce SO_RCVTIMEO + HUD_COMMAND_DEADLINE_SECS for the payload.
            guard let op = readOpcodeIdle(fd) else { return }
            setRecvTimeout(fd, seconds: 5)
            let deadline = monotonicNow() + HUD_COMMAND_DEADLINE_SECS
            switch op {
            case 1: // SHOW
                guard let head = readFull(fd, 8, deadline: deadline) else { return }
                let displayID = be32(head, 0)
                let cursor = be16(head, 4)
                let count = be16(head, 6)
                guard count <= MAX_HUD_APPS else { return }
                var apps: [AppEntry] = []
                apps.reserveCapacity(count)
                for _ in 0..<count {
                    guard let ph = readFull(fd, 6, deadline: deadline) else { return }
                    let pid = i32(ph, 0)
                    let nlen = be16(ph, 4)
                    guard nlen <= MAX_HUD_NAME_BYTES else { return }
                    let name: String
                    if nlen > 0 {
                        guard let nb = readFull(fd, nlen, deadline: deadline) else { return }
                        name = String(data: nb, encoding: .utf8) ?? "?"
                    } else {
                        name = "?"
                    }
                    apps.append(AppEntry(pid: pid, name: name))
                }
                emit(.show(displayID: displayID, cursor: cursor, apps: apps))
            case 2: // ADVANCE
                guard let b = readFull(fd, 2, deadline: deadline) else { return }
                emit(.advance(cursor: be16(b, 0)))
            case 3: // HIDE
                emit(.hide)
            default:
                return // unknown opcode → resync by dropping the connection
            }
        }
    }

    private func emit(_ cmd: HudCommand) {
        DispatchQueue.main.async { self.onCommand(cmd) }
    }
}

// MARK: - Parent-death watch (kqueue EVFILT_PROC NOTE_EXIT + ppid fallback)

func watchParent(_ pid: pid_t) {
    let initialPPID = getppid()
    if initialPPID == 1 && pid != 1 {
        _ = unlink(HUD_SOCKET_PATH)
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
            _ = unlink(HUD_SOCKET_PATH)
            _exit(0)
        }
        // Fallback if kqueue creation failed.
        while true {
            if kill(pid, 0) != 0 || (enforcePPID && getppid() != pid) {
                _ = unlink(HUD_SOCKET_PATH)
                _exit(0)
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
    }
}

// MARK: - Entry

let app = NSApplication.shared
app.setActivationPolicy(.accessory) // no Dock icon; safe runloop. (.prohibited is a post-spike option)
let controller = HudController()
let server = IpcServer { controller.apply($0) }
server.start()
if let pp = PARENT_PID { watchParent(pp) }
app.run()

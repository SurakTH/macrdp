import AppKit
import ControllerCore
import Darwin
import os
import Security
import UniformTypeIdentifiers

private let trayLogger = Logger(subsystem: "io.github.surakth.macrdp.controller", category: "menubar")

enum ServerAction: Equatable {
    case start
    case restart
    case stop
    case repair

    var progressTitle: String {
        switch self {
        case .start: return "Starting…"
        case .restart: return "Restarting…"
        case .stop: return "Stopping…"
        case .repair: return "Repairing…"
        }
    }
}

struct ServerActionResult {
    let success: Bool
    let message: String
    let running: Bool
    let repaired: Bool
    let needsPermissionAttention: Bool
    let cancelled: Bool
    let waitingForPassword: Bool

    init(
        success: Bool,
        message: String,
        running: Bool,
        repaired: Bool,
        needsPermissionAttention: Bool,
        cancelled: Bool = false,
        waitingForPassword: Bool = false
    ) {
        self.success = success
        self.message = message
        self.running = running
        self.repaired = repaired
        self.needsPermissionAttention = needsPermissionAttention
        self.cancelled = cancelled
        self.waitingForPassword = waitingForPassword
    }
}

private final class ProcessOutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func store(_ value: Data) {
        lock.lock()
        data = value
        lock.unlock()
    }

    func string() -> String {
        lock.lock()
        defer { lock.unlock() }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

private struct StartupLogMarker {
    let main: UInt64
    let stderr: UInt64
}

// macrdp Controller: a menu-bar app that controls the macrdp LaunchAgent
// (label io.github.surakth.macrdp by default in this fork)
// and toggles flags in config.env. Quitting stops the server by default
// (with a "Quit Controller Only" menu option to leave it running). It needs
// no TCC grants of its own (it only runs `launchctl`, opens URLs, and edits
// files in the user's own Library); the Screen Recording / Accessibility
// grants belong to the macrdp binary.

final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate, @unchecked Sendable {
    // Lazy fallback status item used only when running unbundled without the
    // embedded `S MacRDP Menu.app` helper.
    lazy var statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private var menuBarBridge: MenuBarHelperBridge?
    private var usesMenuBarHelper = false

    /// The server's LaunchAgent label, derived from this controller's own bundle
    /// id by stripping the ".controller" suffix — so whatever BUNDLE_PREFIX the
    /// app was built with, the controller drives the matching agent. Falls back
    /// to the default prefix for unbundled `swift run` during development.
    let label: String = {
        if let bid = Bundle.main.bundleIdentifier, bid.hasSuffix(".controller") {
            return String(bid.dropLast(".controller".count))
        }
        return "io.github.surakth.macrdp"
    }()

    var uid: String { String(getuid()) }
    var domain: String { "gui/\(uid)" }
    var service: String { "gui/\(uid)/\(label)" }

    var home: URL { FileManager.default.homeDirectoryForCurrentUser }
    var configURL: URL { home.appendingPathComponent("Library/Application Support/s-macrdp/config.env") }
    /// Operational server log file, honoring a valid `LOG_DIR` override in
    /// `config.env` (matching `macrdp --config`) with fallback to `~/Library/Logs`.
    var logURL: URL { resolvedLogDirectory().appendingPathComponent("s-macrdp.log") }
    // The server owns + rotates s-macrdp.log itself; stderr (panics, pre-logging
    // startup errors) goes to a small separate file.
    var errLogURL: URL { home.appendingPathComponent("Library/Logs/s-macrdp.err.log") }
    var plistURL: URL { home.appendingPathComponent("Library/LaunchAgents/\(label).plist") }

    private let statusMenu = NSMenu()
    var timer: Timer?

    private func resolvedLogDirectory() -> URL {
        let defaultDir = home.appendingPathComponent("Library/Logs")
        guard let raw = readConfig()["LOG_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              raw.rangeOfCharacter(from: .controlCharacters) == nil else {
            return defaultDir
        }
        let expanded = (raw as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return defaultDir }
        return URL(fileURLWithPath: expanded, isDirectory: true)
    }
    private let lifecycleQueue = DispatchQueue(label: "io.github.surakth.macrdp.controller.lifecycle",
                                               qos: .userInitiated)
    private(set) var activeServerAction: ServerAction?
    private var cachedAgentState: (loaded: Bool, pid: Int?) = (false, nil)
    private var cachedHasKeychainPassword = true
    private var cachedVersionComparison = VersionComparison(controller: .unknown, server: nil)
    private var cachedCredentialStatus: CredentialStatus?
    private var cachedLastServerError: String?
    private let targetCacheLock = NSLock()
    private var cachedConnectionTarget: (key: String, value: String, expiresAt: TimeInterval)?
    private let permCacheLock = NSLock()
    private var cachedLogPermissions: (pid: Int, size: UInt64, inode: UInt64, screen: Bool?, accessibility: Bool?)?
    private var installerInFlight = false
    private var glyphRefreshInFlight = false
    private var updateCheckInFlight = false
    private var passwordPromptInFlight = false
    private var quitStopsServer = true
    private var terminating = false
    private struct FileFingerprint: Equatable {
        let dev: dev_t
        let inode: UInt64
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
        let ctimeSec: Int
        let ctimeNsec: Int

        static func capture(atPath path: String) -> FileFingerprint? {
            var st = stat()
            guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
                return nil
            }
            return FileFingerprint(
                dev: st.st_dev,
                inode: UInt64(st.st_ino),
                size: st.st_size,
                mtimeSec: st.st_mtimespec.tv_sec,
                mtimeNsec: st.st_mtimespec.tv_nsec,
                ctimeSec: st.st_ctimespec.tv_sec,
                ctimeNsec: st.st_ctimespec.tv_nsec
            )
        }
    }

    private struct VerifiedBundleCacheEntry {
        let bin: FileFingerprint
        let plist: FileFingerprint
        let codeResources: FileFingerprint
        let valid: Bool
    }

    private static let cachedOwnTeamID: String? = PasswordKeychain.teamIdentifier(atPath: Bundle.main.bundlePath)
    private let serverBundleCacheLock = NSLock()
    private var cachedVerifiedServerBundles: [String: VerifiedBundleCacheEntry] = [:]
    private var fallbackMenuIsOpen = false
    private var fallbackNeedsMenuRebuild = false
    var cachedServerRunning: Bool { cachedAgentState.pid != nil }
    var cachedAgentStateSnapshot: (loaded: Bool, pid: Int?) { cachedAgentState }

    /// The tabbed Settings window (SettingsWindow.swift); nil while closed.
    var settingsWindowController: SettingsWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
        // Run permanently as a standard `.regular` macOS application (persistent
        // Dock icon, Cmd+Tab, normal NSWindow). The Menu Bar icon lives in the
        // embedded `LSUIElement` helper (`S MacRDP Menu.app`) so Full Screen
        // Space clicks always open the dropdown without activation-policy bugs.
        NSApp.setActivationPolicy(.regular)
        installMainMenu()

        let bridge = MenuBarHelperBridge(
            onAction: { [weak self] action in
                self?.handleMenuBarAction(action)
            },
            onFallbackRequired: { [weak self] in
                self?.activateFallbackStatusItem()
            }
        )
        if bridge.start() {
            menuBarBridge = bridge
            usesMenuBarHelper = true
        } else {
            activateFallbackStatusItem()
        }

        cachedVersionComparison = VersionComparison(controller: controllerVersionInfo(), server: nil)
        rebuildMenu()
        refreshGlyph()
        timer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            self?.refreshGlyph()
        }
        DispatchQueue.main.async { [weak self] in
            self?.showSettings()
            self?.showMissingPasswordPromptIfNeeded()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        menuBarBridge?.stop()
    }

    private func activateFallbackStatusItem() {
        usesMenuBarHelper = false
        let bundleID = Bundle.main.bundleIdentifier ?? "io.github.surakth.macrdp.controller"
        statusItem.autosaveName = "\(bundleID).statusItem"
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "display", accessibilityDescription: "S' MacRDP Controller")
            button.image?.isTemplate = true
        }
        statusMenu.delegate = self
        statusItem.menu = statusMenu
        rebuildMenu()
    }

    /// Run a block directly on the Main CFRunLoop (outside DispatchQueue.main's
    /// serial drain) so modal alerts never freeze DispatchQueue.main / @MainActor
    /// updates and completion replies still execute inside nested runloops.
    /// Defaults to `.defaultMode` so modals never stack re-entrantly; pass
    /// `.commonModes` when replying to an active nested loop like `_shouldTerminate`.
    static func runOnMainRunLoop(
        mode: CFRunLoopMode = .defaultMode,
        _ block: @escaping () -> Void
    ) {
        CFRunLoopPerformBlock(CFRunLoopGetMain(), mode.rawValue, block)
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    /// Reply to an async `applicationShouldTerminate` check and wake AppKit's
    /// main event loop immediately so background Quit (e.g. from `macrdpmenu`
    /// while another app is Full Screen) never stalls waiting for the next event.
    private static func replyToTermination(_ shouldTerminate: Bool) {
        NSApp.reply(toApplicationShouldTerminate: shouldTerminate)
        if let wakeup = NSEvent.otherEvent(
            with: .applicationDefined,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            subtype: 0,
            data1: 0,
            data2: 0
        ) {
            NSApp.postEvent(wakeup, atStart: true)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Wait for an in-flight termination check or stopServerNow() instead of
        // letting a second Cmd+Q exit prematurely while the server is running.
        if terminating { return .terminateLater }
        let hasUnsavedChanges = settingsWindowController?.model.isDirty == true
        if !quitStopsServer {
            if hasUnsavedChanges {
                terminating = true
                let a = NSAlert()
                a.messageText = "Discard unsaved changes?"
                a.informativeText = "Some settings haven't been applied yet. Quit and discard them?"
                a.addButton(withTitle: "Discard & Quit")
                a.addButton(withTitle: "Cancel")
                NSApp.activate(ignoringOtherApps: true)
                if a.runModal() != .alertFirstButtonReturn {
                    quitStopsServer = true
                    terminating = false
                    return .terminateCancel
                }
            }
            return .terminateNow
        }

        // Inspect live LaunchAgent and active RDP session state off the main
        // thread so a quick Cmd+Q never blocks AppKit and never misses a
        // running server before the first glyph refresh finishes.
        terminating = true
        lifecycleQueue.async { [weak self] in
            guard let self else {
                Self.runOnMainRunLoop(mode: .commonModes) { Self.replyToTermination(true) }
                return
            }
            let st = self.agentState()
            let serverActive = st.loaded || st.pid != nil
            let conn: ConnectionInfo
            if let pid = st.pid {
                let cfg = self.readConfig()
                let logs = self.logTail()
                conn = self.currentConnection(pid: pid, config: cfg, logLines: logs)
            } else {
                conn = .none
            }
            Self.runOnMainRunLoop(mode: .commonModes) { [weak self] in
                guard let self else {
                    Self.replyToTermination(true)
                    return
                }
                self.cachedAgentState = st
                // Re-read dirty state on the main thread after async inspection so
                // edits made while `lifecycleQueue` was busy are never missed.
                let latestUnsaved = self.settingsWindowController?.model.isDirty == true
                if serverActive {
                    let a = NSAlert()
                    a.alertStyle = .warning
                    a.messageText = "Quit S' MacRDP and stop the server?"
                    var info: String
                    if conn.connected {
                        let clientDesc = conn.name ?? conn.ip ?? "an RDP client"
                        info = "Currently connected: \(clientDesc). Quitting will stop the macrdp server and immediately disconnect your RDP session."
                    } else {
                        info = "Quitting will also stop the macrdp server, disconnecting any active RDP session and preventing new RDP connections until you open S' MacRDP Controller again."
                    }
                    if latestUnsaved {
                        info += "\n\nUnsaved settings changes will also be discarded."
                    }
                    a.informativeText = info
                    a.addButton(withTitle: "Quit & Stop Server")
                    a.addButton(withTitle: "Quit Controller Only")
                    a.addButton(withTitle: "Cancel")
                    NSApp.activate(ignoringOtherApps: true)
                    switch a.runModal() {
                    case .alertFirstButtonReturn:
                        break
                    case .alertSecondButtonReturn:
                        self.quitStopsServer = false
                        self.terminating = false
                        Self.replyToTermination(true)
                        return
                    default:
                        self.quitStopsServer = true
                        self.terminating = false
                        Self.replyToTermination(false)
                        return
                    }
                } else if latestUnsaved {
                    let a = NSAlert()
                    a.messageText = "Discard unsaved changes?"
                    a.informativeText = "Some settings haven't been applied yet. Quit and discard them?"
                    a.addButton(withTitle: "Discard & Quit")
                    a.addButton(withTitle: "Cancel")
                    NSApp.activate(ignoringOtherApps: true)
                    if a.runModal() != .alertFirstButtonReturn {
                        self.quitStopsServer = true
                        self.terminating = false
                        Self.replyToTermination(false)
                        return
                    }
                }

                if serverActive {
                    self.lifecycleQueue.async { [weak self] in
                        guard let self else {
                            Self.runOnMainRunLoop(mode: .commonModes) { Self.replyToTermination(true) }
                            return
                        }
                        let stopResult = self.stopServerNow()
                        Self.runOnMainRunLoop(mode: .commonModes) {
                            if stopResult.running || !stopResult.success {
                                let errAlert = NSAlert()
                                errAlert.alertStyle = .critical
                                errAlert.messageText = "Could not stop S' MacRDP server"
                                errAlert.informativeText = stopResult.message.isEmpty
                                    ? "The server appears to still be running. Quit the controller anyway?"
                                    : stopResult.message
                                errAlert.addButton(withTitle: "Cancel")
                                errAlert.addButton(withTitle: "Quit Controller Anyway")
                                NSApp.activate(ignoringOtherApps: true)
                                let quitAnyway = errAlert.runModal() == .alertSecondButtonReturn
                                self.terminating = false
                                Self.replyToTermination(quitAnyway)
                            } else {
                                Self.replyToTermination(true)
                            }
                        }
                    }
                } else {
                    Self.replyToTermination(true)
                }
            }
        }
        return .terminateLater
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        if !flag { showSettings() }
        return true
    }

    // MARK: - Agent state

    /// (loaded, pid). loaded=false means the agent isn't bootstrapped at all;
    /// pid=nil while loaded means installed but not currently running.
    func agentState() -> (loaded: Bool, pid: Int?) {
        agentState(for: service)
    }

    private func agentState(for target: String, timeout: TimeInterval = 4) -> (loaded: Bool, pid: Int?) {
        let out = run("/bin/launchctl", ["print", target], timeout: timeout)
        guard out.code == 0 else { return (false, nil) }
        if let r = out.stdout.range(of: #"pid = (\d+)"#, options: .regularExpression) {
            let pid = out.stdout[r].split(separator: "=").last
                .flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            return (true, pid)
        }
        return (true, nil)
    }

    func refreshGlyph() {
        guard !glyphRefreshInFlight else { return }
        glyphRefreshInFlight = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let st = self.agentState()
            let hasPassword = self.hasKeychainPassword()
            let logs = self.logTail()
            let config = self.readConfig()
            let credentialStatus = st.pid.flatMap { CredentialStatus.latest(for: $0, in: logs) }
            let serverError = st.pid == nil ? self.lastServerError(logLines: logs, config: config) : nil
            let version = self.versionComparison()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.cachedAgentState = st
                self.cachedHasKeychainPassword = hasPassword
                self.cachedCredentialStatus = credentialStatus
                self.cachedLastServerError = serverError
                self.cachedVersionComparison = version
                self.settingsWindowController?.model.updateKeychainPasswordPresent(hasPassword)
                self.settingsWindowController?.model.updateServerRunning(st.pid != nil)
                self.glyphRefreshInFlight = false
                self.rebuildMenu()
            }
        }
    }

    // MARK: - Server status (parsed from the log)

    /// Last `window` bytes of the server log split into lines (oldest first).
    func logTail(window: UInt64 = 32 * 1024) -> [String] {
        guard let h = try? FileHandle(forReadingFrom: logURL) else { return [] }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size > window ? size - window : 0)
        let data = (try? h.readToEnd()) ?? Data()
        return String(decoding: data, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    /// Expanded log tail (up to 2 MB) used for startup-only messages such as
    /// TCC permission grants so long active sessions don't push them out.
    func permissionLogLines() -> [String] {
        logTail(window: 2 * 1024 * 1024)
    }

    /// Latest TCC grant state the server logged (nil = not seen in log).
    func permissionStatus(pid: Int? = nil, logLines: [String]? = nil) -> (screen: Bool?, accessibility: Bool?) {
        let parsed = PermissionProbeParser.parseFromLog(logLines ?? permissionLogLines(), pid: pid)
        return (parsed.screenRecording, parsed.accessibility)
    }

    /// Cached variant of `permissionStatus()` keyed by `(pid, logSize, logInode)`
    /// so the 2-second Status tab poll avoids re-reading up to 2 MB of log text
    /// on every tick when the log file has not grown or rotated.
    func cachedPermissionStatus(forPID pid: Int) -> (screen: Bool?, accessibility: Bool?) {
        let currentLogPath = logURL.path
        var st = stat()
        let statOK = lstat(currentLogPath, &st) == 0
        let size = statOK && st.st_size >= 0 ? UInt64(st.st_size) : 0
        let inode = statOK ? UInt64(st.st_ino) : 0

        permCacheLock.lock()
        if let cached = cachedLogPermissions,
           cached.pid == pid && cached.size == size && cached.inode == inode {
            permCacheLock.unlock()
            return (cached.screen, cached.accessibility)
        }
        permCacheLock.unlock()

        let fresh = permissionStatus(pid: pid)
        permCacheLock.lock()
        cachedLogPermissions = (pid: pid, size: size, inode: inode, screen: fresh.screen, accessibility: fresh.accessibility)
        permCacheLock.unlock()
        return fresh
    }

    /// Probe S MacRDP.app's live macOS Screen Recording and Accessibility TCC
    /// grants via LaunchServices (`open -g -n -W`) so macOS attributes the
    /// check to S MacRDP.app itself without showing a Dock icon or permission
    /// prompt. Falls back to scanning the server log on older server builds.
    func probePermissions(runningPID: Int? = nil) -> PermissionCheckResult {
        if let serverApp = locateServerApp(bypassSignatureCache: true),
           let live = runLivePermissionProbe(serverApp: serverApp) {
            return live
        }
        return PermissionProbeParser.parseFromLog(permissionLogLines(), pid: runningPID)
    }

    private func runLivePermissionProbe(serverApp: URL) -> PermissionCheckResult? {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory
            .appendingPathComponent("s-macrdp-perm-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            return nil
        }
        defer { try? fm.removeItem(at: tempDir) }

        let outURL = tempDir.appendingPathComponent("status.json")
        let result = run(
            "/usr/bin/open",
            [
                "-g", "-n", "-W",
                "-a", serverApp.path,
                "--args",
                "--check-permissions",
                "--permissions-out", outURL.path,
            ],
            timeout: 5
        )
        guard result.code == 0,
              let data = try? Data(contentsOf: outURL),
              let parsed = PermissionProbeParser.decodeLiveJSON(data) else {
            return nil
        }
        return parsed
    }

    /// Most recent error worth surfacing (auth failure / port in use / panic).
    func lastServerError(logLines: [String]? = nil, config: [String: String]? = nil) -> String? {
        for raw in (logLines ?? logTail()).reversed() {
            let line = raw.replacingOccurrences(
                of: "\u{1b}\\[[0-9;]*m", with: "", options: .regularExpression)
            if line.contains("authentication failed") { return "Login failed — check the account password" }
            if line.contains("Address already in use") {
                let bind = (config ?? readConfig())["BIND"] ?? "127.0.0.1:3390"
                let port = RDPListener.port(fromBind: bind).map(String.init) ?? "3390"
                return "Port in use — another server is bound to :\(port)"
            }
            if line.contains("panicked") { return "Server crashed — see Open Logs" }
        }
        return nil
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        if !fallbackMenuIsOpen {
            fallbackNeedsMenuRebuild = false
            rebuildMenu()
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        fallbackMenuIsOpen = true
    }

    func menuDidClose(_ menu: NSMenu) {
        fallbackMenuIsOpen = false
        if fallbackNeedsMenuRebuild {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.fallbackMenuIsOpen, self.fallbackNeedsMenuRebuild else { return }
                self.fallbackNeedsMenuRebuild = false
                self.rebuildMenu()
            }
        }
    }

    private func handleMenuBarAction(_ action: MenuBarAction) {
        trayLogger.notice("handleMenuBarAction: \(action.rawValue, privacy: .public)")
        switch action {
        case .showSettings:
            showSettings()
        case .setPassword:
            setPassword()
        case .start:
            start()
        case .stop:
            stop()
        case .restart:
            restart()
        case .checkForUpdates:
            checkForUpdatesMenuAction()
        case .quitControllerOnly:
            quitControllerOnly()
        case .quitWithServer:
            quitWithServer()
        }
    }

    func controllerVersionInfo() -> AppVersionInfo {
        AppVersionInfo.fromInfoDictionary(Bundle.main.infoDictionary) ?? .unknown
    }

    func serverVersionInfo() -> AppVersionInfo? {
        locateServerApp().flatMap(AppVersionInfo.fromBundle(at:))
    }

    func versionComparison() -> VersionComparison {
        VersionComparison(controller: controllerVersionInfo(), server: serverVersionInfo())
    }

    private func makeMenuBarSnapshot() -> MenuBarSnapshot {
        // Use only background-refreshed snapshots so rebuilding the menu never
        // performs synchronous disk I/O or subprocess spawns on main.
        let st = cachedAgentState
        let version = cachedVersionComparison
        let verSuffix = version.controller.displayVersion == "?" ? "" : " \(version.controller.formatted)"
        let header: String
        if let action = activeServerAction { header = "S' MacRDP Controller\(verSuffix) — \(action.progressTitle)" }
        else if !st.loaded { header = "S' MacRDP Controller\(verSuffix) — not installed" }
        else if let pid = st.pid {
            header = cachedCredentialStatus == .waiting
                ? "S' MacRDP Controller\(verSuffix) — waiting for account password"
                : "S' MacRDP Controller\(verSuffix) — running (pid \(pid))"
        }
        else { header = "S' MacRDP Controller\(verSuffix) — stopped" }
        let running = st.pid != nil
        let tooltip = running
            ? "S' MacRDP Controller: running (pid \(st.pid!))"
            : (st.loaded ? "S' MacRDP Controller: stopped" : "S' MacRDP Controller: not installed")
        return MenuBarSnapshot(
            header: header,
            running: running,
            loaded: st.loaded,
            tooltip: tooltip,
            hasKeychainPassword: cachedHasKeychainPassword,
            lastServerError: running ? nil : cachedLastServerError,
            versionMismatch: version.menuMismatchItem,
            busyTitle: activeServerAction?.progressTitle
        )
    }

    func rebuildMenu() {
        let snapshot = makeMenuBarSnapshot()
        if usesMenuBarHelper {
            menuBarBridge?.send(snapshot)
            return
        }

        statusItem.button?.alphaValue = snapshot.running ? 1.0 : 0.4
        statusItem.button?.toolTip = snapshot.tooltip
        if fallbackMenuIsOpen {
            fallbackNeedsMenuRebuild = true
            return
        }

        let menu = statusMenu
        menu.removeAllItems()

        let h = NSMenuItem(title: snapshot.header, action: nil, keyEquivalent: "")
        h.isEnabled = false
        menu.addItem(h)
        // Surface missing password or server error right under the header so a
        // silent wait/crash-loop isn't invisible.
        if !snapshot.hasKeychainPassword {
            menu.addItem(item("⚠️ Account password not set — Set Password…", #selector(setPassword)))
        }
        if !snapshot.running, let err = snapshot.lastServerError {
            let e = NSMenuItem(title: "⚠️ \(err)", action: nil, keyEquivalent: "")
            e.isEnabled = false
            menu.addItem(e)
        }
        if let mismatch = snapshot.versionMismatch {
            let m = NSMenuItem(title: mismatch, action: nil, keyEquivalent: "")
            m.isEnabled = false
            menu.addItem(m)
        }
        menu.addItem(.separator())

        // Show the tabbed Settings window (where all the config options now live).
        menu.addItem(item("Show S' MacRDP Controller…", #selector(showSettings)))
        menu.addItem(.separator())

        if let busyTitle = snapshot.busyTitle {
            let busy = NSMenuItem(title: busyTitle, action: nil, keyEquivalent: "")
            busy.isEnabled = false
            menu.addItem(busy)
        } else if snapshot.running {
            menu.addItem(item("Stop", #selector(stop)))
            menu.addItem(item("Restart", #selector(restart)))
        } else {
            // Start self-installs the LaunchAgent + onboards the password on
            // first run, so it's always actionable (no Terminal step needed).
            menu.addItem(item(snapshot.loaded ? "Start" : "Start (first run sets up)", #selector(start)))
        }
        menu.addItem(.separator())
        menu.addItem(item("Check for Updates…", #selector(checkForUpdatesMenuAction)))
        menu.addItem(.separator())
        if snapshot.loaded {
            menu.addItem(item("Quit Controller Only (Keep Server Running)", #selector(quitControllerOnly)))
            menu.addItem(item("Quit S' MacRDP (Stop Server)", #selector(quitWithServer)))
        } else {
            menu.addItem(item("Quit S' MacRDP", #selector(quitWithServer)))
        }
    }

    func item(_ title: String, _ sel: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        i.target = self
        return i
    }

    // MARK: - Actions

    @objc func start() {
        performMenuAction(.start)
    }

    @objc func stop() {
        performMenuAction(.stop)
    }

    @objc func restart() { performMenuAction(.restart) }

    @objc func repairInstallation() { performMenuAction(.repair) }

    @objc func checkForUpdatesMenuAction() {
        guard !updateCheckInFlight else { return }
        updateCheckInFlight = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let comparison = self.versionComparison()
            UpdateChecker.checkLatestRelease(comparison: comparison) { [weak self] result in
                Self.runOnMainRunLoop { [weak self] in
                    guard let self else { return }
                    defer { self.updateCheckInFlight = false }
                    NSApp.activate(ignoringOtherApps: true)

                    let alert = NSAlert()
                    switch result {
                    case .success(.updateAvailable(let current, let latest)):
                        alert.alertStyle = .informational
                        alert.messageText = "Update Available: \(latest.version)"
                        alert.informativeText = "Installed: \(current). Install both S MacRDP.app and S MacRDP Controller.app from \(latest.version), or run `\(LatestReleaseInfo.homebrewUpgradeCommand)`."
                        alert.addButton(withTitle: "Open Release Page")
                        alert.addButton(withTitle: "Copy brew upgrade")
                        alert.addButton(withTitle: "Later")
                        let response = alert.runModal()
                        if response == .alertFirstButtonReturn {
                            NSWorkspace.shared.open(latest.releaseURL)
                        } else if response == .alertSecondButtonReturn {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(LatestReleaseInfo.homebrewUpgradeCommand, forType: .string)
                        }
                    case .success(.serverMissing(let current, let latest)):
                        alert.alertStyle = .warning
                        alert.messageText = "S MacRDP.app Not Found"
                        alert.informativeText = "S' MacRDP Controller is \(current) (latest release: \(latest.version)), but S MacRDP.app could not be found. Install both apps from the same release or run `\(LatestReleaseInfo.homebrewUpgradeCommand)`."
                        alert.addButton(withTitle: "Open Release Page")
                        alert.addButton(withTitle: "Copy brew upgrade")
                        alert.addButton(withTitle: "Later")
                        let response = alert.runModal()
                        if response == .alertFirstButtonReturn {
                            NSWorkspace.shared.open(latest.releaseURL)
                        } else if response == .alertSecondButtonReturn {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(LatestReleaseInfo.homebrewUpgradeCommand, forType: .string)
                        }
                    case .success(.upToDate(let current, _)):
                        alert.alertStyle = .informational
                        alert.messageText = "You're Up to Date"
                        alert.informativeText = "S' MacRDP Controller and S MacRDP.app (\(current)) are both on the latest release."
                        alert.addButton(withTitle: "OK")
                        alert.runModal()
                    case .success(.aheadOfLatest(let current, let latest)):
                        alert.alertStyle = .informational
                        alert.messageText = "Ahead of Latest Release"
                        alert.informativeText = "You are running \(current), which is newer than the latest published release (\(latest.version))."
                        alert.addButton(withTitle: "OK")
                        alert.runModal()
                    case .success(.unknownCurrent(let latest)):
                        alert.alertStyle = .informational
                        alert.messageText = "Latest Release: \(latest.version)"
                        alert.informativeText = "Couldn't determine the current version of S' MacRDP Controller."
                        alert.addButton(withTitle: "Open Release Page")
                        alert.addButton(withTitle: "OK")
                        if alert.runModal() == .alertFirstButtonReturn {
                            NSWorkspace.shared.open(latest.releaseURL)
                        }
                    case .failure(let error):
                        alert.alertStyle = .warning
                        alert.messageText = "Couldn't Check for Updates"
                        alert.informativeText = error.localizedDescription
                        alert.addButton(withTitle: "Open Releases Page")
                        alert.addButton(withTitle: "OK")
                        if alert.runModal() == .alertFirstButtonReturn {
                            NSWorkspace.shared.open(LatestReleaseInfo.defaultReleasePageURL)
                        }
                    }
                }
            }
        }
    }

    private func performMenuAction(_ action: ServerAction) {
        performServerAction(action) { [weak self] result in
            Self.runOnMainRunLoop { [weak self] in
                guard let self else { return }
                if !result.success, !result.cancelled {
                    self.alert(style: .critical, "Couldn't \(action == .stop ? "stop" : "start") macrdp",
                               result.message)
                } else if action == .repair {
                    self.alert(style: .informational, "Installation repaired", result.message)
                } else if result.needsPermissionAttention {
                    self.remindPermissions()
                }
            }
        }
    }

    /// Run launchctl and startup verification away from AppKit's main thread.
    /// Password onboarding remains on the main thread because it presents an
    /// NSAlert; every potentially blocking lifecycle command runs serially here.
    func performServerAction(
        _ action: ServerAction,
        completion: @escaping (ServerActionResult) -> Void
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard activeServerAction == nil else {
            completion(ServerActionResult(
                success: false,
                message: "Another server operation is already in progress.",
                running: cachedServerRunning,
                repaired: false,
                needsPermissionAttention: false))
            return
        }

        var serverApp: URL?
        if action != .stop {
            guard let located = locateServerApp(bypassSignatureCache: true) else {
                completion(ServerActionResult(
                    success: false,
                    message: "Move both S MacRDP.app and S MacRDP Controller.app into Applications, "
                        + "then try again.",
                    running: cachedServerRunning,
                    repaired: false,
                    needsPermissionAttention: false))
                return
            }
            serverApp = located
            if !hasKeychainPassword(), !promptAndStorePassword() {
                completion(ServerActionResult(
                    success: false, message: "Start cancelled.", running: cachedServerRunning,
                    repaired: false, needsPermissionAttention: false, cancelled: true))
                return
            }
        }

        activeServerAction = action
        rebuildMenu()
        lifecycleQueue.async { [weak self] in
            guard let self else { return }
            let result: ServerActionResult
            if action == .stop {
                result = self.stopServerNow()
            } else {
                result = self.startServerNow(serverApp: serverApp!, forceRepair: action == .repair)
            }
            DispatchQueue.main.async {
                self.activeServerAction = nil
                self.refreshGlyph()
                self.rebuildMenu()
                completion(result)
            }
        }
    }

    // MARK: - Headless entry (scripted/MDM deploy + testing)

    /// Runs the install logic without the GUI. `--print-paths` is side-effect
    /// free; `--install-agent` locates the server, writes + loads the agent
    /// (assumes the Keychain password is set separately for unattended deploys).
    func runHeadless(_ args: [String]) -> Int32 {
        if args.contains("--print-paths") {
            let serverApp = locateServerApp()
            let plistTarget = readLaunchAgentPlist().flatMap(LaunchAgentSpec.programPath(in:))
            let loadedTarget = registeredAgentProgramPath()
            print("label:      \(label)")
            print("controller: \(controllerVersionInfo().formatted)")
            print("server ver: \(serverVersionInfo()?.formatted ?? "unknown")")
            print("bind:       \(readConfig()["BIND"] ?? "127.0.0.1:3390")")
            print("server app: \(serverApp?.path ?? "NOT FOUND")")
            print("plist target: \(plistTarget ?? "NOT INSTALLED")")
            print("loaded target: \(loadedTarget ?? "NOT LOADED")")
            print("plist:      \(plistURL.path)")
            print("config:     \(configURL.path)")
            print("log:        \(logURL.path)")
            print("password:   \(hasKeychainPassword() ? "set" : "MISSING")")
            if let serverApp {
                let spec = launchAgentSpec(serverApp: serverApp)
                let current = readLaunchAgentPlist()
                let loaded = agentState().loaded
                let needsRepair = spec.requiresRepair(
                    plist: current,
                    loadedProgramPath: loadedTarget,
                    isLoaded: loaded,
                    fileExists: FileManager.default.fileExists(atPath:)
                )
                print("agent:      \(needsRepair ? "NEEDS REPAIR" : "current")")
            }
            return 0
        }
        guard let serverApp = locateServerApp(bypassSignatureCache: true) else {
            FileHandle.standardError.write(Data(
                "error: S MacRDP.app not found next to the controller or in /Applications\n".utf8))
            return 1
        }
        let result = startServerNow(serverApp: serverApp, forceRepair: true)
        guard result.success else {
            FileHandle.standardError.write(Data("error: \(result.message)\n".utf8))
            return 1
        }
        print("installed: \(plistURL.path) -> \(serverApp.path)")
        print(result.message)
        if !hasKeychainPassword() {
            print("note: Keychain password not set — open S' MacRDP Controller and choose Set Password…")
        }
        return 0
    }

    // MARK: - Self-install

    /// Locate the server bundle (`S MacRDP.app`): next to this controller first
    /// (the usual case — both dragged into the same folder), then the standard
    /// install locations.
    // MARK: - macrdp Microphone (Core Audio driver)

    static let micDriverInstalledPath = "/Library/Audio/Plug-Ins/HAL/macrdp-mic.driver"

    enum MicDriverStatus { case notInstalled, installed, updateAvailable }

    /// The build number (CFBundleVersion — epoch seconds, monotonic) of a
    /// `.driver` bundle, or nil if it isn't there.
    private func micDriverBuild(at path: String) -> Int? {
        let plist = URL(fileURLWithPath: path).appendingPathComponent("Contents/Info.plist")
        guard let info = NSDictionary(contentsOf: plist),
              let build = info["CFBundleVersion"] as? String else { return nil }
        return Int(build)
    }

    private func bundledMicDriverPath() -> String? {
        locateServerApp()?.appendingPathComponent("Contents/Resources/macrdp-mic.driver").path
    }

    var hasBundledMicInstaller: Bool {
        guard let app = locateServerApp(),
              let driver = bundledMicDriverPath(), micDriverBuild(at: driver) != nil else { return false }
        return FileManager.default.isExecutableFile(atPath: app.appendingPathComponent(
            "Contents/Resources/install-audio-plugin.sh").path)
    }

    /// Whether the driver is installed, and whether macrdp.app bundles a newer one.
    func micDriverStatus() -> MicDriverStatus {
        guard let installed = micDriverBuild(at: Self.micDriverInstalledPath) else { return .notInstalled }
        if let bundled = bundledMicDriverPath().flatMap(micDriverBuild(at:)), bundled > installed {
            return .updateAvailable
        }
        return .installed
    }

    /// Install (or update) the "macrdp Microphone" driver from the copy macrdp.app
    /// bundles, via its embedded installer — one admin prompt, then Core Audio
    /// restarts so the device appears.
    @objc func installMicDriver() {
        installMicDriver(completion: nil)
    }

    func installMicDriver(completion: (() -> Void)?) {
        runMicInstaller(
            args: [],
            done: "“macrdp Microphone” is installed",
            info: "Turn on Microphone redirection and apply, then have the client redirect "
                + "its mic (mstsc: Local Resources → Remote audio → Settings → Record from "
                + "this computer; FreeRDP: /microphone).",
            completion: completion)
    }

    /// Remove the driver — one admin prompt; Core Audio restarts.
    @objc func removeMicDriver() {
        removeMicDriver(completion: nil)
    }

    func removeMicDriver(completion: (() -> Void)?) {
        runMicInstaller(
            args: ["--uninstall"],
            done: "“macrdp Microphone” is removed",
            info: "It no longer appears as an input device.",
            completion: completion)
    }

    private func runMicInstaller(
        args: [String],
        done: String,
        info: String,
        completion: (() -> Void)?
    ) {
        func say(_ msg: String, _ info: String) {
            let a = NSAlert()
            a.messageText = msg
            a.informativeText = info
            a.addButton(withTitle: "OK")
            NSApp.activate(ignoringOtherApps: true)
            _ = a.runModal()
        }
        guard !installerInFlight else {
            say("Installer already running", "Finish the active installer prompt before starting another.")
            completion?()
            return
        }
        guard let app = locateServerApp(bypassSignatureCache: true) else {
            say("S MacRDP.app not found", "Install S MacRDP.app first, then run this again.")
            completion?()
            return
        }
        let installer = app.appendingPathComponent("Contents/Resources/install-audio-plugin.sh").path
        guard FileManager.default.fileExists(atPath: installer) else {
            say("Installer not found",
                "This S MacRDP.app build doesn't bundle the macrdp Microphone driver.")
            completion?()
            return
        }
        installerInFlight = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            // Admin password dialog can take longer than 15 s while the user authenticates.
            let out = self.run("/bin/bash", [installer] + args, timeout: 180)
            Self.runOnMainRunLoop { [weak self] in
                guard let self else { return }
                defer {
                    self.installerInFlight = false
                    completion?()
                }
                if out.code == 0 {
                    say(done, info)
                } else {
                    say("That didn’t work",
                        out.stdout.isEmpty
                            ? "The installer exited with code \(out.code)." : String(out.stdout.suffix(800)))
                }
            }
        }
    }

    func locateServerApp(bypassSignatureCache: Bool = false) -> URL? {
        let candidates = [
            Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("S MacRDP.app"),
            URL(fileURLWithPath: "/Applications/S MacRDP.app"),
            home.appendingPathComponent("Applications/S MacRDP.app"),
        ]
        let fm = FileManager.default
        let ownTeamID = Self.cachedOwnTeamID
        return candidates.first { candidate in
            let bin = candidate.appendingPathComponent("Contents/MacOS/macrdp").path
            guard fm.fileExists(atPath: bin) else { return false }
            // When this Controller is Developer ID signed, require any trusted
            // server bundle (Keychain ACL, LaunchAgent, privileged installers)
            // to carry a cryptographically valid signature from the SAME Team ID
            // and the matching bundle identifier. Background status polls cache
            // the result per candidate path keyed on regular-file fingerprints;
            // security-critical actions pass `bypassSignatureCache: true` to
            // force a full `SecStaticCodeCheckValidity` over all bundle resources.
            if let ownTeamID {
                return verifyServerBundle(
                    candidate: candidate,
                    binPath: bin,
                    expectedTeamID: ownTeamID,
                    bypassCache: bypassSignatureCache
                )
            }
            return true
        }
    }

    private func verifyServerBundle(
        candidate: URL,
        binPath: String,
        expectedTeamID: String,
        bypassCache: Bool
    ) -> Bool {
        let plistPath = candidate.appendingPathComponent("Contents/Info.plist").path
        let codeResPath = candidate.appendingPathComponent("Contents/_CodeSignature/CodeResources").path
        let binFP = FileFingerprint.capture(atPath: binPath)
        let plistFP = FileFingerprint.capture(atPath: plistPath)
        let codeResFP = FileFingerprint.capture(atPath: codeResPath)

        if !bypassCache, let binFP, let plistFP, let codeResFP {
            serverBundleCacheLock.lock()
            if let cached = cachedVerifiedServerBundles[candidate.path],
               cached.bin == binFP,
               cached.plist == plistFP,
               cached.codeResources == codeResFP {
                serverBundleCacheLock.unlock()
                return cached.valid
            }
            serverBundleCacheLock.unlock()
        }
        let valid = PasswordKeychain.teamIdentifier(atPath: candidate.path) == expectedTeamID
            && Bundle(url: candidate)?.bundleIdentifier == label
        if let binFP, let plistFP, let codeResFP {
            serverBundleCacheLock.lock()
            cachedVerifiedServerBundles[candidate.path] = VerifiedBundleCacheEntry(
                bin: binFP,
                plist: plistFP,
                codeResources: codeResFP,
                valid: valid
            )
            serverBundleCacheLock.unlock()
        }
        return valid
    }

    func launchAgentSpec(serverApp: URL) -> LaunchAgentSpec {
        let bin = serverApp.appendingPathComponent("Contents/MacOS/macrdp").path
        return LaunchAgentSpec(
            label: label,
            serverBinaryPath: bin,
            configPath: configURL.path,
            stderrPath: errLogURL.path
        )
    }

    func readLaunchAgentPlist() -> [String: Any]? {
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data, options: [], format: nil) as? [String: Any] else {
            return nil
        }
        return plist
    }

    /// launchd caches the job definition at bootstrap time. Comparing only the
    /// plist on disk misses a manually replaced plist whose already-loaded job
    /// still points somewhere else, so reconciliation checks both views.
    func registeredAgentProgramPath() -> String? {
        let result = run("/bin/launchctl", ["print", service], timeout: 4)
        guard result.code == 0 else { return nil }
        for raw in result.stdout.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("program = ") {
                return String(line.dropFirst("program = ".count))
            }
        }
        return nil
    }

    /// Atomically write the complete LaunchAgent contract. The caller unloads a
    /// stale registered job before replacing its plist, so launchd can never
    /// retain an old executable path after the apps move.
    func writeLaunchAgent(_ spec: LaunchAgentSpec) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: plistURL.deletingLastPathComponent(),
                               withIntermediateDirectories: true)
        try fm.createDirectory(at: logURL.deletingLastPathComponent(),
                               withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(
            fromPropertyList: spec.propertyList, format: .xml, options: 0)
        try data.write(to: plistURL, options: .atomic)
    }

    private func stopServerNow() -> ServerActionResult {
        if !agentState().loaded {
            return ServerActionResult(
                success: true, message: "Server was already stopped.", running: false,
                repaired: false, needsPermissionAttention: false)
        }
        let stopped = unloadAgent()
        if let error = stopped {
            return ServerActionResult(
                success: false, message: error, running: agentState().pid != nil,
                repaired: false, needsPermissionAttention: false)
        }
        return ServerActionResult(
            success: true, message: "Server stopped.", running: false,
            repaired: false, needsPermissionAttention: false)
    }

    private func startServerNow(serverApp: URL, forceRepair: Bool) -> ServerActionResult {
        let logMarker = startupLogMarker()
        ensureConfigExists()
        let bind = readConfig()["BIND"] ?? "127.0.0.1:3390"
        let loadedState = agentState()
        guard let port = RDPListener.port(fromBind: bind) else {
            return ServerActionResult(
                success: false, message: "Set a valid RDP port in Connection before starting.",
                running: loadedState.pid != nil, repaired: false, needsPermissionAttention: false)
        }
        let upstreamService = "\(domain)/com.clintcan.macrdp"
        if service != upstreamService,
           let upstreamPID = agentState(for: upstreamService, timeout: 2).pid,
           upstreamPID != loadedState.pid,
           isListening(pid: upstreamPID, port: port) {
            return ServerActionResult(
                success: false,
                message: "The upstream macrdp server is listening on port \(port). Stop it from macrdpController before starting this fork.",
                running: loadedState.pid != nil, repaired: false, needsPermissionAttention: false)
        }
        let spec = launchAgentSpec(serverApp: serverApp)
        let existing = readLaunchAgentPlist()
        let previousProgram = existing.flatMap(LaunchAgentSpec.programPath(in:))
        let loadedProgram = loadedState.loaded ? registeredAgentProgramPath() : nil
        let requiresRepair = spec.requiresRepair(
            plist: existing,
            loadedProgramPath: loadedProgram,
            isLoaded: loadedState.loaded,
            fileExists: FileManager.default.fileExists(atPath:)
        )
        let shouldRepair = forceRepair || requiresRepair

        if shouldRepair {
            if let error = unloadAgent() {
                return ServerActionResult(
                    success: false, message: error, running: agentState().pid != nil,
                    repaired: false, needsPermissionAttention: false)
            }
            do {
                try writeLaunchAgent(spec)
            } catch {
                return ServerActionResult(
                    success: false,
                    message: "Couldn't write \(plistURL.path): \(error.localizedDescription)",
                    running: false, repaired: false, needsPermissionAttention: false)
            }
        }

        // A newly bootstrapped RunAtLoad job may already be starting. Use a
        // non-destructive kickstart in that case: `-k` would kill the fresh
        // process inside launchd's 10-second minimum-runtime window and trigger
        // a throttle delay. An already-loaded job is intentionally restarted.
        let wasLoaded = agentState().loaded
        if let error = loadAgent() {
            return ServerActionResult(
                success: false, message: error, running: false,
                repaired: shouldRepair, needsPermissionAttention: false)
        }

        let kickArgs = wasLoaded
            ? ["kickstart", "-k", service]
            : ["kickstart", service]
        let kick = run("/bin/launchctl", kickArgs, timeout: 8)
        guard kick.code == 0 else {
            return ServerActionResult(
                success: false,
                message: commandFailure("launchctl couldn't start the server", result: kick),
                running: false, repaired: shouldRepair, needsPermissionAttention: false)
        }

        guard let pid = waitForListeningServer(port: port) else {
            let currentPID = agentState().pid
            let waiting = currentPID.map { CredentialStatus.latest(for: $0, in: logTail()) == .waiting } ?? false
            let failure = waiting
                ? "The server is waiting for a valid Keychain password. Update it in Connection → Account."
                : serverStartupFailure(since: logMarker, port: port, processPresent: currentPID != nil)
            return ServerActionResult(
                success: false, message: failure, running: currentPID != nil,
                repaired: shouldRepair,
                needsPermissionAttention: failure.contains("Screen Recording"),
                waitingForPassword: waiting)
        }

        let permissions = permissionStatus()
        let needsPermissionAttention = permissions.screen != true || permissions.accessibility != true
        var message = "Server is running (pid \(pid))."
        if shouldRepair {
            if let previousProgram, previousProgram != spec.serverBinaryPath {
                message += " Repaired the old LaunchAgent path to \(spec.serverBinaryPath)."
            } else {
                message += " LaunchAgent registration was repaired."
            }
        }
        if needsPermissionAttention {
            message += " macOS privacy permissions still need attention."
        }
        return ServerActionResult(
            success: true, message: message, running: true, repaired: shouldRepair,
            needsPermissionAttention: needsPermissionAttention)
    }

    /// Unregister the live job and wait until launchd has actually forgotten it;
    /// rewriting the plist without this step is exactly what left the released
    /// controller pointing at ~/Applications after the apps moved.
    private func unloadAgent() -> String? {
        guard agentState().loaded else { return nil }
        let result = run("/bin/launchctl", ["bootout", service], timeout: 8)
        let deadline = ProcessInfo.processInfo.systemUptime + 4
        while ProcessInfo.processInfo.systemUptime < deadline {
            if !agentState().loaded { return nil }
            Thread.sleep(forTimeInterval: 0.2)
        }
        if !agentState().loaded { return nil }
        return commandFailure("launchd wouldn't unload the existing server", result: result)
    }

    /// Bootstrap with bounded retries for launchd's documented EIO teardown
    /// race, then verify the job is registered before attempting kickstart.
    private func loadAgent() -> String? {
        if agentState().loaded { return nil }
        let enabled = run("/bin/launchctl", ["enable", service], timeout: 8)
        if enabled.code != 0 {
            return commandFailure("launchd couldn't enable the server", result: enabled)
        }
        var last = (code: Int32(1), stdout: "")
        for _ in 0..<5 {
            last = run("/bin/launchctl", ["bootstrap", domain, plistURL.path], timeout: 8)
            if agentState().loaded { return nil }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return commandFailure("launchd couldn't load the server", result: last)
    }

    private func isListening(pid: Int, port: UInt16) -> Bool {
        let out = run("/usr/sbin/lsof", ["-nP", "-a", "-p", String(pid), "-iTCP:\(port)",
                                        "-sTCP:LISTEN", "-Fn"], timeout: 1)
        return out.code == 0 && RDPListener.isOwned(by: pid, port: port, in: out.stdout)
    }

    /// A launchd PID can exist before the application finishes setup or binds.
    /// Confirm the port belongs to that PID, not another app or the Brew copy.
    private func waitForListeningServer(port: UInt16) -> Int? {
        let deadline = ProcessInfo.processInfo.systemUptime + 12
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let pid = agentState(for: service, timeout: 1).pid,
               isListening(pid: pid, port: port),
               agentState(for: service, timeout: 1).pid == pid {
                return pid
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return nil
    }

    private func commandFailure(
        _ prefix: String,
        result: (code: Int32, stdout: String)
    ) -> String {
        let detail = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.code == 124 { return "\(prefix): the command timed out." }
        return detail.isEmpty ? "\(prefix) (exit \(result.code))." : "\(prefix): \(detail)"
    }

    private func startupLogMarker() -> StartupLogMarker {
        StartupLogMarker(main: fileSize(logURL), stderr: fileSize(errLogURL))
    }

    private func fileSize(_ url: URL) -> UInt64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    /// Read only output produced by the current start attempt. Old TCC or port
    /// errors must not be blamed for an unrelated future crash. If log rotation
    /// replaced the file during startup, read the new file from the beginning.
    private func textSince(_ offset: UInt64, in url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = offset <= size ? offset : 0
        try? handle.seek(toOffset: start)
        let data = (try? handle.readToEnd()) ?? Data()
        return String(data: data, encoding: .utf8) ?? ""
    }

    private func serverStartupFailure(since marker: StartupLogMarker, port: UInt16, processPresent: Bool) -> String {
        let err = textSince(marker.stderr, in: errLogURL)
        if err.contains("NoShareableContent") || err.contains("declined TCC") {
            return "Screen Recording permission isn't granted to S MacRDP.app. Enable it in "
                + "System Settings → Privacy & Security, then start the server again."
        }
        let recent = textSince(marker.main, in: logURL)
        if recent.contains("Screen Recording permission NOT granted") {
            return "Screen Recording permission isn't granted to S MacRDP.app. Enable it in "
                + "System Settings → Privacy & Security, then start the server again."
        }
        if (recent + err).localizedCaseInsensitiveContains("Address already in use") {
            return "RDP port \(port) is already in use. Stop the other server or choose a different port in Connection."
        }
        if processPresent {
            return "The server process started, but the Controller couldn't confirm that port \(port) is listening. Check Open Logs before connecting."
        }
        let state = run("/bin/launchctl", ["print", service], timeout: 4).stdout
        if let range = state.range(of: #"last exit code = [^\n]+"#, options: .regularExpression) {
            return "The server exited during startup (\(state[range])). Open Logs for details."
        }
        return "The server didn't stay running. Open Logs for the startup error."
    }

    // MARK: - Keychain password onboarding

    /// The server (run headless by launchd) reads its account password from the
    /// Keychain via the `security` CLI. Native writes explicitly trust that
    /// reader so the headless server keeps working without an access prompt.
    func hasKeychainPassword() -> Bool {
        PasswordKeychain.exists(account: NSUserName())
    }

    /// Warn immediately on launch if no Keychain password is saved yet so the
    /// user never wonders why the server stalls or refuses connections.
    func showMissingPasswordPromptIfNeeded() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let present = self.hasKeychainPassword()
            Self.runOnMainRunLoop { [weak self] in
                guard let self else { return }
                self.cachedHasKeychainPassword = present
                self.settingsWindowController?.model.updateKeychainPasswordPresent(present)
                self.rebuildMenu()
                guard !present else { return }
                let a = NSAlert()
                a.alertStyle = .warning
                a.messageText = "Account password required"
                a.informativeText = "S' MacRDP authenticates RDP logins against your Mac account and "
                    + "requires saving your macOS account password in your login Keychain before the "
                    + "server can start. Without it, the server will wait and cannot accept connections."
                a.addButton(withTitle: "Set Account Password…")
                a.addButton(withTitle: "Later")
                NSApp.activate(ignoringOtherApps: true)
                if a.runModal() == .alertFirstButtonReturn {
                    _ = self.promptAndStorePassword()
                }
            }
        }
    }

    @discardableResult
    func promptAndStorePassword() -> Bool {
        guard !passwordPromptInFlight else { return false }
        passwordPromptInFlight = true
        defer { passwordPromptInFlight = false }
        let a = NSAlert()
        a.messageText = "Enter your macOS account password"
        a.informativeText = "macrdp authenticates RDP clients against your Mac account and "
            + "starts headless via launchd, so the password is stored in your login Keychain. "
            + "It never leaves this Mac."
        a.addButton(withTitle: "Save")
        a.addButton(withTitle: "Cancel")
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "Account password for \(NSUserName())"
        a.accessoryView = field
        a.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        while true {
            guard a.runModal() == .alertFirstButtonReturn else {
                field.stringValue = ""
                return false
            }
            let serverBinPath = locateServerApp(bypassSignatureCache: true)?
                .appendingPathComponent("Contents/MacOS/macrdp").path
            let result = AccountPassword.verifyAndSave(
                account: NSUserName(),
                password: field.stringValue,
                save: { account, pw in
                    PasswordKeychain.save(
                        account: account,
                        password: pw,
                        serverAppPath: serverBinPath,
                        replaceACL: true
                    )
                }
            )
            field.stringValue = ""
            switch result {
            case .saved:
                cachedHasKeychainPassword = true
                settingsWindowController?.model.updateKeychainPasswordPresent(true)
                rebuildMenu()
                return true
            case .invalid:
                a.messageText = "Check your macOS account password"
                a.informativeText = "The password did not match. Nothing was saved. Try again or click Cancel."
            case .verificationUnavailable:
                alert(style: .warning, "Couldn't verify your password",
                      "macOS couldn't confirm your account password. Nothing was saved. Try again later.")
                return false
            case .keychainFailure:
                alert(style: .critical, "Couldn't save password", "Keychain returned an error.")
                return false
            }
        }
    }

    @objc func setPassword() { promptAndStorePassword() }

    func remindPermissions() {
        let a = NSAlert()
        a.messageText = "Grant macrdp two permissions"
        a.informativeText = "macrdp needs Screen Recording (to share the display) and "
            + "Accessibility (to forward keyboard/mouse). Enable S MacRDP.app in System "
            + "Settings → Privacy & Security, then it'll work."
        a.addButton(withTitle: "Open Privacy Settings")
        a.addButton(withTitle: "Later")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn { openScreenRecording() }
    }

    func alert(style: NSAlert.Style, _ message: String, _ info: String) {
        let a = NSAlert()
        a.alertStyle = style
        a.messageText = message
        a.informativeText = info
        a.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        _ = a.runModal()
    }

    /// An attached USB device, for the smart-card trigger picker.
    struct UsbDevice {
        let vid: String // "0x2174" (4-digit lowercase hex)
        let pid: String // "0x2100"
        let label: String // human-readable name
    }

    /// Enumerate attached USB devices via `ioreg -a -r -c IOUSBHostDevice`, which
    /// emits an XML-plist array of device dicts (idVendor/idProduct as decimal
    /// ints, plus name strings). We deliberately use ioreg, NOT
    /// `system_profiler SPUSBDataType`: some USB-C devices (e.g. a Transcend
    /// ESD310C SSD — the dev trigger) are visible in ioreg but never appear in
    /// the SPUSBDataType tree, so a system_profiler-based picker silently misses
    /// them. install-ifd-handler.sh's hint dump already uses ioreg for the same
    /// reason. VID/PID are formatted as the 4-digit lowercase hex the bundle's
    /// Info.plist wants.
    func usbDevices() -> [UsbDevice] {
        let out = run("/usr/sbin/ioreg", ["-a", "-r", "-c", "IOUSBHostDevice"])
        guard out.code == 0, let data = out.stdout.data(using: .utf8),
              let list = try? PropertyListSerialization.propertyList(
                  from: data, options: [], format: nil) as? [[String: Any]] else { return [] }
        func hex4(_ any: Any?) -> String? {
            // idVendor/idProduct come as NSNumber; tolerate a string too.
            if let n = any as? Int { return String(format: "0x%04x", n & 0xFFFF) }
            if let s = any as? String, let n = Int(s) { return String(format: "0x%04x", n & 0xFFFF) }
            return nil
        }
        var devices: [UsbDevice] = []
        var seen = Set<String>()
        for it in list {
            guard let vid = hex4(it["idVendor"]), let pid = hex4(it["idProduct"]) else { continue }
            let name = (it["USB Product Name"] as? String)
                ?? (it["IORegistryEntryName"] as? String) ?? "USB device"
            let man = (it["USB Vendor Name"] as? String) ?? ""
            let label = (man.isEmpty || name.contains(man)) ? name : "\(name) (\(man))"
            // De-dupe identical VID/PID (e.g. two of the same stick) by key.
            let key = "\(vid):\(pid):\(label)"
            if seen.insert(key).inserted { devices.append(UsbDevice(vid: vid, pid: pid, label: label)) }
        }
        return devices
    }

    enum TriggerChoice {
        case cancel // abort the install
        case keepDefault // install, leave the bundle's baked-in trigger
        case device(vid: String, pid: String) // install, rebind to this device
    }

    /// Show a native popup of attached USB devices to use as the smart-card load
    /// trigger (macOS loads the IFD driver only on a USB hotplug whose VID/PID
    /// match the bundle). Returns the user's choice; "Keep default" leaves the
    /// trigger unchanged, a device rebinds it via IFD_VID/IFD_PID.
    func pickUsbTrigger(devices: [UsbDevice]? = nil) -> TriggerChoice {
        let devices = devices ?? usbDevices()
        let a = NSAlert()
        a.messageText = "Choose the USB trigger device"
        a.informativeText = "macOS loads the smart-card driver only while a USB device with a "
            + "matching ID is plugged in. Pick the device you'll keep attached as the trigger "
            + "(any USB stick works), or choose \u{201C}Keep default trigger\u{201D} to leave it "
            + "unchanged."
        a.addButton(withTitle: "Install")
        a.addButton(withTitle: "Cancel")
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 340, height: 26))
        popup.addItem(withTitle: "Keep default trigger")
        for d in devices { popup.addItem(withTitle: "\(d.label)  —  \(d.vid):\(d.pid)") }
        a.accessoryView = popup
        a.window.initialFirstResponder = popup
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return .cancel }
        let idx = popup.indexOfSelectedItem
        if idx <= 0 { return .keepDefault }
        let d = devices[idx - 1]
        return .device(vid: d.vid, pid: d.pid)
    }

    /// One-time privileged install of the smart-card IFD handler (the toggle only
    /// flips the server flag; the handler still has to be copied into the system
    /// drivers dir). Lets the user pick the USB trigger device from a popup
    /// (matching the CLI's select-usb-trigger.sh), passes it to the embedded
    /// installer as IFD_VID/IFD_PID, then runs it (it prompts for admin via its
    /// own GUI dialog).
    @objc func installSmartcardHandler() {
        installSmartcardHandler(completion: nil)
    }

    func installSmartcardHandler(completion: (() -> Void)?) {
        func say(_ msg: String, _ info: String) {
            let a = NSAlert()
            a.messageText = msg
            a.informativeText = info
            a.addButton(withTitle: "OK")
            NSApp.activate(ignoringOtherApps: true)
            _ = a.runModal()
        }
        guard !installerInFlight else {
            say("Installer already running", "Finish the active installer prompt before starting another.")
            completion?()
            return
        }
        guard let app = locateServerApp(bypassSignatureCache: true) else {
            say("S MacRDP.app not found", "Install S MacRDP.app first, then run this again.")
            completion?()
            return
        }
        let installer = app.appendingPathComponent("Contents/Resources/install-ifd-handler.sh").path
        guard FileManager.default.fileExists(atPath: installer) else {
            say("Installer not found",
                "This S MacRDP.app build doesn't bundle the smart-card handler installer.")
            completion?()
            return
        }
        installerInFlight = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let devices = self.usbDevices()
            Self.runOnMainRunLoop { [weak self] in
                guard let self else { return }
                var env: [String: String] = [:]
                var picked: String?
                switch self.pickUsbTrigger(devices: devices) {
                case .cancel:
                    self.installerInFlight = false
                    completion?()
                    return
                case .keepDefault: break
                case let .device(vid, pid):
                    env["IFD_VID"] = vid
                    env["IFD_PID"] = pid
                    picked = "\(vid):\(pid)"
                }
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    guard let self else { return }
                    let out = self.run("/bin/bash", [installer], env: env, timeout: 180)
                    Self.runOnMainRunLoop { [weak self] in
                        guard let self else { return }
                        defer {
                            self.installerInFlight = false
                            completion?()
                        }
                        if out.code == 0 {
                            let trigger = picked.map { "the chosen trigger device (\($0))" } ?? "the USB trigger device"
                            say("Smart-card handler installed",
                                "Unplug/replug \(trigger) so macOS loads the driver, and make sure "
                                    + "the connecting client redirects its smart card.")
                        } else {
                            say("Install failed",
                                out.stdout.isEmpty
                                    ? "The installer exited with code \(out.code)." : String(out.stdout.suffix(800)))
                        }
                    }
                }
            }
        }
    }

    // Standard 16:9 virtual-display resolutions; default 1920×1080.
    static let resolutions: [(Int, Int, String)] = [
        (1280, 720, "1280 × 720"),
        (1600, 900, "1600 × 900"),
        (1920, 1080, "1920 × 1080 (1080p)"),
        (2560, 1440, "2560 × 1440 (1440p)"),
        (3840, 2160, "3840 × 2160 (4K)"),
    ]

    /// (bundle id, menu label) curated shortcuts for the Ctrl→Cmd exclude list —
    /// common editors with an embedded terminal that can't be auto-detected.
    /// Anything else is added via "Add an app…" (which reads the bundle id off the
    /// chosen .app, so no need to know it).
    static let remapExcludeApps: [(String, String)] = [
        ("com.microsoft.VSCode", "Visual Studio Code"),
        ("com.microsoft.VSCodeInsiders", "VS Code — Insiders"),
        ("com.todesktop.230313mzl4w4u92", "Cursor"),
    ]

    /// (config value, menu label) for the keyboard-layout picker. The empty
    /// value = no translation (positional keycodes / US ANSI). Values match the
    /// short names `--keyboard-layout` accepts.
    static let keyboardLayouts: [(String, String)] = [
        ("", "US / default (no translation)"),
        ("british", "British"),
        ("french", "French (AZERTY)"),
        ("german", "German (QWERTZ)"),
        ("swissgerman", "Swiss German"),
        ("spanish", "Spanish"),
        ("italian", "Italian"),
        ("portuguese", "Portuguese"),
        ("brazilian", "Portuguese (Brazil)"),
        ("dutch", "Dutch"),
        ("belgian", "Belgian"),
        ("swedish", "Swedish"),
        ("norwegian", "Norwegian"),
        ("danish", "Danish"),
        ("finnish", "Finnish"),
        ("russian", "Russian"),
        ("polish", "Polish"),
        ("czech", "Czech"),
        ("hungarian", "Hungarian"),
    ]

    @objc func editConfig() { ensureConfigExists(); NSWorkspace.shared.open(configURL) }
    @objc func openLogs() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: logURL.path) {
            let parent = logURL.deletingLastPathComponent()
            try? fm.createDirectory(at: parent, withIntermediateDirectories: true)
            fm.createFile(atPath: logURL.path, contents: Data(), attributes: [.posixPermissions: 0o600])
        }
        NSWorkspace.shared.open(logURL)
    }
    @objc func openScreenRecording() {
        openURL("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }
    @objc func openAccessibility() {
        openURL("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }
    @objc func quit() { quitWithServer() }
    @objc func quitWithServer() {
        guard !terminating else { return }
        quitStopsServer = true
        NSApp.terminate(nil)
    }
    @objc func quitControllerOnly() {
        guard !terminating else { return }
        quitStopsServer = false
        NSApp.terminate(nil)
    }

    func openURL(_ s: String) { if let u = URL(string: s) { NSWorkspace.shared.open(u) } }

    // MARK: - config.env IO

    func readConfig() -> [String: String] {
        guard let data = try? ConfigurationFile.readBoundedData(
            from: configURL,
            maxBytes: 1_048_576,
            domain: "macrdp.Configuration",
            tooLargeMessage: "config.env is larger than 1 MB."
        ),
              let text = String(data: data, encoding: .utf8) else { return [:] }
        return ConfigurationFile.parse(text)
    }

    func saveConfig(changes: [String: String]) throws {
        try ConfigurationFile.save(changes: changes, to: configURL)
    }

    func ensureConfigExists() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: configURL.path) {
            let defaults = """
            BIND="127.0.0.1:3390"
            ALLOW_IP=""
            USE_KEYCHAIN=1
            ENABLE_H264=0
            ENABLE_AAC=0
            AUDIO_CORE_TAP=1
            HIDPI=0
            UNMINIMIZE=0
            APP_SWITCHER_HUD=0
            ALT_TAB_SWITCH=0
            ENABLE_DRIVE_REDIRECTION=0
            ENABLE_SMARTCARD_REDIRECTION=0
            VIRTUAL_DISPLAY=0
            PRIMARY_MODE=none
            VD_WIDTH=1920
            VD_HEIGHT=1080
            EXTRA_FLAGS=""

            """
            try? ConfigurationFile.writePrivateAtomically(Data(defaults.utf8), to: configURL)
        }
    }

    func readCachedConnectionTarget(forKey key: String) -> String? {
        targetCacheLock.lock()
        defer { targetCacheLock.unlock() }
        guard let cached = cachedConnectionTarget,
              cached.key == key,
              ProcessInfo.processInfo.systemUptime < cached.expiresAt else {
            return nil
        }
        return cached.value
    }

    func storeCachedConnectionTarget(_ value: String, forKey key: String, ttl: TimeInterval = 30) {
        targetCacheLock.lock()
        cachedConnectionTarget = (key: key, value: value, expiresAt: ProcessInfo.processInfo.systemUptime + ttl)
        targetCacheLock.unlock()
    }

    // MARK: - Process helper

    func run(
        _ path: String,
        _ args: [String],
        env: [String: String]? = nil,
        timeout: TimeInterval = 15
    )
        -> (code: Int32, stdout: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        if let env = env, !env.isEmpty {
            var merged = ProcessInfo.processInfo.environment
            for (k, v) in env { merged[k] = v }
            p.environment = merged
        }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        do { try p.run() } catch {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
            return (-1, "")
        }
        // Close parent's write end immediately so EOF arrives cleanly once the
        // child (and any inherited subprocesses) exit.
        try? pipe.fileHandleForWriting.close()

        // Drain concurrently with a single-owner POSIX poll/read loop so:
        // (1) verbose children never deadlock on a full pipe buffer,
        // (2) we never call deprecated `readDataToEndOfFile()` or close the
        //     same FileHandle from two threads (which throws an uncaught ObjC
        //     `NSFileHandleOperationException` / SIGABRT), and
        // (3) a grandchild holding stdout open past child exit cannot leak the
        //     reader thread past the 1 s drain window.
        final class StopFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set() {
                lock.lock(); value = true; lock.unlock()
            }
            func get() -> Bool {
                lock.lock(); defer { lock.unlock() }; return value
            }
        }
        let output = ProcessOutputBuffer()
        let readerDone = DispatchSemaphore(value: 0)
        let stopFlag = StopFlag()
        let readHandle = pipe.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            defer {
                try? readHandle.close()
                readerDone.signal()
            }
            let fd = readHandle.fileDescriptor
            var collected = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            while true {
                let pr = Darwin.poll(&pfd, 1, 100)
                if pr > 0 {
                    let n = chunk.withUnsafeMutableBytes { raw -> Int in
                        guard let base = raw.baseAddress else { return 0 }
                        return Darwin.read(fd, base, raw.count)
                    }
                    if n > 0 {
                        collected.append(chunk, count: n)
                        continue
                    }
                    if n == 0 { break }
                    if errno == EINTR { continue }
                    break
                } else if pr < 0 {
                    if errno == EINTR { continue }
                    break
                } else if stopFlag.get() {
                    break
                }
            }
            output.store(collected)
        }

        let timedOut = exited.wait(timeout: .now() + timeout) == .timedOut
        if timedOut {
            p.terminate()
            if exited.wait(timeout: .now() + 0.5) == .timedOut {
                if p.isRunning, p.processIdentifier > 0 {
                    Darwin.kill(p.processIdentifier, SIGKILL)
                }
                _ = exited.wait(timeout: .now() + 0.5)
            }
        }
        p.waitUntilExit()
        if readerDone.wait(timeout: .now() + 1) == .timedOut {
            stopFlag.set()
            _ = readerDone.wait(timeout: .now() + 0.3)
        }
        return (timedOut ? 124 : p.terminationStatus, output.string())
    }
}

// Headless entry for scripted/MDM deploy + testing (no GUI, no status bar).
let cliArgs = CommandLine.arguments
if cliArgs.contains("--install-agent") || cliArgs.contains("--print-paths") {
    exit(AppController().runHeadless(cliArgs))
}

let app = NSApplication.shared
let controller = AppController()
app.delegate = controller
app.run()

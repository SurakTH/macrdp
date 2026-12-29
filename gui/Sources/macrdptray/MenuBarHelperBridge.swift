import AppKit
import ControllerCore
import Darwin
import os

private let menuBridgeLogger = Logger(subsystem: "io.github.surakth.macrdp.controller", category: "menubar")

/// Manages the embedded `LSUIElement=true` Menu Bar Helper (`S MacRDP Menu.app`)
/// over private anonymous stdin/stdout NDJSON pipes. Keeping the `NSStatusItem`
/// in a separate pure-`.accessory` process guarantees native Full Screen Space
/// Menu Bar clicks while the main Controller stays a full `.regular` Dock app.
final class MenuBarHelperBridge: @unchecked Sendable {
    private let onAction: (MenuBarAction) -> Void
    private let onFallbackRequired: () -> Void
    private let lock = NSLock()
    private let writeQueue = DispatchQueue(
        label: "io.github.surakth.macrdp.controller.menubar.write",
        qos: .userInitiated
    )
    private var process: Process?
    private var inWriteHandle: FileHandle?
    private var latestSnapshot: MenuBarSnapshot?
    private var lastSentSnapshot: MenuBarSnapshot?
    private var drainScheduled = false
    private var stopped = false
    private var restartCount = 0
    private var lastLaunchUptime: TimeInterval = 0

    init(
        onAction: @escaping (MenuBarAction) -> Void,
        onFallbackRequired: @escaping () -> Void = {}
    ) {
        self.onAction = onAction
        self.onFallbackRequired = onFallbackRequired
    }

    /// Locate the embedded helper executable inside `S MacRDP Controller.app`,
    /// falling back to a sibling `macrdpmenu` binary for unbundled `swift run`.
    static func locateHelperExecutable() -> URL? {
        let fm = FileManager.default
        let embeddedApp = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/S MacRDP Menu.app", isDirectory: true)
        let embeddedBin = embeddedApp.appendingPathComponent("Contents/MacOS/macrdpmenu")
        if fm.isExecutableFile(atPath: embeddedBin.path) {
            if let ownTeamID = PasswordKeychain.teamIdentifier(atPath: Bundle.main.bundlePath) {
                guard PasswordKeychain.teamIdentifier(atPath: embeddedApp.path) == ownTeamID else {
                    return nil
                }
            }
            return embeddedBin
        }
        if let exeDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            let sibling = exeDir.appendingPathComponent("macrdpmenu")
            if fm.isExecutableFile(atPath: sibling.path) {
                return sibling
            }
        }
        return nil
    }

    /// Launch the helper process. Returns `false` if no helper executable is
    /// available (caller can fall back to an in-process `NSStatusItem`).
    @discardableResult
    func start() -> Bool {
        guard let helperURL = Self.locateHelperExecutable() else {
            return false
        }
        return launch(helperURL: helperURL)
    }

    /// Coalesce and push a menu snapshot to the helper asynchronously off the
    /// main thread so a stalled helper pipe can never block AppKit.
    func send(_ snapshot: MenuBarSnapshot) {
        lock.lock()
        let unchanged = (snapshot == latestSnapshot && snapshot == lastSentSnapshot)
        latestSnapshot = snapshot
        let shouldSchedule = !unchanged && !drainScheduled && !stopped && inWriteHandle != nil
        if shouldSchedule {
            drainScheduled = true
        }
        lock.unlock()
        if shouldSchedule {
            scheduleWriteDrain()
        }
    }

    func stop() {
        lock.lock()
        stopped = true
        let proc = process
        let handle = inWriteHandle
        process = nil
        inWriteHandle = nil
        lastSentSnapshot = nil
        drainScheduled = false
        lock.unlock()

        // Terminate the helper FIRST so any in-flight blocking write on
        // `writeQueue` immediately unwinds with EPIPE before closing the fd.
        if let proc, proc.isRunning {
            proc.terminate()
        }
        if let handle {
            writeQueue.async {
                try? handle.close()
            }
        }
    }

    private func scheduleWriteDrain() {
        writeQueue.async { [weak self] in
            guard let self else { return }
            while true {
                self.lock.lock()
                guard !self.stopped,
                      let handle = self.inWriteHandle,
                      let snapshot = self.latestSnapshot,
                      snapshot != self.lastSentSnapshot else {
                    self.drainScheduled = false
                    self.lock.unlock()
                    return
                }
                self.lastSentSnapshot = snapshot
                self.lock.unlock()

                if let data = try? MenuBarIPC.encodeLine(snapshot) {
                    self.writeAll(data, to: handle.fileDescriptor)
                }
            }
        }
    }

    private func launch(helperURL: URL) -> Bool {
        let inPipe = Pipe()
        let outPipe = Pipe()
        let proc = Process()
        proc.executableURL = helperURL
        var env = ProcessInfo.processInfo.environment
        env["MACRDP_MENU_PARENT"] = String(getpid())
        proc.environment = env
        proc.standardInput = inPipe
        proc.standardOutput = outPipe

        do {
            try proc.run()
            menuBridgeLogger.notice("Launched macrdpmenu helper pid=\(proc.processIdentifier)")
        } catch {
            menuBridgeLogger.error("Failed to launch macrdpmenu helper: \(error.localizedDescription, privacy: .public)")
            try? inPipe.fileHandleForReading.close()
            try? inPipe.fileHandleForWriting.close()
            try? outPipe.fileHandleForReading.close()
            try? outPipe.fileHandleForWriting.close()
            return false
        }

        // Parent keeps only inPipe.write and outPipe.read.
        try? inPipe.fileHandleForReading.close()
        try? outPipe.fileHandleForWriting.close()

        lock.lock()
        if stopped {
            lock.unlock()
            try? inPipe.fileHandleForWriting.close()
            try? outPipe.fileHandleForReading.close()
            if proc.isRunning { proc.terminate() }
            return false
        }
        process = proc
        inWriteHandle = inPipe.fileHandleForWriting
        lastSentSnapshot = nil
        lastLaunchUptime = ProcessInfo.processInfo.systemUptime
        let shouldDrain = latestSnapshot != nil && !drainScheduled
        if shouldDrain {
            drainScheduled = true
        }
        lock.unlock()

        if shouldDrain {
            scheduleWriteDrain()
        }

        startStdoutReader(handle: outPipe.fileHandleForReading)

        proc.terminationHandler = { [weak self] exited in
            self?.handleTermination(exited: exited, helperURL: helperURL)
        }
        return true
    }

    private func startStdoutReader(handle: FileHandle) {
        Thread.detachNewThread { [weak self] in
            defer { try? handle.close() }
            let fd = handle.fileDescriptor
            var buffer = Data()
            var dropOversizedLine = false
            var chunk = [UInt8](repeating: 0, count: 4096)

            while true {
                let n = chunk.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    return Darwin.read(fd, base, raw.count)
                }
                if n == 0 { break }
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                for byte in chunk[0..<n] {
                    if byte == 0x0A {
                        if !dropOversizedLine, let action = MenuBarIPC.decodeAction(from: buffer) {
                            menuBridgeLogger.notice("Received action from macrdpmenu: \(action.rawValue, privacy: .public)")
                            // Dispatch directly onto the Main CFRunLoop in defaultMode
                            // (NOT DispatchQueue.main and NOT commonModes) so:
                            // (1) NSApp.terminate / NSAlert.runModal never execute inside
                            //     _dispatch_main_queue_drain, and
                            // (2) Menu Bar clicks never re-enter an already-active modal
                            //     panel (NSModalPanelRunLoopMode).
                            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) {
                                self?.onAction(action)
                            }
                            CFRunLoopWakeUp(CFRunLoopGetMain())
                        }
                        buffer.removeAll(keepingCapacity: true)
                        dropOversizedLine = false
                    } else if !dropOversizedLine {
                        if buffer.count < MenuBarIPC.maxLineBytes {
                            buffer.append(byte)
                        } else {
                            dropOversizedLine = true
                            buffer.removeAll(keepingCapacity: true)
                        }
                    }
                }
            }
        }
    }

    private func handleTermination(exited: Process, helperURL: URL) {
        lock.lock()
        guard !stopped, process === exited else {
            lock.unlock()
            return
        }
        let uptime = ProcessInfo.processInfo.systemUptime - lastLaunchUptime
        if uptime > 60 {
            restartCount = 0
        }
        restartCount += 1
        let attempt = restartCount
        let oldHandle = inWriteHandle
        process = nil
        inWriteHandle = nil
        lastSentSnapshot = nil
        drainScheduled = false
        lock.unlock()

        if let oldHandle {
            writeQueue.async {
                try? oldHandle.close()
            }
        }

        menuBridgeLogger.notice("macrdpmenu helper exited status=\(exited.terminationStatus) attempt=\(attempt)")
        guard attempt <= 5 else {
            triggerFallback()
            return
        }
        let delay = min(8.0, pow(2.0, Double(attempt - 1)))
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let shouldRelaunch = !self.stopped && self.process == nil
            self.lock.unlock()
            if shouldRelaunch, !self.launch(helperURL: helperURL) {
                self.triggerFallback()
            }
        }
    }

    private func triggerFallback() {
        lock.lock()
        let isStopped = stopped
        lock.unlock()
        guard !isStopped else { return }
        menuBridgeLogger.error("macrdpmenu helper unavailable; activating in-process statusItem fallback")
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) { [weak self] in
            self?.onFallbackRequired()
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    private func writeAll(_ data: Data, to fd: Int32) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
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
}

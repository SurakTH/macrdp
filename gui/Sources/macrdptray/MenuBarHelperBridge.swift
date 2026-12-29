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
    private let lock = NSLock()
    private let writeLock = NSLock()
    private var process: Process?
    private var inWriteHandle: FileHandle?
    private var latestSnapshot: MenuBarSnapshot?
    private var stopped = false
    private var restartCount = 0
    private var lastLaunchUptime: TimeInterval = 0

    init(onAction: @escaping (MenuBarAction) -> Void) {
        self.onAction = onAction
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

    func send(_ snapshot: MenuBarSnapshot) {
        guard let data = try? MenuBarIPC.encodeLine(snapshot) else { return }
        writeLock.lock()
        defer { writeLock.unlock() }
        lock.lock()
        latestSnapshot = snapshot
        let handle = inWriteHandle
        lock.unlock()
        guard let handle else { return }
        writeAll(data, to: handle.fileDescriptor)
    }

    func stop() {
        writeLock.lock()
        lock.lock()
        stopped = true
        let proc = process
        let handle = inWriteHandle
        process = nil
        inWriteHandle = nil
        lock.unlock()
        try? handle?.close()
        writeLock.unlock()

        if let proc, proc.isRunning {
            proc.terminate()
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

        writeLock.lock()
        lock.lock()
        if stopped {
            lock.unlock()
            writeLock.unlock()
            try? inPipe.fileHandleForWriting.close()
            try? outPipe.fileHandleForReading.close()
            if proc.isRunning { proc.terminate() }
            return false
        }
        process = proc
        inWriteHandle = inPipe.fileHandleForWriting
        lastLaunchUptime = ProcessInfo.processInfo.systemUptime
        let pendingSnapshot = latestSnapshot
        lock.unlock()

        if let pendingSnapshot, let data = try? MenuBarIPC.encodeLine(pendingSnapshot) {
            writeAll(data, to: inPipe.fileHandleForWriting.fileDescriptor)
        }
        writeLock.unlock()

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
                            // Dispatch directly onto the Main CFRunLoop rather than
                            // DispatchQueue.main so NSApp.terminate(nil) / NSAlert.runModal()
                            // never run inside _dispatch_main_queue_drain and deadlock
                            // async DispatchQueue.main replies (e.g. applicationShouldTerminate).
                            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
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
        writeLock.lock()
        lock.lock()
        guard !stopped, process === exited else {
            lock.unlock()
            writeLock.unlock()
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
        lock.unlock()
        try? oldHandle?.close()
        writeLock.unlock()

        menuBridgeLogger.notice("macrdpmenu helper exited status=\(exited.terminationStatus) attempt=\(attempt)")
        guard attempt <= 5 else { return }
        let delay = min(8.0, pow(2.0, Double(attempt - 1)))
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let shouldRelaunch = !self.stopped && self.process == nil
            self.lock.unlock()
            if shouldRelaunch {
                _ = self.launch(helperURL: helperURL)
            }
        }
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

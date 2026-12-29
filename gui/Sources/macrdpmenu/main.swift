// S' MacRDP Menu Bar Helper (`macrdpmenu`).
//
// A dedicated LSUIElement=true (.accessory) helper process embedded inside
// `S MacRDP Controller.app/Contents/Helpers/S MacRDP Menu.app`. Keeping the
// NSStatusItem in a pure accessory helper with zero windows guarantees that
// clicking the Menu Bar icon opens the dropdown cleanly in native macOS Full
// Screen Spaces (macOS 14–27) without Space-switching bugs, while the main
// `S MacRDP Controller.app` remains a full `.regular` Dock application.
//
// IPC: anonymous stdin/stdout pipes (NDJSON, max 64 KiB/line) with the parent
// controller process + kqueue(EVFILT_PROC, NOTE_EXIT) parent-death watchdog.

import AppKit
import ControllerCore
import Darwin
import os

private let parentPID: pid_t? = ProcessInfo.processInfo.environment["MACRDP_MENU_PARENT"].flatMap { Int32($0) }
private let logger = Logger(subsystem: "io.github.surakth.macrdp.controller.menu", category: "menubar")

final class MenuBarHelperDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let statusMenu = NSMenu()
    private var menuIsOpen = false
    private var needsMenuRebuild = false
    private var snapshot = MenuBarSnapshot(
        header: "S' MacRDP Controller",
        running: false,
        loaded: false,
        tooltip: "S' MacRDP Controller",
        hasKeychainPassword: true
    )
    private let writeLock = NSLock()

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let bundleID = Bundle.main.bundleIdentifier ?? "io.github.surakth.macrdp.controller.menu"
        statusItem.autosaveName = "\(bundleID).statusItem"
        if let button = statusItem.button {
            button.image = NSImage(
                systemSymbolName: "display",
                accessibilityDescription: "S' MacRDP Controller"
            )
            button.image?.isTemplate = true
            button.alphaValue = 0.4
            button.toolTip = snapshot.tooltip
        }
        // Attach the native NSMenu directly to the pure LSUIElement (.accessory)
        // statusItem. Native AppKit positioning aligns cleanly on standard,
        // Notch, and macOS 26/27 Liquid Glass menu bars without scroll-arrow
        // clipping, and delivers Full Screen clicks reliably because this helper
        // has no windows and never toggles activation policy.
        statusMenu.autoenablesItems = false
        statusMenu.delegate = self
        statusItem.menu = statusMenu
        rebuildMenu()
        startStdinReader()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if !menuIsOpen {
            needsMenuRebuild = false
            rebuildMenu()
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuIsOpen = true
    }

    func menuDidClose(_ menu: NSMenu) {
        menuIsOpen = false
        if needsMenuRebuild {
            // Defer removeAllItems() to the next runloop turn so macOS 14+
            // (`NSCocoaMenuImpl`) finishes dispatching the clicked item's
            // target/action before items are detached.
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.menuIsOpen, self.needsMenuRebuild else { return }
                self.needsMenuRebuild = false
                self.rebuildMenu()
            }
        }
    }

    private func apply(_ next: MenuBarSnapshot) {
        guard next != snapshot else { return }
        snapshot = next
        statusItem.button?.alphaValue = next.running ? 1.0 : 0.4
        statusItem.button?.toolTip = next.tooltip
        if menuIsOpen {
            // Never tear down / recreate menu items while the user is hovering
            // or clicking inside the open dropdown; apply after close instead.
            needsMenuRebuild = true
        } else {
            rebuildMenu()
        }
    }

    private func rebuildMenu() {
        let menu = statusMenu
        menu.removeAllItems()

        let headerItem = NSMenuItem(title: snapshot.header, action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)

        if !snapshot.hasKeychainPassword {
            menu.addItem(makeItem("⚠️ Account password not set — Set Password…", action: .setPassword))
        }
        if !snapshot.running, let err = snapshot.lastServerError {
            let errItem = NSMenuItem(title: "⚠️ \(err)", action: nil, keyEquivalent: "")
            errItem.isEnabled = false
            menu.addItem(errItem)
        }
        if let mismatch = snapshot.versionMismatch {
            let mismatchItem = NSMenuItem(title: mismatch, action: nil, keyEquivalent: "")
            mismatchItem.isEnabled = false
            menu.addItem(mismatchItem)
        }

        menu.addItem(.separator())
        menu.addItem(makeItem("Show S' MacRDP Controller…", action: .showSettings))
        menu.addItem(.separator())

        if let busyTitle = snapshot.busyTitle {
            let busyItem = NSMenuItem(title: busyTitle, action: nil, keyEquivalent: "")
            busyItem.isEnabled = false
            menu.addItem(busyItem)
        } else if snapshot.running {
            menu.addItem(makeItem("Stop", action: .stop))
            menu.addItem(makeItem("Restart", action: .restart))
        } else {
            menu.addItem(makeItem(snapshot.loaded ? "Start" : "Start (first run sets up)", action: .start))
        }

        menu.addItem(.separator())
        menu.addItem(makeItem("Check for Updates…", action: .checkForUpdates))
        menu.addItem(.separator())

        if snapshot.loaded {
            menu.addItem(makeItem("Quit Controller Only (Keep Server Running)", action: .quitControllerOnly))
            menu.addItem(makeItem("Quit S' MacRDP (Stop Server)", action: .quitWithServer))
        } else {
            menu.addItem(makeItem("Quit S' MacRDP", action: .quitWithServer))
        }
    }

    private func makeItem(_ title: String, action: MenuBarAction) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(handleMenuAction(_:)), keyEquivalent: "")
        item.target = self
        item.isEnabled = true
        item.representedObject = action.rawValue
        return item
    }

    @objc private func handleMenuAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let action = MenuBarAction(rawValue: raw) else { return }
        logger.notice("handleMenuAction: \(action.rawValue, privacy: .public)")
        yieldActivationIfNeeded(for: action)
        sendAction(action)
    }

    /// Hand cooperative activation (macOS 14–27) from this active helper to the
    /// background `.regular` Controller app before dispatching actions that may
    /// present a window or modal alert (including Stop/Restart error or password
    /// prompts; yielding grants permission without forcing a Space switch unless
    /// the Controller explicitly activates).
    private func yieldActivationIfNeeded(for action: MenuBarAction) {
        _ = action
        if #available(macOS 14.0, *),
           let pid = parentPID,
           let parentApp = NSRunningApplication(processIdentifier: pid) {
            NSApp.yieldActivation(to: parentApp)
        }
    }

    private func sendAction(_ action: MenuBarAction) {
        guard let data = try? MenuBarIPC.encodeLine(MenuBarActionMessage(action: action)) else { return }
        writeLock.lock()
        defer { writeLock.unlock() }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(STDOUT_FILENO, base.advanced(by: written), raw.count - written)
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

    private func startStdinReader() {
        Thread.detachNewThread { [weak self] in
            var buffer = Data()
            var dropOversizedLine = false
            var chunk = [UInt8](repeating: 0, count: 4096)

            while true {
                let n = chunk.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    return Darwin.read(STDIN_FILENO, base, raw.count)
                }
                if n == 0 {
                    // Parent closed stdin (clean shutdown or crash): exit immediately.
                    _exit(0)
                }
                if n < 0 {
                    if errno == EINTR { continue }
                    _exit(0)
                }

                for byte in chunk[0..<n] {
                    if byte == 0x0A {
                        if !dropOversizedLine, let snapshot = MenuBarIPC.decodeSnapshot(from: buffer) {
                            DispatchQueue.main.async {
                                self?.apply(snapshot)
                            }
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
}

private func watchParent(_ pid: pid_t) {
    let initialPPID = getppid()
    if initialPPID == 1 && pid != 1 {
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
            _exit(0)
        }
        while true {
            if kill(pid, 0) != 0 || (enforcePPID && getppid() != pid) {
                _exit(0)
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
    }
}

signal(SIGPIPE, SIG_IGN)
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = MenuBarHelperDelegate()
app.delegate = delegate
if let pp = parentPID {
    watchParent(pp)
}
app.run()

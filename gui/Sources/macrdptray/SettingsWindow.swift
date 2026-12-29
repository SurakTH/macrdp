import AppKit
import UniformTypeIdentifiers
import ControllerCore
import SwiftUI
import Network

// The tabbed Settings window opened by "Show S' MacRDP Controller…". A SwiftUI
// view hosted in an NSPanel so it can open over native Full Screen Spaces
// while the controller stays permanently in .accessory mode (no Dock icon, no
// activation-policy toggling that breaks NSStatusItem clicks in Full Screen).
// Standard editing shortcuts (Cmd+C/V/X/A/Z/W/Q) still work via NSApp.mainMenu.

final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    let model: SettingsModel
    private let onClose: () -> Void

    init(controller: AppController, onClose: @escaping () -> Void) {
        self.model = SettingsModel(controller: controller)
        self.onClose = onClose
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        panel.minSize = NSSize(width: 740, height: 650)
        panel.title = controller.controllerVersionInfo().windowTitle
        panel.contentViewController = NSHostingController(rootView: SettingsView(model: model))
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.center()
        super.init(window: panel)
        panel.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not supported") }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window?.orderFrontRegardless()
        window?.makeKeyAndOrderFront(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard model.isDirty else { return true }
        let a = NSAlert()
        a.messageText = "Discard unsaved changes?"
        a.informativeText = "Some settings haven't been applied yet. Close and discard them?"
        a.addButton(withTitle: "Discard")
        a.addButton(withTitle: "Cancel")
        return a.runModal() == .alertFirstButtonReturn
    }

    func windowWillClose(_ notification: Notification) {
        onClose()
    }
}

// MARK: - Controller wiring

extension AppController {
    /// Open (or bring forward) the Settings window.
    @objc func showSettings() {
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController(controller: self) { [weak self] in
                self?.settingsWindowController = nil
            }
        }
        settingsWindowController?.show()
    }

    /// Open the Settings window (if needed) and navigate it to a section — the
    /// action behind the main-menu "Section" items.
    @objc func selectSection(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let s = SettingsSection(rawValue: raw) else { return }
        showSettings()
        settingsWindowController?.model.section = s
    }

    /// A minimal main menu so the standard editing shortcuts (Cmd+C/V/X/Z/A) work
    /// in the window's text fields and Cmd+W/Cmd+Q behave. Set once at launch; it
    /// only shows while the app is .regular (the Settings window open).
    func installMainMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About S' MacRDP Controller", action: #selector(showAbout), keyEquivalent: "")
        let checkUpdatesItem = NSMenuItem(
            title: "Check for Updates…",
            action: #selector(checkForUpdatesMenuAction),
            keyEquivalent: ""
        )
        checkUpdatesItem.target = self
        appMenu.addItem(checkUpdatesItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide S' MacRDP Controller", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        let quitItem = NSMenuItem(
            title: "Quit S' MacRDP",
            action: #selector(quitWithServer),
            keyEquivalent: "q"
        )
        quitItem.target = self
        appMenu.addItem(quitItem)
        appItem.submenu = appMenu

        let editItem = NSMenuItem()
        main.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu

        // Section menu — the same categories as the sidebar, navigable from the
        // menu bar (⌘1…⌘9, ⌘0). Each item drives SettingsModel.section.
        let sectionItem = NSMenuItem()
        main.addItem(sectionItem)
        let sectionMenu = NSMenu(title: "Section")
        for (i, s) in SettingsSection.allCases.enumerated() {
            let key: String
            if i < 9 { key = String(i + 1) }
            else if i == 9 { key = "0" }
            else { key = "" }
            let mi = NSMenuItem(
                title: s.title, action: #selector(selectSection(_:)),
                keyEquivalent: key)
            mi.target = self
            mi.representedObject = s.rawValue
            sectionMenu.addItem(mi)
        }
        sectionItem.submenu = sectionMenu

        let windowItem = NSMenuItem()
        main.addItem(windowItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = windowMenu

        NSApp.mainMenu = main
    }
}

// MARK: - Sections

/// The settings categories — grouped in the sidebar AND mirrored in the
/// main-menu "Section" menu (each drives `SettingsModel.section`).
enum SettingsSection: String, CaseIterable, Identifiable {
    case status, performance
    case connection, video, display, audio, input, redirection
    case permissions, advanced

    enum Group: String, CaseIterable, Identifiable {
        case monitor, configure, system
        var id: String { rawValue }
        var title: String {
            switch self {
            case .monitor: return "Monitor"
            case .configure: return "Configure"
            case .system: return "System"
            }
        }
        var sections: [SettingsSection] {
            switch self {
            case .monitor: return [.status, .performance]
            case .configure: return [.connection, .video, .display, .audio, .input, .redirection]
            case .system: return [.permissions, .advanced]
            }
        }
    }

    var id: String { rawValue }
    var title: String {
        switch self {
        case .status: return "Status"
        case .performance: return "Performance"
        case .connection: return "Connection"
        case .video: return "Video"
        case .display: return "Display"
        case .audio: return "Audio"
        case .input: return "Input"
        case .redirection: return "Redirection"
        case .permissions: return "Permissions"
        case .advanced: return "Advanced"
        }
    }
    var icon: String {
        switch self {
        case .status: return "gauge.medium"
        case .performance: return "chart.xyaxis.line"
        case .connection: return "network"
        case .video: return "video"
        case .display: return "display"
        case .audio: return "speaker.wave.2"
        case .input: return "keyboard"
        case .redirection: return "arrow.left.arrow.right"
        case .permissions: return "lock.shield"
        case .advanced: return "gearshape.2"
        }
    }
}

// MARK: - Root view

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    @State private var showPresetsPopover = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                // Grouped categories (System-Settings-style sidebar).
                VStack(spacing: 0) {
                    List(selection: Binding(
                        get: { model.section },
                        set: { if let s = $0 { model.section = s } })) {
                        ForEach(SettingsSection.Group.allCases) { group in
                            Section(group.title) {
                                ForEach(group.sections) { section in
                                    Label(section.title, systemImage: section.icon).tag(section)
                                }
                            }
                        }
                    }
                    .listStyle(.sidebar)

                    Divider()

                    Button {
                        model.controller.showAbout()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "info.circle")
                                .font(.caption2)
                            Text(model.controller.controllerVersionInfo().formatted)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                        }
                        .foregroundColor(.primary.opacity(0.8))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.07))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.vertical, 8)
                    .padding(.horizontal, 10)
                    .help("About S' MacRDP Controller")
                }
                .frame(width: 184)

                Divider()

                detail.frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Divider()

            HStack {
                status
                Spacer()
                Button {
                    showPresetsPopover.toggle()
                } label: {
                    Label("Presets…", systemImage: "bookmark")
                }
                .popover(isPresented: $showPresetsPopover, arrowEdge: .top) {
                    PersonalPresetsPopover(model: model)
                }
                .help("Save or load personal Video, Audio, and Shortcut presets")
                Button("Revert") { model.revert() }
                    .disabled(!model.isDirty || model.serverBusy)
                Button("Apply") { model.apply() }
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled((!model.isDirty && !model.restartRequired) || model.validationError != nil || model.serverBusy || !model.serverStatusKnown)
            }
            .padding(12)
        }
        .frame(minWidth: 660, minHeight: 560)
    }

    @ViewBuilder private var detail: some View {
        switch model.section {
        case .status: StatusView(model: model)
        case .connection: ConnectionTab(model: model)
        case .performance: PerformanceTab(model: model)
        case .video: VideoTab(model: model)
        case .audio: AudioTab(model: model)
        case .display: DisplayTab(model: model)
        case .input: InputTab(model: model)
        case .redirection: RedirectionTab(model: model)
        case .advanced: AdvancedTab(model: model)
        case .permissions: PermissionsTab(model: model)
        }
    }

    @ViewBuilder private var status: some View {
        if !model.serverStatusKnown {
            Label("Checking server status…", systemImage: "clock")
                .font(.callout).foregroundColor(.secondary)
        } else if let error = model.validationError {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .font(.callout).foregroundColor(.red)
        } else if let action = model.serverAction {
            Label(action.progressTitle, systemImage: "arrow.triangle.2.circlepath")
                .font(.callout).foregroundColor(.secondary)
        } else if let error = model.applyError {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .font(.callout).foregroundColor(.red)
                .fixedSize(horizontal: false, vertical: true)
        } else if model.isDirty {
            Label(model.serverRunning ? "Unsaved changes — Apply to save and restart" : "Unsaved changes — Apply to save",
                  systemImage: "pencil.circle")
                .font(.callout).foregroundColor(.secondary)
        } else if let message = model.applySuccessMessage {
            Label(message,
                  systemImage: "checkmark.circle.fill")
                .font(.callout).foregroundColor(.secondary)
        } else {
            Text(model.serverRunning ? "Server running" : "Server stopped")
                .font(.callout).foregroundColor(.secondary)
        }
    }
}

// MARK: - Tabs & Personal Presets Popover

private struct PersonalPresetsPopover: View {
    @ObservedObject var model: SettingsModel

    private var nameEmpty: Bool {
        model.personalPresetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Personal Presets")
                .font(.headline)
            Picker("Saved preset", selection: Binding(
                get: { model.personalPresetID },
                set: { model.selectPersonalPreset($0) })) {
                Text("Choose a preset…").tag(Optional<UUID>.none)
                ForEach(model.personalPresets) { preset in
                    Text(preset.name).tag(Optional(preset.id))
                }
            }
            .labelsHidden()

            TextField("Preset name", text: $model.personalPresetName,
                      prompt: Text("e.g. 1440p · flush 10 ms"))
                .textFieldStyle(.roundedBorder)

            HStack {
                Button("Load") { model.loadPersonalPreset() }
                    .disabled(model.selectedPersonalPreset == nil || model.serverBusy)
                Button("Save New") { model.savePersonalPreset() }
                    .disabled(nameEmpty || model.validationError != nil)
                Spacer()
                Menu("Manage") {
                    Button("Replace with Current Draft") { model.savePersonalPreset(replace: true) }
                        .disabled(model.selectedPersonalPreset == nil || model.validationError != nil || nameEmpty)
                    Button("Rename") { model.renamePersonalPreset() }
                        .disabled(model.selectedPersonalPreset == nil || nameEmpty)
                    Divider()
                    Button("Import from File…") { importPresets() }
                    Button("Export Selected…") { exportPresets(all: false) }
                        .disabled(model.selectedPersonalPreset == nil)
                    Button("Export All…") { exportPresets(all: true) }
                        .disabled(model.personalPresets.isEmpty)
                    Divider()
                    Button("Delete…", role: .destructive) {
                        let alert = NSAlert()
                        alert.messageText = "Delete this preset?"
                        alert.informativeText = "\(model.selectedPersonalPreset?.name ?? "") will be removed. Current server settings stay unchanged."
                        alert.addButton(withTitle: "Delete")
                        alert.addButton(withTitle: "Cancel")
                        if alert.runModal() == .alertFirstButtonReturn { model.deletePersonalPreset() }
                    }
                    .disabled(model.selectedPersonalPreset == nil)
                }
            }

            if let error = model.presetError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundColor(.red)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let message = model.presetMessage {
                Text(message)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text("Captures Video, Audio, UDP, and Shortcut settings from your current draft. Loading or importing never changes the server until you Apply. Network, accounts, and display settings are kept.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 340)
    }

    private func exportPresets(all: Bool) {
        let data: Data
        do {
            data = try model.exportPersonalPresetsData(all: all)
        } catch {
            model.recordPresetError(error)
            return
        }
        let count = all ? model.personalPresets.count : 1
        let panel = NSSavePanel()
        panel.nameFieldStringValue = model.suggestedPresetExportFilename(all: all)
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.message = all
            ? "Export all saved presets as a JSON file. Network addresses, passwords, and extra flags are excluded."
            : "Export the selected preset as a JSON file. Network addresses, passwords, and extra flags are excluded."
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try data.write(to: url, options: .atomic)
            model.recordPresetExportSuccess(all: all, count: count)
        } catch {
            model.recordPresetError(error)
        }
    }

    private func importPresets() {
        let panel = NSOpenPanel()
        panel.title = "Import Personal Presets"
        panel.message = "Choose a S' MacRDP presets JSON file. Duplicate names are renamed automatically so existing presets are never overwritten."
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.importPersonalPresets(from: url)
    }
}

private struct ConnectionTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section("Network") {
                Toggle("Allow connections from the network", isOn: Binding(
                    get: { model.allowNetwork },
                    set: { on in
                        if on {
                            let a = NSAlert()
                            a.messageText = "Allow connections from the network?"
                            a.informativeText = "macrdp will listen on all interfaces (0.0.0.0), so other "
                                + "devices on your network can connect. Access still requires TLS and your "
                                + "macOS account password — enable only on a network you trust."
                            a.addButton(withTitle: "Allow")
                            a.addButton(withTitle: "Cancel")
                            NSApp.activate(ignoringOtherApps: true)
                            guard a.runModal() == .alertFirstButtonReturn else { return }
                        }
                        model.setAllowNetwork(on)
                    }))
                TextField("Port", text: Binding(
                    get: { model.portNumber }, set: { model.setPortNumber($0) }),
                    prompt: Text("3390"))
                Text("Default: 3390. Apply saves the new port and restarts a running server.")
                    .font(.caption).foregroundColor(.secondary)
                HStack {
                    Text("Configured address")
                    Spacer()
                    Text(model.bindDisplay).foregroundColor(.secondary)
                }
                Text("Off = loopback only (127.0.0.1), reachable from this Mac only.")
                    .font(.caption).foregroundColor(.secondary)
                TextField("Allowed client IPs", text: Binding(
                    get: { model.allowedIPDisplay },
                    set: { model.setAllowedIPs($0) }),
                    prompt: Text("Optional, e.g. 192.168.1.20, 192.168.1.21"))
                    .disabled(!model.allowNetwork)
                if let error = model.validationError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundColor(.red)
                } else {
                    Text("Empty allows any authenticated client. Exact IPv4/IPv6 addresses only; loopback is always allowed.")
                        .font(.caption).foregroundColor(.secondary)
                }
            }
            Section("Account") {
                Button(model.hasKeychainPassword
                    ? "Change Account Password…" : "Set Account Password…") {
                    model.controller.setPassword()
                }
                Text("Stored in your login Keychain; RDP clients authenticate against your Mac account.")
                    .font(.caption).foregroundColor(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

struct ProfileReview: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        if let size = model.profileVirtualDisplaySize {
            VStack(alignment: .leading, spacing: 6) {
                Text("Virtual display is configured for \(size). The profile’s capture size applies to the physical screen.")
                    .font(.caption).foregroundColor(.secondary)
                Button("Display Settings") { model.section = .display }
                    .controlSize(.small)
            }
        }
        let changes = model.pendingProfileChanges
        if !changes.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Changes before Apply").font(.subheadline.weight(.semibold))
                ForEach(changes.prefix(3), id: \.label, content: changeRow)
                if changes.count > 3 {
                    DisclosureGroup("More changes") {
                        ForEach(changes.dropFirst(3), id: \.label, content: changeRow)
                    }
                }
            }
        }
    }

    private func changeRow(_ change: SettingsModel.ProfileChange) -> some View {
        LabeledContent(change.label) {
            Text("\(change.saved) → \(change.pending)")
                .foregroundColor(.secondary)
                .multilineTextAlignment(.trailing)
        }
        .font(.caption)
    }
}


private func logCapture(_ line: String, _ pattern: String) -> String? {
    guard let r = line.range(of: pattern, options: .regularExpression) else { return nil }
    let m = String(line[r])
    if let eq = m.firstIndex(of: "=") { return String(m[m.index(after: eq)...]) }
    return m
}

extension AppController {
    /// Address to type into an RDP client. For an all-interface bind, resolve
    /// the active default-route interface so the UI shows a useful LAN address
    /// instead of the non-connectable 0.0.0.0 wildcard. Results are cached for
    /// 30 seconds per (BIND, ALLOW_IP) pair to avoid spawning route/ipconfig on
    /// every status refresh.
    func connectionTarget(config: [String: String]? = nil) -> String {
        let cfg = config ?? readConfig()
        let bind = cfg["BIND"] ?? "127.0.0.1:3390"
        let allowIP = cfg["ALLOW_IP"] ?? ""
        let cacheKey = "\(bind)|\(allowIP)"
        if let cached = readCachedConnectionTarget(forKey: cacheKey) {
            return cached
        }
        let port = RDPListener.port(fromBind: bind).map(String.init) ?? "3390"
        let isWildcard = bind.hasPrefix("0.0.0.0:") || bind.hasPrefix("[::]:")
        guard isWildcard else {
            storeCachedConnectionTarget(bind, forKey: cacheKey)
            return bind
        }
        // Prefer the interface actually routed to an allowed Windows client;
        // the internet default route may be on another LAN or a VPN.
        let clients = allowIP.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { IPv4Address($0) != nil }
        let preferred = clients.lazy.compactMap { self.localLANAddress(to: $0) }.first
        let lanIP = preferred ?? localLANAddress()
        let resolved = "\(lanIP ?? "<Mac LAN IP>"):\(port)"
        // Avoid caching transient "<Mac LAN IP>" fallback for 30 s right after wake/Wi-Fi join.
        storeCachedConnectionTarget(resolved, forKey: cacheKey, ttl: lanIP == nil ? 2 : 30)
        return resolved
    }

    private func localLANAddress(to client: String = "default") -> String? {
        let route = run("/sbin/route", ["-n", "get", client])
        guard route.code == 0 else { return nil }
        let interface = route.stdout
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.hasPrefix("interface:") }?
            .split(separator: ":", maxSplits: 1)
            .last?
            .trimmingCharacters(in: .whitespaces)
        guard let interface, !interface.isEmpty else { return nil }
        let address = run("/usr/sbin/ipconfig", ["getifaddr", interface])
        guard address.code == 0 else { return nil }
        let value = address.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// Live RSS / CPU / uptime of the server process (via `ps`).
    func serverStats(processID: Int? = nil) -> ServerStats {
        guard let pid = processID ?? agentState().pid, pid > 0 else { return .stopped }
        return serverStats(forPID: pid)
    }

    /// Live RSS / CPU / uptime for a known PID without re-querying launchctl.
    func serverStats(forPID pid: Int) -> ServerStats {
        guard pid > 0 else { return .stopped }
        let out = run("/bin/ps", ["-o", "rss=,%cpu=,etime=,%mem=", "-p", String(pid)])
        let f = out.stdout.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).map(String.init)
        guard f.count >= 4 else {
            return ServerStats(running: true, pid: pid, uptime: "—", rssMB: 0, cpu: 0, memPct: 0)
        }
        return ServerStats(
            running: true, pid: pid, uptime: f[2],
            rssMB: (Double(f[0]) ?? 0) / 1024, cpu: Double(f[1]) ?? 0, memPct: Double(f[3]) ?? 0)
    }

    /// The connected RDP client, if any (established TCP on the RDP port via
    /// `lsof`, with client name/build best-effort from the server log).
    func currentConnection(
        pid providedPID: Int? = nil,
        config: [String: String]? = nil,
        logLines: [String]? = nil
    ) -> ConnectionInfo {
        guard let pid = providedPID ?? agentState().pid else { return .none }
        let bind = (config ?? readConfig())["BIND"] ?? "127.0.0.1:3390"
        guard let port = RDPListener.port(fromBind: bind) else { return .none }
        // lsof ORs selection filters by default. Combine PID and TCP state.
        let out = run("/usr/sbin/lsof", ["-nP", "-a", "-p", String(pid), "-iTCP", "-sTCP:ESTABLISHED", "-Fn"], timeout: 1)
        guard out.code == 0, let clientIP = establishedRDPHost(in: out.stdout, localPort: port) else {
            return .none
        }
        var name: String?
        var build: String?
        for line in logLines ?? logTail() where line.contains("client fingerprint client_name=") {
            name = logCapture(line, #"client_name=(\S+)"#)   // later lines win
            build = logCapture(line, #"client_build=(\d+)"#)
        }
        return ConnectionInfo(connected: true, ip: clientIP, name: name, build: build)
    }

    /// Live H.264/HEVC telemetry read directly in-process over the server's
    /// owner-only (`0600`) `AF_UNIX` socket (`~/Library/Application Support/s-macrdp/stats.sock`,
    /// or per-user `$TMPDIR/s-macrdp-stats-<uid>/stats.sock` when `$HOME` is long),
    /// eliminating `/bin/bash` + `nc` subprocess spawns and loopback TCP exposure.
    func liveStats() -> LiveStats? {
        let sockPath = defaultStatsSocketPath()
        guard let data = readUnixSocketOnce(path: sockPath, maxBytes: 64 * 1024, timeoutSecs: 1) else {
            return nil
        }
        return LiveStats.decode(data)
    }

    private func defaultStatsSocketPath() -> String {
        if let env = ProcessInfo.processInfo.environment["MACRDP_STATS_SOCKET"], !env.isEmpty {
            return env
        }
        let primary = configURL.deletingLastPathComponent().appendingPathComponent("stats.sock").path
        if primary.utf8.count < 100 {
            return primary
        }
        let uid = geteuid()
        let fallback = FileManager.default.temporaryDirectory
            .appendingPathComponent("s-macrdp-stats-\(uid)")
            .appendingPathComponent("stats.sock").path
        return fallback.utf8.count < 100 ? fallback : "/tmp/s-macrdp-stats-\(uid)/stats.sock"
    }

    private func readUnixSocketOnce(path: String, maxBytes: Int, timeoutSecs: Int) -> Data? {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var one: Int32 = 1
        Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: timeoutSecs, tv_usec: 0)
        Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard !pathBytes.isEmpty && pathBytes.count <= maxPathLen else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for i in 0..<pathBytes.count {
                raw[i] = pathBytes[i]
            }
        }
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return nil }

        var out = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while out.count < maxBytes {
            let n = chunk.withUnsafeMutableBytes { raw -> Int in
                Darwin.recv(fd, raw.baseAddress!, min(raw.count, maxBytes - out.count), 0)
            }
            if n <= 0 { break }
            out.append(chunk, count: n)
        }
        return out.isEmpty ? nil : out
    }

    /// The standard macOS About panel, populated with the app version + a short
    /// description + the live server status. Resolves version metadata off the
    /// main thread and stays in `.accessory` mode so Full Screen Space clicks
    /// are never disrupted.
    @objc func showAbout() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let comparison = self.versionComparison()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                NSApp.activate(ignoringOtherApps: true)
                let st = self.cachedAgentStateSnapshot
                let statusLine: String
                if let pid = st.pid { statusLine = "Server: running (pid \(pid))" }
                else if st.loaded { statusLine = "Server: installed, stopped" }
                else { statusLine = "Server: not installed" }
                var versionLines = [
                    "Controller: \(comparison.controller.formatted)",
                    "Server: \(comparison.server?.formatted ?? "not found")",
                ]
                if let commit = comparison.controller.gitCommit, !commit.isEmpty {
                    versionLines.append("Commit: \(commit)")
                }
                let body = "Native RDP server for macOS.\n\n"
                    + "RDP clients connect over TLS to your Mac and get the desktop with keyboard, "
                    + "mouse, clipboard and audio — plus optional H.264 video, headless virtual "
                    + "displays, and drive / smart-card / camera / USB redirection.\n\n"
                    + versionLines.joined(separator: "\n") + "\n"
                    + statusLine + "\n\n"
                    + "Maintained by SurakTH. Based on macrdp by Clint Canada and its contributors. "
                    + "Fork-specific improvements were developed with assistance from OpenAI Codex "
                    + "using GPT-5.6 Sol. Licensed under MIT OR Apache-2.0."
                let opts: [NSApplication.AboutPanelOptionKey: Any] = [
                    .applicationName: "S' MacRDP Controller",
                    .applicationVersion: comparison.controller.displayVersion,
                    .credits: NSAttributedString(
                        string: body,
                        attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor]),
                ]
                NSApp.orderFrontStandardAboutPanel(options: opts)
            }
        }
    }
}

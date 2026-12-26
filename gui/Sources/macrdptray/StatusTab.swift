import AppKit
import ControllerCore
import SwiftUI
import UniformTypeIdentifiers

struct ServerStats {
    let running: Bool
    let pid: Int
    let uptime: String
    let rssMB: Double
    let cpu: Double
    let memPct: Double
    static let stopped = ServerStats(running: false, pid: 0, uptime: "", rssMB: 0, cpu: 0, memPct: 0)
}

/// The currently-connected RDP client, from `lsof` (established TCP on the RDP
/// port) + the server log's fingerprint line.
struct ConnectionInfo {
    let connected: Bool
    let ip: String?
    let name: String?
    let build: String?
    static let none = ConnectionInfo(connected: false, ip: nil, name: nil, build: nil)
}

/// Live H.264 telemetry from the server's opt-in loopback stats endpoint.

struct StatusView: View {
    @ObservedObject var model: SettingsModel
    @State private var stats: ServerStats = .stopped
    @State private var credentialStatus: CredentialStatus?
    @State private var refreshing = false
    @State private var screenPermission: Bool?
    @State private var inputPermission: Bool?
    @State private var conn: ConnectionInfo = .none
    @State private var live: LiveStats?
    @State private var versionInfo = VersionComparison(controller: .unknown, server: nil)
    @State private var checkingUpdates = false
    @State private var updateResult: Result<ReleaseUpdateStatus, UpdateCheckError>?
    @State private var copiedBrewUpgrade = false
    private var externalServer: Bool { !stats.running && (live?.processId ?? 0) > 0 }
    @State private var connectTarget = "—"
    @State private var copiedAddress = false

    var body: some View {
        Form {
            if !model.hasKeychainPassword || credentialStatus == .waiting {
                Section("Account password required") {
                    Label(
                        credentialStatus == .waiting
                            ? "The server is waiting for a valid Mac account password in Keychain and cannot accept connections yet."
                            : "Set your Mac account password in Keychain before starting S' MacRDP. Without it, the server cannot authenticate RDP logins.",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.callout)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    Button("Set Account Password…") {
                        if model.controller.promptAndStorePassword() {
                            refresh()
                        }
                    }
                    .disabled(model.serverBusy)
                }
            }
            Section("Server") {
                row("Status", model.serverAction?.progressTitle
                    ?? (!model.serverStatusKnown ? "Checking…" : model.serverRunning
                        ? (credentialStatus == .waiting ? "Waiting for account password"
                            : stats.running ? "Running (pid \(stats.pid))" : "Running")
                        : "Stopped"))
                HStack {
                    Text("Version")
                    Spacer()
                    Text(versionInfo.statusSummary)
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                    if checkingUpdates {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Check for Updates") {
                            checkForUpdates()
                        }
                        .controlSize(.small)
                    }
                }
                if let updateResult {
                    updateStatusView(updateResult)
                }
                if let warning = versionInfo.mismatchWarning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                row("Profile", model.appliedProfile?.title ?? "Custom")
                row("Saved capture", model.savedCaptureSummary)
                row("Saved flush", model.savedFlushSummary)
                row("Saved TCP pacing", model.savedTCPPacingSummary)
                if externalServer, let pid = live?.processId {
                    Label("Terminal server detected (pid \(pid))", systemImage: "terminal")
                    Text("These controls manage the installed server. Stop the terminal test before starting it here. Live video statistics below belong to the terminal server.")
                        .font(.caption).foregroundColor(.secondary)
                }
                HStack {
                    Text("Connect to")
                    Spacer()
                    Text(connectTarget).foregroundColor(.secondary).textSelection(.enabled)
                    Button(copiedAddress ? "Copied" : "Copy address") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(connectTarget, forType: .string)
                        copiedAddress = true
                    }
                    .controlSize(.small)
                    .disabled(connectTarget == "—" || connectTarget.contains("<"))
                    .help("Copy the address to enter in your RDP client")
                    Button("Export .rdp…") {
                        exportConnectionFile()
                    }
                    .controlSize(.small)
                    .disabled(RDPConnectionFile.data(for: connectTarget) == nil)
                    .help("Save a shortcut for Windows Remote Desktop. Requires a reachable Mac address.")
                }
                row("Allowed clients", model.appliedAllowedIPDisplay)
                if stats.running {
                    row("Uptime", stats.uptime.isEmpty ? "—" : stats.uptime)
                    row("Memory", String(format: "%.0f MB  (%.1f%% of RAM)", stats.rssMB, stats.memPct))
                    row("CPU", String(format: "%.1f%%", stats.cpu))
                }
                HStack {
                    Button(model.serverRunning ? "Restart Server" : "Start Server") {
                        model.beginServerAction(model.serverRunning ? .restart : .start)
                    }
                    .disabled(model.serverBusy || !model.serverStatusKnown || externalServer)
                    if model.serverRunning {
                        Button("Stop Server") {
                            model.beginServerAction(.stop)
                        }
                        .disabled(model.serverBusy || !model.serverStatusKnown)
                    }
                    Spacer()
                    Button("Repair Installation") { model.beginServerAction(.repair) }
                        .disabled(model.serverBusy || !model.serverStatusKnown || externalServer)
                        .help("Rebuild the LaunchAgent with the current S MacRDP.app path, then start it")
                }
                if model.serverBusy {
                    ProgressView().controlSize(.small)
                } else if let result = model.serverActionResult, !result.cancelled {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(result.message,
                              systemImage: result.success
                                ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            .font(.caption)
                            .foregroundColor(result.success ? .secondary : .red)
                            .fixedSize(horizontal: false, vertical: true)
                        if result.waitingForPassword {
                            Button("Set Account Password…") {
                                if model.controller.promptAndStorePassword() {
                                    refresh()
                                }
                            }
                            .controlSize(.small)
                        }
                        if result.needsPermissionAttention && !result.running {
                            Button("Open Screen Recording…") { model.controller.openScreenRecording() }
                                .controlSize(.small)
                        }
                    }
                }
            }
            if stats.running && credentialStatus != .waiting,
               screenPermission == false || inputPermission == false {
                Section("Privacy permissions") {
                    if screenPermission == false {
                        Text("Screen Recording is off for S MacRDP.app.")
                        Button("Open Screen Recording…") { model.controller.openScreenRecording() }
                    }
                    if inputPermission == false {
                        Text("Accessibility is off. Windows can see the Mac but cannot control it.")
                        Button("Open Accessibility…") { model.controller.openAccessibility() }
                    }
                    Button("Show Server App for Permissions") { model.section = .permissions }
                }
            }
            Section("Connection") {
                if credentialStatus == .waiting {
                    Text("Update your saved Mac password. The server will check for the change within 30 seconds.")
                        .font(.caption).foregroundColor(.secondary)
                    Button("Update Account Password…") {
                        if model.controller.promptAndStorePassword() {
                            refresh()
                        }
                    }
                        .disabled(model.serverBusy)
                } else if conn.connected {
                    row("Client", conn.name ?? "connected")
                    if let ip = conn.ip { row("Address", ip) }
                    if let b = conn.build { row("Windows build", b) }
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(!model.serverStatusKnown ? "Checking server status…" : model.serverRunning ? "Waiting for an RDP client" : "Start the server to connect")
                        Text("In your RDP client, enter the address above and sign in with your Mac account.")
                            .font(.caption).foregroundColor(.secondary)
                        if !(model.saved["ALLOW_IP"] ?? "").isEmpty {
                            Text("Your client's IP must match Allowed clients above. You can edit the list in Connection settings.")
                                .font(.caption).foregroundColor(.secondary)
                        }
                        Button("Connection Settings") { model.section = .connection }
                            .controlSize(.small)
                    }
                }
            }
            if conn.connected || externalServer {
                Section("Video telemetry") {
                    if let l = live {
                        if l.width > 0 && l.height > 0 { row("Session size", "\(l.width) × \(l.height)") }
                        row("Bitrate", bitrateText(l))
                        row("Capture FPS limit", "\(l.fps) fps")
                        if l.rttMs > 0 { row("Link RTT", "\(l.rttMs) ms") }
                        if l.adaptive { row("Standing queue", "\(l.queueMs) ms") }
                        row("Frames sent", "\(l.frames)")
                    } else {
                        Text("Turn on “Live statistics endpoint” in Advanced (then Apply) to see "
                            + "bitrate, link RTT and frame-rate here. Shown over H.264 and H.265.")
                            .font(.caption).foregroundColor(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .task {
            while !Task.isCancelled {
                await refreshAsync()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private func refresh() {
        Task { await refreshAsync() }
    }

    @MainActor
    private func refreshAsync() async {
        // Gather off the main thread with a single agentState/config/logTail
        // snapshot per tick so the Status view doesn't spawn redundant subprocesses.
        guard !refreshing else { return }
        refreshing = true
        let controller = model.controller
        let snapshot = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let st = controller.agentState()
                let config = controller.readConfig()
                let logs = controller.logTail()
                let s = st.pid.map { controller.serverStats(forPID: $0) } ?? .stopped
                let c = st.pid.map { controller.currentConnection(pid: $0, config: config, logLines: logs) } ?? .none
                let l = (c.connected || !s.running) ? controller.liveStats() : nil
                let target = controller.connectionTarget(config: config)
                let credential = st.pid.flatMap { CredentialStatus.latest(for: $0, in: logs) }
                let permissions = st.pid != nil ? controller.permissionStatus(logLines: logs) : (screen: nil, accessibility: nil)
                let hasPassword = controller.hasKeychainPassword()
                let ver = controller.versionComparison()
                continuation.resume(returning: (s, c, l, target, credential, permissions, hasPassword, ver))
            }
        }
        refreshing = false
        guard !Task.isCancelled else { return }
        let (s, c, l, target, credential, permissions, hasPassword, ver) = snapshot
        versionInfo = ver
        credentialStatus = credential
        screenPermission = permissions.screen
        inputPermission = permissions.accessibility
        stats = s
        conn = c
        live = l
        if connectTarget != target { copiedAddress = false }
        connectTarget = target
        model.updateKeychainPasswordPresent(hasPassword)
        model.updateServerRunning(s.running)
    }

    private func checkForUpdates() {
        guard !checkingUpdates else { return }
        checkingUpdates = true
        copiedBrewUpgrade = false
        let controller = model.controller
        DispatchQueue.global(qos: .utility).async {
            let comparison = controller.versionComparison()
            DispatchQueue.main.async {
                versionInfo = comparison
                UpdateChecker.checkLatestRelease(comparison: comparison) { result in
                    checkingUpdates = false
                    updateResult = result
                }
            }
        }
    }

    @ViewBuilder
    private func updateStatusView(_ result: Result<ReleaseUpdateStatus, UpdateCheckError>) -> some View {
        switch result {
        case .success(.upToDate(_, let latest)):
            Label("Up to date (\(latest.version))", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundColor(.secondary)
        case .success(.updateAvailable(let current, let latest)):
            VStack(alignment: .leading, spacing: 6) {
                Label("Update available: \(latest.version) (installed: \(current))", systemImage: "arrow.down.circle.fill")
                    .font(.caption)
                    .foregroundColor(.accentColor)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Open Release Page") {
                        NSWorkspace.shared.open(latest.releaseURL)
                    }
                    .controlSize(.small)
                    Button(copiedBrewUpgrade ? "Copied" : "Copy brew upgrade") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(LatestReleaseInfo.homebrewUpgradeCommand, forType: .string)
                        copiedBrewUpgrade = true
                    }
                    .controlSize(.small)
                }
            }
        case .success(.serverMissing(let current, let latest)):
            VStack(alignment: .leading, spacing: 6) {
                Label("S MacRDP.app not found (Controller \(current), latest \(latest.version))", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Open Release Page") {
                        NSWorkspace.shared.open(latest.releaseURL)
                    }
                    .controlSize(.small)
                    Button(copiedBrewUpgrade ? "Copied" : "Copy brew upgrade") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(LatestReleaseInfo.homebrewUpgradeCommand, forType: .string)
                        copiedBrewUpgrade = true
                    }
                    .controlSize(.small)
                }
            }
        case .success(.aheadOfLatest(let current, let latest)):
            let detail = current.contains(",") ? "\(current); latest: \(latest.version)" : "latest: \(latest.version)"
            Label("Ahead of latest release (\(detail))", systemImage: "sparkles")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .success(.unknownCurrent(let latest)):
            VStack(alignment: .leading, spacing: 6) {
                Label("Latest release: \(latest.version)", systemImage: "info.circle")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Button("Open Release Page") {
                    NSWorkspace.shared.open(latest.releaseURL)
                }
                .controlSize(.small)
            }
        case .failure(let error):
            Label(error.localizedDescription, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundColor(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func exportConnectionFile() {
        guard let data = RDPConnectionFile.data(for: connectTarget) else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "macrdp.rdp"
        panel.allowedContentTypes = [UTType(filenameExtension: "rdp") ?? .data]
        panel.message = "Open this file in Windows Remote Desktop. It contains only the Mac address and port."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            model.controller.alert(style: .warning, "Couldn't save the RDP shortcut", error.localizedDescription)
        }
    }

    private func bitrateText(_ l: LiveStats) -> String {
        let mbps = Double(l.bitrateBps) / 1_000_000
        if l.adaptive, l.ceilingBps > 0 {
            return String(format: "%.1f Mbps  (ceiling %.0f)", mbps, Double(l.ceilingBps) / 1_000_000)
        }
        return String(format: "%.1f Mbps", mbps)
    }

    private func row(_ key: String, _ value: String) -> some View {
        HStack {
            Text(key)
            Spacer()
            Text(value).foregroundColor(.secondary).textSelection(.enabled)
        }
    }
}

// MARK: - Stats gathering + About (controller-side, no server change)

/// Pull `client_name=…` / `client_build=…` style values out of a log line.

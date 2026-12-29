import AppKit
import ControllerCore
import SwiftUI

struct InputTab: View {
    @ObservedObject var model: SettingsModel
    var body: some View {
        Form {
            Section("Keyboard") {
                Picker("Layout", selection: model.stringBinding("KEYBOARD_LAYOUT", default: "")) {
                    ForEach(AppController.keyboardLayouts, id: \.0) { spec, label in
                        Text(label).tag(spec)
                    }
                }
                Text("Auto-detected from the client by default. Pick one to force it; the Mac's own "
                    + "input source is never changed.")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("Windows shortcuts") {
                Toggle("Remap Ctrl → Cmd (copy/paste etc.)", isOn: model.boolBinding("MAP_CTRL_TO_CMD"))
                if model.bool("MAP_CTRL_TO_CMD") {
                    ExcludeAppsView(model: model)
                }
                Toggle("Option+Space opens Spotlight", isOn: model.boolBinding("ALT_SPACE_SPOTLIGHT"))
            }
            Section("Mouse") {
                Toggle("Reverse scroll direction", isOn: model.boolBinding("REVERSE_SCROLL"))
                Text("For a Mac with natural scrolling on, if remote scrolling comes out backwards.")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("App switching") {
                Toggle("Option+Tab switches apps", isOn: model.boolBinding("ALT_TAB_SWITCH"))
                Toggle("Option+Backtick cycles the app's windows", isOn: model.boolBinding("ALT_BACKTICK_SWITCH"))
                Toggle("Option+Q quits apps", isOn: model.boolBinding("ALT_Q_QUIT"))
                Toggle("App-switcher HUD overlay", isOn: model.boolBinding("APP_SWITCHER_HUD"))
                Toggle("Un-minimize on Cmd+Tab", isOn: model.boolBinding("UNMINIMIZE"))
            }
        }
        .formStyle(.grouped)
    }
}

struct ExcludeAppsView: View {
    @ObservedObject var model: SettingsModel
    var body: some View {
        let custom = model.excludeList().filter { bundle in
            !AppController.remapExcludeApps.contains { $0.0 == bundle }
        }
        Text("Keep Ctrl unmapped in these apps (e.g. editors with an embedded terminal, so Ctrl+C "
            + "stays SIGINT). Standalone terminals are auto-excluded.")
            .font(.caption).foregroundColor(.secondary)
        ForEach(AppController.remapExcludeApps, id: \.0) { bundle, label in
            Toggle(label, isOn: Binding(
                get: { model.isExcluded(bundle) },
                set: { model.toggleExclude(bundle, $0) }))
        }
        ForEach(custom, id: \.self) { bundle in
            Toggle(bundle, isOn: Binding(
                get: { model.isExcluded(bundle) },
                set: { model.toggleExclude(bundle, $0) }))
        }
        HStack {
            Button("Add app…") { model.addExcludeApp() }
            if !model.excludeList().isEmpty {
                Button("Clear list") { model.setExcludeList([]) }
            }
        }
    }
}

struct RedirectionTab: View {
    @ObservedObject var model: SettingsModel
    @State private var cameraBundled = false
    @State private var micStatus: AppController.MicDriverStatus = .notInstalled
    @State private var installerAvailable = false
    @State private var installerBusy = false

    var body: some View {
        Form {
            Text("The connecting client must also opt in to each redirection.")
                .font(.caption).foregroundColor(.secondary)
            Section("Clipboard") {
                Toggle("Keep text formatting (HTML and RTF)", isOn: model.boolBinding("RICH_CLIPBOARD", default: true))
                Text("Plain text is still available when formatting is turned off.")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("Drive") {
                Toggle("Drive redirection", isOn: model.boolBinding("ENABLE_DRIVE_REDIRECTION"))
                Text("The client's drive mounts on the Mac as a real volume (read-write).")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("Smart card") {
                Toggle("Smart-card redirection", isOn: model.boolBinding("ENABLE_SMARTCARD_REDIRECTION"))
                Button("Install smart-card handler…") {
                    installerBusy = true
                    model.controller.installSmartcardHandler {
                        installerBusy = false
                    }
                }
                .disabled(installerBusy)
                Text("The handler must be installed once (needs admin + a USB trigger device).")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("Camera") {
                Toggle("Camera redirection", isOn: model.boolBinding("ENABLE_CAMERA_REDIRECTION"))
                    .disabled(!cameraBundled && !model.bool("ENABLE_CAMERA_REDIRECTION"))
                Button("Enable macrdp Camera…") { model.controller.enableCameraRedirection() }
                    .disabled(!cameraBundled)
                Text(cameraBundled
                    ? "Presents the client's webcam as a “macrdp Camera” in Photo Booth / Zoom / FaceTime. The system extension must be enabled once."
                    : "Not available in ad-hoc CI builds — macOS requires a Developer ID signed & notarized build with the camera system extension (see docs/camera-extension-setup.md).")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("Microphone") {
                Toggle("Microphone redirection", isOn: model.boolBinding("ENABLE_MICROPHONE_REDIRECTION"))
                    .disabled(micStatus == .notInstalled && !model.bool("ENABLE_MICROPHONE_REDIRECTION"))
                HStack {
                    Button(micStatus == .updateAvailable ? "Update macrdp Microphone…"
                               : "Install macrdp Microphone…") {
                        installerBusy = true
                        model.controller.installMicDriver {
                            installerBusy = false
                            refreshDriverStatus()
                        }
                    }
                    .disabled(installerBusy || micStatus == .installed || !installerAvailable)
                    if micStatus != .notInstalled {
                        Button("Remove…") {
                            installerBusy = true
                            model.controller.removeMicDriver {
                                installerBusy = false
                                refreshDriverStatus()
                            }
                        }
                        .disabled(installerBusy || !installerAvailable)
                    }
                }
                Text(micStatus == .notInstalled ? "Driver: not installed"
                        : micStatus == .updateAvailable ? "Driver: installed — this macrdp bundles a newer one"
                        : "Driver: installed")
                    .font(.caption)
                if !installerAvailable {
                    Text("The selected macrdp app does not include the microphone installer.")
                        .font(.caption).foregroundColor(.secondary)
                }
                Text("Presents the client's microphone as “macrdp Microphone” in Zoom / FaceTime / "
                    + "QuickTime. The driver must be installed once (admin; Core Audio restarts, "
                    + "briefly interrupting sound). Other accounts on this Mac can listen to a live "
                    + "stream.")
                    .font(.caption).foregroundColor(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: refreshDriverStatus)
    }

    private func refreshDriverStatus() {
        let controller = model.controller
        DispatchQueue.global(qos: .utility).async {
            let cam = CameraExtensionManager.shared.isBundled
            let mic = controller.micDriverStatus()
            let hasInstaller = controller.hasBundledMicInstaller
            DispatchQueue.main.async {
                cameraBundled = cam
                micStatus = mic
                installerAvailable = hasInstaller
            }
        }
    }
}

struct AdvancedTab: View {
    @ObservedObject var model: SettingsModel
    var body: some View {
        Form {
            Section("UDP multitransport") {
                Toggle("Offer UDP multitransport", isOn: model.boolBinding("ENABLE_UDP_MULTITRANSPORT"))
                Toggle("Move video onto UDP (experimental, clean link only)", isOn: model.boolBinding("UDP_MIGRATE_EGFX"))
                    .disabled(!model.bool("ENABLE_UDP_MULTITRANSPORT")
                        || (!model.bool("UDP_MIGRATE_EGFX") && model.bool("ENABLE_LOSSY_AUDIO")))
                Text("Moving video onto the reliable UDP tunnel helps on a clean, low-latency link. "
                    + "Under packet loss the picture can stall for a few seconds until it moves back "
                    + "to TCP. Auto-enables H.264. Turn off loss-resilient UDP audio to use this mode.")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("Connection quality") {
                Toggle("Report latency and bandwidth to the client", isOn: model.boolBinding("NETWORK_AUTODETECT"))
                Text("Sends a short bandwidth test at sign-in and reports latency during the session. Supported clients show the results in their connection information.")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("Diagnostics") {
                Toggle("Live statistics endpoint", isOn: model.boolBinding("STATS_ENDPOINT"))
                Text("Lets the Status and Performance tabs read live video bitrate, link RTT and frame-rate "
                    + "over a private owner-only Unix socket (stats.sock), read-only with no disk writes. "
                    + "Takes effect after Apply.")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("Extra flags") {
                TextField("Extra flags", text: model.stringBinding("EXTRA_FLAGS"), prompt: Text("e.g. --stretch"))
                Text("For options not covered by these controls. Use the Video tab to adjust frame rate and bitrate.")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section {
                Button("Edit config.env directly…") { model.controller.editConfig() }
                Button("Open Logs") { model.controller.openLogs() }
            }
        }
        .formStyle(.grouped)
    }
}

struct PermissionsTab: View {
    @ObservedObject var model: SettingsModel
    @State private var result: PermissionCheckResult?
    @State private var needsRestartToApply = false
    @State private var serverApp: URL?
    @State private var checking = false

    var body: some View {
        Form {
            Text("macrdp needs these grants (owned by S MacRDP.app, not this controller). "
                + "Refresh probes S MacRDP.app live without showing a system prompt.")
                .font(.caption).foregroundColor(.secondary)
            if let server = serverApp {
                Section("Server to authorize") {
                    Text(server.path).textSelection(.enabled)
                        .font(.caption).foregroundColor(.secondary)
                    Button("Show S MacRDP.app in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([server])
                    }
                    Text("If more than one macrdp app is installed, add this exact app in System Settings.")
                        .font(.caption).foregroundColor(.secondary)
                }
            }
            if needsRestartToApply {
                Section("Restart required") {
                    Label(
                        "Screen Recording is now granted, but macOS requires restarting the running server before it can capture the screen.",
                        systemImage: "arrow.triangle.2.circlepath.circle.fill"
                    )
                    .font(.callout)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    Button("Restart Server to Apply") {
                        model.beginServerAction(.restart)
                    }
                    .disabled(model.serverBusy || !model.serverStatusKnown)
                }
            }
            Section("Screen Recording") {
                permRow(granted: result?.screenRecording) { model.controller.openScreenRecording() }
            }
            Section("Accessibility") {
                permRow(granted: result?.accessibility) { model.controller.openAccessibility() }
                Text("If Windows can see the Mac but cannot control it, grant Accessibility to S MacRDP.app above.")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section {
                HStack(spacing: 10) {
                    Button("Refresh status") { refresh() }
                        .disabled(checking)
                    if checking {
                        ProgressView().controlSize(.small)
                        Text("Checking S MacRDP.app…")
                            .font(.caption).foregroundColor(.secondary)
                    } else if let result {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Last checked: \(result.checkedAt.formatted(date: .omitted, time: .standard))")
                                .font(.caption).foregroundColor(.secondary)
                            Text(result.source.label)
                                .font(.caption2).foregroundColor(.secondary)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: refresh)
        .onChange(of: model.serverRunning) { _ in refresh() }
        .onChange(of: model.serverBusy) { busy in
            if !busy { refresh() }
        }
    }

    private func refresh() {
        guard !checking else { return }
        checking = true
        let controller = model.controller
        DispatchQueue.global(qos: .userInitiated).async {
            let st = controller.agentState()
            let live = controller.probePermissions(runningPID: st.pid)
            let logStatus = PermissionProbeParser.parseFromLog(controller.permissionLogLines(), pid: st.pid)
            let running = st.pid != nil
            let app = controller.locateServerApp()
            let restartNeeded = PermissionProbeParser.needsRestartToApply(
                live: live,
                runningServerLog: logStatus,
                serverRunning: running
            )
            DispatchQueue.main.async {
                result = live
                needsRestartToApply = restartNeeded
                serverApp = app
                checking = false
            }
        }
    }

    @ViewBuilder private func permRow(granted: Bool?, open: @escaping () -> Void) -> some View {
        HStack {
            switch granted {
            case .some(true):
                Label("Granted", systemImage: "checkmark.circle.fill").foregroundColor(.green)
            case .some(false):
                Label("Not granted", systemImage: "xmark.circle.fill").foregroundColor(.red)
            case .none:
                Label("Unknown — open to grant", systemImage: "questionmark.circle").foregroundColor(.secondary)
            }
            Spacer()
            Button("Open System Settings…", action: open)
        }
    }
}

// MARK: - Status (live, read-only)

/// Process-level stats sampled from `ps` (no server change needed).

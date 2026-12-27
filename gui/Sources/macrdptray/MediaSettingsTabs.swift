import AppKit
import ControllerCore
import SwiftUI

struct VideoTab: View {
    @ObservedObject var model: SettingsModel
    @State private var showAdvanced = false

    private var usesVideoEncoder: Bool { model.videoCodecPreference != .bitmap }

    private var activeCodecProfiles: [PerformanceProfile] {
        PerformanceProfile.profiles(for: model.videoCodecPreference)
    }

    private var selectedCodecProfile: PerformanceProfile? {
        model.selectedProfile.flatMap { activeCodecProfiles.contains($0) ? $0 : nil }
    }

    private var codecCaption: String {
        switch model.videoCodecPreference {
        case .h264:
            return "Standard H.264 video — works with every RDP client (mstsc, Windows App, FreeRDP). Each codec remembers its own profile and bitrate."
        case .hevc:
            return "Uses H.265 (HEVC) with compatible clients such as Windows App and automatically falls back to H.264 for mstsc.exe. Each codec remembers its own profile and bitrate."
        case .bitmap:
            return "Bitmap / RemoteFX rendering for sharp static text and UI at lower frame rates."
        }
    }

    var body: some View {
        Form {
            Section("Video codec") {
                Picker("Video codec", selection: Binding(
                    get: { model.videoCodecPreference },
                    set: { model.setVideoCodecPreference($0) })) {
                    ForEach(VideoCodecPreference.allCases, id: \.self) { codec in
                        Text(codec.shortTitle).tag(codec)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Text(codecCaption)
                    .font(.caption).foregroundColor(.secondary)
            }
            switch model.videoCodecPreference {
            case .h264:
                Section("H.264 (AVC)") {
                    Picker("Profile", selection: Binding(
                        get: { selectedCodecProfile },
                        set: { if let profile = $0 { model.applyProfile(profile) } })) {
                        Text("Custom").tag(Optional<PerformanceProfile>.none)
                        ForEach(PerformanceProfile.h264Profiles) { profile in
                            Text(profile.title).tag(Optional(profile))
                        }
                    }
                    if let profile = selectedCodecProfile {
                        Text(profile.detail).font(.caption).foregroundColor(.secondary)
                    }
                    ProfileReview(model: model)
                    Toggle("H.264 Main Profile", isOn: model.boolBinding("H264_MAIN_PROFILE"))
                        .disabled(model.bool("AVC444"))
                    Text(model.bool("AVC444")
                        ? "Unavailable while AVC444 diagnostics is on in Advanced Video."
                        : "Uses CABAC coding for sharper detail and lower latency at the same bitrate. Automatically falls back to Baseline if unsupported.")
                        .font(.caption).foregroundColor(.secondary)
                }
            case .hevc:
                Section("H.265 (HEVC)") {
                    Picker("Profile", selection: Binding(
                        get: { selectedCodecProfile },
                        set: { if let profile = $0 { model.applyProfile(profile) } })) {
                        Text("Custom").tag(Optional<PerformanceProfile>.none)
                        ForEach(PerformanceProfile.hevcProfiles) { profile in
                            Text(profile.title).tag(Optional(profile))
                        }
                    }
                    if let profile = selectedCodecProfile {
                        Text(profile.detail).font(.caption).foregroundColor(.secondary)
                    }
                    ProfileReview(model: model)
                    Toggle("Prioritize HEVC encoding speed", isOn: model.boolBinding("HEVC_HIGH_SPEED"))
                    Text("Can reduce encoding delay at 4K. Fine detail may look softer at the same bitrate.")
                        .font(.caption).foregroundColor(.secondary)
                }
            case .bitmap:
                Section("Bitmap / Legacy") {
                    Picker("Profile", selection: Binding(
                        get: { selectedCodecProfile },
                        set: { if let profile = $0 { model.applyProfile(profile) } })) {
                        Text("Custom").tag(Optional<PerformanceProfile>.none)
                        ForEach(PerformanceProfile.bitmapProfiles) { profile in
                            Text(profile.title).tag(Optional(profile))
                        }
                    }
                    if let profile = selectedCodecProfile {
                        Text(profile.detail).font(.caption).foregroundColor(.secondary)
                    }
                    ProfileReview(model: model)
                }
            }
            Section("Frame rate") {
                TextField("FPS", text: Binding(get: { model.frameRate }, set: { model.setFrameRate($0) }),
                          prompt: Text("Automatic"))
                Text("Automatic uses 60 FPS for H.264 and H.265, or 15 FPS for bitmap video.")
                    .font(.caption).foregroundColor(.secondary)
            }
            if usesVideoEncoder {
                Section("Bitrate") {
                    TextField("Bitrate ceiling (Mbps)", text: Binding(
                        get: { model.bitrateInput },
                        set: { model.setBitrate($0) }), prompt: Text("6"))
                    Toggle("Adaptive bitrate (lower under congestion)", isOn: model.boolBinding("ADAPTIVE_BITRATE"))
                    Text("Enter 1–2147 Mbps or leave empty for 6 Mbps. Adaptive bitrate lowers the target under congestion for H.264 and H.265.")
                        .font(.caption).foregroundColor(.secondary)
                }
            }
            Section("Capture resolution") {
                Picker("Physical screen", selection: Binding(
                    get: { model.captureResolutionChoice },
                    set: { model.setCaptureResolutionChoice($0) })) {
                    Text("Automatic — follow client").tag("auto")
                    Text("Native Retina").tag("hidpi")
                    ForEach(SettingsModel.capturePresets, id: \.self) { size in
                        Text(size.replacingOccurrences(of: "x", with: " × ")).tag(size)
                    }
                    Text("Custom…").tag("custom")
                }
                .disabled(model.bool("VIRTUAL_DISPLAY"))
                if model.captureResolutionChoice == "custom" {
                    TextField("Width × height", text: Binding(
                        get: { model.string("CAPTURE_SIZE") },
                        set: { model.setCustomCaptureSize($0) }), prompt: Text("2560x1600"))
                        .disabled(model.bool("VIRTUAL_DISPLAY"))
                }
                Text(model.bool("VIRTUAL_DISPLAY")
                    ? "Virtual-display resolution is configured in Display. Your physical-screen selection is retained."
                    : "1080p is the tested starting point for typing. Higher resolutions sharpen detail but increase load. Fixed sizes stay fixed when the client window changes.")
                    .font(.caption).foregroundColor(.secondary)
            }
            if usesVideoEncoder {
                Section {
                    DisclosureGroup("Advanced Video", isExpanded: $showAdvanced) {
                        advancedVideoSettings
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var advancedVideoSettings: some View {
        Group {
            Toggle("Pace TCP video when the client falls behind", isOn: Binding(
                get: { model.tcpPacingEnabled }, set: { model.setTCPPacingEnabled($0) }))
            TextField("Unacknowledged frame limit", text: Binding(
                get: { model.tcpPacingLimit }, set: { model.setTCPPacingLimit($0) }), prompt: Text("0"))
            Text("0 turns pacing off. Built-in profiles use 3 for 1080p/1440p and 2 for 4K. When the client falls behind, the server skips some captures before encoding.")
                .font(.caption).foregroundColor(.secondary)
            TextField("Encoder queue depth", text: Binding(
                get: { model.encoderQueueDepth },
                set: { model.setEncoderQueueDepth($0) }), prompt: Text("2"))
            Text("Leave empty for 2. A depth of 2 lets 4K capture submit another frame while the encoder is busy. A depth of 1 keeps the queue shorter.")
                .font(.caption).foregroundColor(.secondary)
            Toggle("Responsive capture", isOn: model.boolBinding("RESPONSIVE_CAPTURE"))
            Text("Gives fresh desktop updates priority over duplicate frames and keeps less video queued. May skip intermediate motion under load. Try with Fast flush off first.")
                .font(.caption).foregroundColor(.secondary)
            Toggle("Fast flush (optional)", isOn: Binding(
                get: { model.fastFlushEnabled },
                set: { model.setFastFlushEnabled($0) }))
            if model.fastFlushEnabled {
                TextField("Interval (ms)", text: Binding(
                    get: { model.fastFlushInterval },
                    set: { model.setFastFlushInterval($0) }), prompt: Text("10"))
                HStack {
                    Text("Try:").foregroundColor(.secondary)
                    ForEach([8, 10, 12, 16], id: \.self) { interval in
                        Button("\(interval) ms") { model.setFastFlushInterval(String(interval)) }
                            .controlSize(.small)
                    }
                }
                Text("8–1000 ms. Lower values send trailing pictures closer together.")
                    .font(.caption).foregroundColor(.secondary)
            }
            Text("Off uses the standard capture cadence. Faster intervals may make typing feel more responsive and can show transient image artifacts.")
                .font(.caption).foregroundColor(.secondary)
            Toggle("NV12 capture for AVC420 and HEVC", isOn: model.boolBinding("CAPTURE_NV12"))
                .disabled(model.bool("AVC444"))
            Text(model.bool("AVC444")
                ? "NV12 requires AVC420 or HEVC with AVC444 disabled. Your preference is retained."
                : "Can reduce capture CPU use at high resolutions. Off uses the standard BGRA capture path.")
                .font(.caption).foregroundColor(.secondary)
            if model.videoCodecPreference == .hevc {
                Toggle("H.264 fallback: Main Profile", isOn: model.boolBinding("H264_MAIN_PROFILE"))
                    .disabled(model.bool("AVC444"))
                Text(model.bool("AVC444")
                    ? "Unavailable while AVC444 diagnostics is on."
                    : "Used when a client falls back from H.265 to H.264 (such as mstsc.exe).")
                    .font(.caption).foregroundColor(.secondary)
            }
            Toggle("AVC444 diagnostics (Experimental)", isOn: model.boolBinding("AVC444"))
            Text("Experimental 4:4:4 chroma for H.264 clients (unused when H.265 is negotiated). Verify rendering with your RDP client; leave off for normal use.")
                .font(.caption).foregroundColor(.secondary)
        }
    }
}

struct AudioTab: View {
    @ObservedObject var model: SettingsModel
    var body: some View {
        Form {
            Section {
                Toggle("AAC audio", isOn: model.boolBinding("ENABLE_AAC"))
                Text("Compresses forwarded audio as AAC-LC (~11× less bandwidth than PCM). Clients "
                    + "without AAC fall back to PCM. Adds ~40–50 ms latency, so it's off by default.")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("Audio transport") {
                let lossy = model.bool("ENABLE_LOSSY_AUDIO")
                Toggle("Loss-resilient UDP audio", isOn: model.boolBinding("ENABLE_LOSSY_AUDIO"))
                    .disabled(!lossy && (!model.bool("ENABLE_AAC") || !model.bool("ENABLE_H264")
                        || model.bool("UDP_MIGRATE_EGFX")))
                Text("Requires AAC and H.264. Offers UDP automatically and uses TCP if the client or link can't use it. Keep Move video onto UDP off when using UDP audio.")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("Audio capture") {
                Toggle("Prefer Core Audio Tap", isOn: model.boolBinding("AUDIO_CORE_TAP"))
                Text("Uses Core Audio for system sound when available. macrdp can fall back to ScreenCaptureKit.")
                    .font(.caption).foregroundColor(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

struct DisplayTab: View {
    @ObservedObject var model: SettingsModel
    var body: some View {
        Form {
            Section("Virtual display") {
                Toggle("Headless virtual display", isOn: model.boolBinding("VIRTUAL_DISPLAY"))
                Text("Serves a headless display at the resolution below instead of mirroring the "
                    + "physical panel — the local Mac screen stays free.")
                    .font(.caption).foregroundColor(.secondary)
                Picker("Resolution", selection: Binding(
                    get: { model.resolution }, set: { model.setResolution($0) })) {
                    ForEach(AppController.resolutions, id: \.2) { w, h, label in
                        Text(label).tag("\(w)x\(h)")
                    }
                }
                .disabled(!model.bool("VIRTUAL_DISPLAY"))
                Toggle("Keep the selected resolution", isOn: Binding(
                    get: { model.fixedVirtualResolution },
                    set: { model.setFixedVirtualResolution($0) }))
                    .disabled(!model.bool("VIRTUAL_DISPLAY"))
                Text("Turn this off to let the client request a different resolution.")
                    .font(.caption).foregroundColor(.secondary)
                Picker("Scaling", selection: Binding(
                    get: { model.virtualDisplayScaling }, set: { model.setVirtualDisplayScaling($0) })) {
                    ForEach(VirtualDisplayScaling.allCases, id: \.self) { scaling in
                        Text(scaling.title).tag(scaling)
                    }
                }
                .disabled(!model.bool("VIRTUAL_DISPLAY"))
                Text("Retina uses twice the pixels per UI point. Automatic uses the scale requested by the client. For a 1920 × 1080 workspace at 2×, choose 3840 × 2160.")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("Primary screen (while connected)") {
                Picker("Physical panel", selection: Binding(
                    get: { model.primaryMode }, set: { model.setPrimaryMode($0) })) {
                    Text("Keep local screen on — Mac as primary").tag("none")
                    Text("Keep local screen on — RDP as primary (Mac as extended display)").tag("primary")
                    Text("Blank local screen — move apps & menu bar to RDP").tag("detach")
                    Text("Blank local screen — keep Mac as primary (lockable)").tag("shield")
                    if model.primaryMode == "capture" {
                        Text("Blank — legacy gamma capture (unsupported on macOS 27)").tag("capture")
                    }
                }
                .pickerStyle(.radioGroup)
                if model.primaryMode == "primary" {
                    Text("Promotes the RDP virtual display to primary (menu bar + Dock) while connected and keeps your Mac screen visible as a secondary extended display. Restores your Mac as primary when you disconnect.")
                        .font(.caption).foregroundColor(.secondary)
                } else if model.primaryMode == "shield" {
                    Text("Covers the Mac screen with a black window while keeping the Mac as primary so the Lock Screen stays visible locally. Trade-off: the menu bar and Dock remain on the blanked Mac screen.")
                        .font(.caption).foregroundColor(.secondary)
                } else if model.primaryMode == "capture" {
                    Text("Legacy gamma capture no longer blanks built-in displays on macOS 27, cannot lock the Mac, and can disable Mission Control / Space shortcuts. Switch to “Blank local screen — move apps & menu bar to RDP” or “Keep local screen on — RDP as primary”.")
                        .font(.caption).foregroundColor(.orange)
                } else {
                    Text("Primary/blank modes auto-enable the virtual display. “Blank local screen — move apps & menu bar to RDP” covers the local screen and moves windows back when you disconnect.")
                        .font(.caption).foregroundColor(.secondary)
                }
            }
            Section("Lock while away (experimental)") {
                let headless = model.isBlankPrimaryMode
                Toggle("Lock the Mac when the last client disconnects",
                       isOn: model.boolBinding("LOCK_ON_DISCONNECT"))
                    .disabled(!headless)
                Toggle("Unlock it automatically when a client reconnects",
                       isOn: model.boolBinding("AUTO_UNLOCK"))
                    .disabled(!headless)
                if !headless {
                    Text("Needs one of the Blank modes above.")
                        .font(.caption).foregroundColor(.secondary)
                } else if model.bool("LOCK_ON_DISCONNECT") && !model.bool("AUTO_UNLOCK") {
                    Text("Without automatic unlock you'll need to be at the Mac to unlock it — "
                        + "a remote-only Mac would be unreachable once it locks.")
                        .font(.caption).foregroundColor(.orange)
                }
                Text("Locking starts the screen saver about 25 s after you leave; it's only a real lock "
                    + "if “Require password after screen saver begins” is set to Immediately "
                    + "(Lock Screen settings). Automatic unlock types your account password into the "
                    + "lock screen — while it's unlocked, anyone at the Mac has your desktop.")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("Quick setup") {
                Button("Set Up Headless Remote Desktop") { model.applyRemoteDesktopPreset() }
                Text("Stages a headless virtual display + detach the physical panel + H.264/H.265 + the "
                    + "app-switcher HUD. Review settings, then click Apply.")
                    .font(.caption).foregroundColor(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}


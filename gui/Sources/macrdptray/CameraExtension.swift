import AppKit
import Foundation
import SystemExtensions
import os.log

// Camera-redirection Phase 3 — activate / deactivate the "macrdp Camera"
// CoreMediaIO **system extension** from the menu-bar controller.
//
// `OSSystemExtensionRequest` requires that THIS controller app (a) embeds the
// extension bundle at `Contents/Library/SystemExtensions/macrdp-camera.systemextension`
// and (b) carries the `com.apple.developer.system-extension.install` entitlement
// (self-serviceable in the Apple Developer portal; written into the controller's
// provisioning profile). The user approves the install once in System Settings →
// Privacy & Security ("System software from … was blocked … Allow"). Once active,
// macrdp.app (the Rust server) feeds the extension's sink stream with the decoded
// redirected webcam — a separate CMIO client, so it needs neither the extension
// nor this entitlement. See ~/.claude/plans/camera-redirection-phase3.md.
//
// The extension activates/deactivates independently of the launchd server: it
// stays installed across server restarts and auto-uninstalls when this controller
// app is deleted.

private let camLog = OSLog(
    subsystem: Bundle.main.bundleIdentifier ?? "io.github.surakth.macrdp.controller",
    category: "camera-ext")

final class CameraExtensionManager: NSObject, OSSystemExtensionRequestDelegate {
    static let shared = CameraExtensionManager()

    /// MUST match the embedded extension bundle's `CFBundleIdentifier`
    /// (packaging/make-camera-extension.sh + camera-Info.plist). The extension id is
    /// a **child of this controller app's id** — macOS enforces that an embedded
    /// system extension is prefixed by the host app's id — so it's simply
    /// `<controller-id>.camera`, correct for any BUNDLE_PREFIX.
    var extensionIdentifier: String {
        if let bid = Bundle.main.bundleIdentifier {
            return bid + ".camera"
        }
        return "io.github.surakth.macrdp.controller.camera"
    }

    static func extensionBundleURL(in appBundleURL: URL, identifier: String) -> URL {
        appBundleURL
            .appendingPathComponent("Contents/Library/SystemExtensions", isDirectory: true)
            .appendingPathComponent("\(identifier).systemextension", isDirectory: true)
    }

    var isBundled: Bool {
        let url = Self.extensionBundleURL(in: Bundle.main.bundleURL, identifier: extensionIdentifier)
        return FileManager.default.fileExists(atPath: url.path)
    }

    private var pendingCallbacks: [ObjectIdentifier: (Result<String, Error>) -> Void] = [:]

    func activate(_ completion: @escaping (Result<String, Error>) -> Void) {
        os_log(.info, log: camLog, "requesting activation of %{public}@", extensionIdentifier)
        let req = OSSystemExtensionRequest.activationRequest(
            forExtensionWithIdentifier: extensionIdentifier, queue: .main)
        pendingCallbacks[ObjectIdentifier(req)] = completion
        req.delegate = self
        OSSystemExtensionManager.shared.submitRequest(req)
    }

    func deactivate(_ completion: @escaping (Result<String, Error>) -> Void) {
        os_log(.info, log: camLog, "requesting deactivation of %{public}@", extensionIdentifier)
        let req = OSSystemExtensionRequest.deactivationRequest(
            forExtensionWithIdentifier: extensionIdentifier, queue: .main)
        pendingCallbacks[ObjectIdentifier(req)] = completion
        req.delegate = self
        OSSystemExtensionManager.shared.submitRequest(req)
    }

    // MARK: OSSystemExtensionRequestDelegate

    func request(
        _ request: OSSystemExtensionRequest,
        actionForReplacingExtension existing: OSSystemExtensionProperties,
        withExtension ext: OSSystemExtensionProperties
    ) -> OSSystemExtensionRequest.ReplacementAction {
        os_log(
            .info, log: camLog, "replacing extension %{public}@ -> %{public}@",
            existing.bundleShortVersion, ext.bundleShortVersion)
        // Always take the copy bundled in this app (covers upgrades + reinstalls).
        return .replace
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        os_log(.info, log: camLog, "activation needs user approval")
        let key = ObjectIdentifier(request)
        let cb = pendingCallbacks.removeValue(forKey: key)
        cb?(.success("needs-approval"))
    }

    func request(
        _ request: OSSystemExtensionRequest,
        didFinishWithResult result: OSSystemExtensionRequest.Result
    ) {
        os_log(.info, log: camLog, "request finished: %{public}d", result.rawValue)
        let key = ObjectIdentifier(request)
        let cb = pendingCallbacks.removeValue(forKey: key)
        cb?(.success(result == .willCompleteAfterReboot ? "reboot-required" : "completed"))
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        os_log(.error, log: camLog, "request failed: %{public}@", error.localizedDescription)
        let key = ObjectIdentifier(request)
        let cb = pendingCallbacks.removeValue(forKey: key)
        cb?(.failure(error))
    }
}

private enum CameraExtensionAction {
    case activate
    case deactivate
}

// The menu action lives on AppController (Swift lets a class be extended across
// files in the same module) so main.swift only needs the one menu-item line.
extension AppController {
    @objc func enableCameraRedirection() {
        guard CameraExtensionManager.shared.isBundled else {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "Camera extension isn’t included in this build"
            alert.informativeText =
                "macOS requires a Developer ID signed and notarized build with the "
                + "com.apple.developer.system-extension.install entitlement to activate the "
                + "CoreMediaIO camera extension. Community CI builds are ad-hoc signed and do not "
                + "bundle it. See docs/camera-extension-setup.md to build with your own Apple "
                + "Developer ID."
            alert.addButton(withTitle: "OK")
            NSApp.activate(ignoringOtherApps: true)
            _ = alert.runModal()
            return
        }
        CameraExtensionManager.shared.activate { [weak self] result in
            AppController.runOnMainRunLoop { [weak self] in
                self?.presentCameraResult(result, action: .activate)
            }
        }
    }

    @objc func disableCameraRedirection() {
        CameraExtensionManager.shared.deactivate { [weak self] result in
            AppController.runOnMainRunLoop { [weak self] in
                self?.presentCameraResult(result, action: .deactivate)
            }
        }
    }

    private func presentCameraResult(_ result: Result<String, Error>, action: CameraExtensionAction) {
        let alert = NSAlert()
        switch result {
        case .success("needs-approval"):
            alert.messageText = "Approve “macrdp Camera”"
            alert.informativeText =
                "macOS blocked the camera extension pending your approval. Open System "
                + "Settings → Privacy & Security, scroll to the message about system software "
                + "from your developer identity, and click Allow. Then reconnect a client with a "
                + "redirected webcam."
            alert.addButton(withTitle: "Open Privacy & Security")
            alert.addButton(withTitle: "Later")
            if alert.runModal() == .alertFirstButtonReturn {
                if let url = URL(
                    string: "x-apple.systempreferences:com.apple.preference.security?Privacy")
                {
                    NSWorkspace.shared.open(url)
                }
            }
        case .success("reboot-required"):
            alert.messageText = "Restart to finish"
            alert.informativeText = action == .activate
                ? "The macrdp Camera extension will finish installing after you restart the Mac."
                : "The macrdp Camera extension will finish uninstalling after you restart the Mac."
            alert.runModal()
        case .success:
            if action == .activate {
                alert.messageText = "macrdp Camera enabled"
                alert.informativeText =
                    "“macrdp Camera” is now available in Photo Booth / Zoom / FaceTime. It shows a "
                    + "test pattern until a client redirects a webcam."
            } else {
                alert.messageText = "macrdp Camera disabled"
                alert.informativeText =
                    "“macrdp Camera” has been deactivated and will no longer appear as a virtual camera."
            }
            alert.runModal()
        case .failure(let error):
            alert.alertStyle = .warning
            alert.messageText = action == .activate
                ? "Couldn’t enable macrdp Camera"
                : "Couldn’t disable macrdp Camera"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }
}

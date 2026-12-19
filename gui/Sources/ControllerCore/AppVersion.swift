import Foundation

public struct AppVersionInfo: Equatable, Sendable {
    public let shortVersion: String
    public let displayVersion: String
    public let gitCommit: String?

    public init(shortVersion: String, displayVersion: String, gitCommit: String? = nil) {
        self.shortVersion = shortVersion
        self.displayVersion = displayVersion
        self.gitCommit = gitCommit
    }

    public var formatted: String {
        if displayVersion == "?" { return "?" }
        return displayVersion.hasPrefix("v") ? displayVersion : "v\(displayVersion)"
    }

    public static let unknown = AppVersionInfo(shortVersion: "?", displayVersion: "?", gitCommit: nil)

    public static func fromInfoDictionary(_ info: [String: Any]?) -> AppVersionInfo? {
        guard let info else { return nil }
        let trimmed = { (key: String) -> String? in
            guard let raw = info[key] as? String else { return nil }
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }

        let shortStr = trimmed("CFBundleShortVersionString")
        let displayStr = trimmed("MacRDPDisplayVersion")
        let commitStr = trimmed("MacRDPGitCommit")

        guard let resolvedDisplay = displayStr ?? shortStr else { return nil }
        let resolvedShort = shortStr ?? resolvedDisplay
        return AppVersionInfo(shortVersion: resolvedShort, displayVersion: resolvedDisplay, gitCommit: commitStr)
    }

    public static func fromBundle(at bundleURL: URL) -> AppVersionInfo? {
        let plistURL = bundleURL.appendingPathComponent("Contents/Info.plist")
        guard let info = NSDictionary(contentsOf: plistURL) as? [String: Any] else { return nil }
        return fromInfoDictionary(info)
    }
}

public struct VersionComparison: Equatable, Sendable {
    public let controller: AppVersionInfo
    public let server: AppVersionInfo?

    public init(controller: AppVersionInfo, server: AppVersionInfo?) {
        self.controller = controller
        self.server = server
    }

    public var isMismatch: Bool {
        guard let server else { return false }
        return controller.displayVersion != "?"
            && server.displayVersion != "?"
            && controller.displayVersion != server.displayVersion
    }

    public var statusSummary: String {
        guard let server else {
            return "\(controller.formatted) (S MacRDP.app not found)"
        }
        if isMismatch {
            return "Controller \(controller.formatted) · Server \(server.formatted)"
        }
        return controller.formatted
    }

    public var mismatchWarning: String? {
        guard isMismatch, let server else { return nil }
        return "Version mismatch: Controller is \(controller.formatted) while S MacRDP.app is \(server.formatted). "
            + "Copy both S MacRDP.app and S MacRDP Controller.app from the same release into Applications."
    }

    public var menuMismatchItem: String? {
        guard isMismatch, let server else { return nil }
        return "⚠️ Version mismatch: Server \(server.formatted)"
    }
}

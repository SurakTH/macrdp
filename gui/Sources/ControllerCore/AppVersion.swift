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

    public var windowTitle: String {
        displayVersion == "?" ? "S' MacRDP Controller" : "S' MacRDP Controller — \(formatted)"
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

    private static func normalizedDisplayVersion(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            return String(trimmed.dropFirst())
        }
        return trimmed
    }

    public var isMismatch: Bool {
        guard let server else { return false }
        return controller.displayVersion != "?"
            && server.displayVersion != "?"
            && Self.normalizedDisplayVersion(controller.displayVersion)
                != Self.normalizedDisplayVersion(server.displayVersion)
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

public struct ReleaseVersion: Equatable, Comparable, Sendable {
    public let segments: [Int]
    public let prerelease: String?

    public init?(parsing raw: String) {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        guard !trimmed.isEmpty else { return nil }

        if let plusIndex = trimmed.firstIndex(of: "+") {
            trimmed = String(trimmed[..<plusIndex])
        }
        guard !trimmed.isEmpty else { return nil }

        let coreString: String
        let prerelease: String?
        if let dashIndex = trimmed.firstIndex(of: "-") {
            coreString = String(trimmed[..<dashIndex])
            let suffix = String(trimmed[trimmed.index(after: dashIndex)...])
            prerelease = suffix.isEmpty ? nil : suffix
            if suffix.isEmpty { return nil }
        } else {
            coreString = trimmed
            prerelease = nil
        }

        let parts = coreString.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return nil }

        var parsedSegments: [Int] = []
        parsedSegments.reserveCapacity(parts.count)
        for part in parts {
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }), let value = Int(part) else {
                return nil
            }
            parsedSegments.append(value)
        }

        self.segments = parsedSegments
        self.prerelease = prerelease
    }

    public static func == (lhs: ReleaseVersion, rhs: ReleaseVersion) -> Bool {
        compare(lhs, rhs) == .orderedSame
    }

    public static func < (lhs: ReleaseVersion, rhs: ReleaseVersion) -> Bool {
        compare(lhs, rhs) == .orderedAscending
    }

    private static func compare(_ lhs: ReleaseVersion, _ rhs: ReleaseVersion) -> ComparisonResult {
        let count = max(lhs.segments.count, rhs.segments.count)
        for index in 0..<count {
            let left = index < lhs.segments.count ? lhs.segments[index] : 0
            let right = index < rhs.segments.count ? rhs.segments[index] : 0
            if left < right { return .orderedAscending }
            if left > right { return .orderedDescending }
        }

        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil):
            return .orderedSame
        case (nil, .some):
            return .orderedDescending
        case (.some, nil):
            return .orderedAscending
        case let (.some(left), .some(right)):
            return left.compare(right, options: [.caseInsensitive, .numeric])
        }
    }
}

public struct LatestReleaseInfo: Equatable, Sendable {
    public let tagName: String
    public let version: String
    public let releaseURL: URL

    public static let defaultReleasePageURL = URL(string: "https://github.com/SurakTH/macrdp/releases/latest")!
    public static let latestReleaseAPIURL = URL(string: "https://api.github.com/repos/SurakTH/macrdp/releases/latest")!
    public static let homebrewUpgradeCommand = "brew update && brew upgrade --cask s-macrdp"

    public init(tagName: String, version: String, releaseURL: URL) {
        self.tagName = tagName
        self.version = version
        self.releaseURL = releaseURL
    }

    public static func parseGitHubReleaseJSON(_ data: Data) -> LatestReleaseInfo? {
        struct Payload: Decodable {
            let tag_name: String
            let html_url: String?
            let draft: Bool?
            let prerelease: Bool?
        }

        guard let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            return nil
        }
        guard payload.draft != true, payload.prerelease != true else {
            return nil
        }

        let tag = payload.tag_name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tag.isEmpty else { return nil }

        let version = tag.hasPrefix("v") || tag.hasPrefix("V") ? "v\(tag.dropFirst())" : "v\(tag)"
        let resolvedURL = validatedReleaseURL(payload.html_url) ?? defaultReleasePageURL
        return LatestReleaseInfo(tagName: tag, version: version, releaseURL: resolvedURL)
    }

    private static func validatedReleaseURL(_ raw: String?) -> URL? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: raw),
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "github.com",
              url.user == nil,
              url.password == nil,
              url.port == nil,
              !url.pathComponents.contains(".."),
              !url.pathComponents.contains("."),
              url.standardized.path.lowercased().hasPrefix("/surakth/macrdp/releases/") else {
            return nil
        }
        return url
    }
}

public enum ReleaseUpdateStatus: Equatable, Sendable {
    case upToDate(current: String, latest: LatestReleaseInfo)
    case updateAvailable(current: String, latest: LatestReleaseInfo)
    case aheadOfLatest(current: String, latest: LatestReleaseInfo)
    case serverMissing(current: String, latest: LatestReleaseInfo)
    case unknownCurrent(latest: LatestReleaseInfo)

    public static func evaluate(comparison: VersionComparison, latest: LatestReleaseInfo) -> ReleaseUpdateStatus {
        guard comparison.controller.displayVersion != "?",
              let controllerVersion = ReleaseVersion(parsing: comparison.controller.displayVersion),
              let latestVersion = ReleaseVersion(parsing: latest.tagName) else {
            return .unknownCurrent(latest: latest)
        }

        guard let server = comparison.server else {
            if controllerVersion < latestVersion {
                return .updateAvailable(
                    current: "\(comparison.controller.formatted) (S MacRDP.app not found)",
                    latest: latest
                )
            }
            return .serverMissing(current: comparison.controller.formatted, latest: latest)
        }

        guard let serverVersion = ReleaseVersion(parsing: server.displayVersion) else {
            if controllerVersion < latestVersion {
                return .updateAvailable(current: comparison.controller.formatted, latest: latest)
            }
            return .unknownCurrent(latest: latest)
        }

        let controllerOlder = controllerVersion < latestVersion
        let serverOlder = serverVersion < latestVersion

        if controllerOlder && serverOlder {
            let label = comparison.controller.formatted == server.formatted
                ? comparison.controller.formatted
                : "Controller \(comparison.controller.formatted), S MacRDP.app \(server.formatted)"
            return .updateAvailable(current: label, latest: latest)
        }
        if serverOlder {
            return .updateAvailable(
                current: "S MacRDP.app \(server.formatted) (Controller \(comparison.controller.formatted))",
                latest: latest
            )
        }
        if controllerOlder {
            return .updateAvailable(
                current: "Controller \(comparison.controller.formatted) (S MacRDP.app \(server.formatted))",
                latest: latest
            )
        }
        if controllerVersion > latestVersion || serverVersion > latestVersion {
            let label = controllerVersion == serverVersion
                ? comparison.controller.formatted
                : "Controller \(comparison.controller.formatted), S MacRDP.app \(server.formatted)"
            return .aheadOfLatest(current: label, latest: latest)
        }
        return .upToDate(current: comparison.controller.formatted, latest: latest)
    }
}

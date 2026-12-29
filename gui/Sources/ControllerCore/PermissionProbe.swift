import Foundation

public enum PermissionCheckSource: String, Equatable {
    case liveProbe
    case serverLog
    case unavailable

    public var label: String {
        switch self {
        case .liveProbe: return "Live check of S MacRDP.app"
        case .serverLog: return "From server log (older server build)"
        case .unavailable: return "No permission data yet"
        }
    }
}

public struct PermissionCheckResult: Equatable {
    public let screenRecording: Bool?
    public let accessibility: Bool?
    public let source: PermissionCheckSource
    public let checkedAt: Date

    public init(
        screenRecording: Bool?,
        accessibility: Bool?,
        source: PermissionCheckSource,
        checkedAt: Date = Date()
    ) {
        self.screenRecording = screenRecording
        self.accessibility = accessibility
        self.source = source
        self.checkedAt = checkedAt
    }

    public var needsAttention: Bool {
        screenRecording == false || accessibility == false
    }
}

public enum PermissionProbeParser {
    private struct LivePayload: Decodable {
        let screenRecording: Bool
        let accessibility: Bool

        enum CodingKeys: String, CodingKey {
            case screenRecording = "screen_recording"
            case accessibility
        }
    }

    /// Decode JSON emitted by `macrdp --check-permissions`.
    public static func decodeLiveJSON(
        _ data: Data,
        checkedAt: Date = Date()
    ) -> PermissionCheckResult? {
        guard let payload = try? JSONDecoder().decode(LivePayload.self, from: data) else {
            return nil
        }
        return PermissionCheckResult(
            screenRecording: payload.screenRecording,
            accessibility: payload.accessibility,
            source: .liveProbe,
            checkedAt: checkedAt
        )
    }

    /// Parse the latest TCC status lines logged by the server at startup.
    /// Later lines win so the most recent startup status is returned.
    /// When `pid` is provided and the log contains `permission_process=<pid>`
    /// tags (emitted by current server builds), only lines for that PID are
    /// considered so a restarted server never inherits an older PID's denial.
    /// Older untagged server logs fall back to scanning all lines.
    public static func parseFromLog(
        _ lines: [String],
        pid: Int? = nil,
        checkedAt: Date = Date()
    ) -> PermissionCheckResult {
        let hasTaggedLines = lines.contains { $0.contains("permission_process=") }
        let relevantLines: [String]
        if let pid, pid > 0, hasTaggedLines {
            let token = "permission_process=\(pid)"
            relevantLines = lines.filter { line in
                line.split(whereSeparator: \.isWhitespace).contains { $0 == token }
            }
        } else {
            relevantLines = lines
        }

        var screen: Bool?
        var ax: Bool?
        for line in relevantLines {
            if line.contains("Screen Recording permission already granted") {
                screen = true
            } else if line.contains("Screen Recording permission NOT granted") {
                screen = false
            }
            if line.contains("Accessibility permission already granted") {
                ax = true
            } else if line.contains("Accessibility permission NOT granted") {
                ax = false
            }
        }
        let source: PermissionCheckSource = (screen != nil || ax != nil) ? .serverLog : .unavailable
        return PermissionCheckResult(
            screenRecording: screen,
            accessibility: ax,
            source: source,
            checkedAt: checkedAt
        )
    }

    /// macOS caches Screen Recording denial per process, so if the live probe
    /// now sees Screen Recording granted while the currently running server's
    /// startup log reported it denied, restarting the server is required.
    public static func needsRestartToApply(
        live: PermissionCheckResult,
        runningServerLog: PermissionCheckResult,
        serverRunning: Bool
    ) -> Bool {
        guard serverRunning, live.source == .liveProbe else { return false }
        return live.screenRecording == true && runningServerLog.screenRecording == false
    }
}

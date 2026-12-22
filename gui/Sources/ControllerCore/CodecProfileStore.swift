import Foundation

/// Persists per-codec video profile snapshots (`h264`, `hevc`, `bitmap`) alongside
/// `config.env` so switching between H.264 and H.265 in the Controller restores
/// each codec's own profile, bitrate, resolution, and tuning independently without
/// writing non-server keys into `config.env`.
public struct CodecProfileStore {
    public let url: URL

    public init(url: URL) { self.url = url }

    /// Keys remembered per video codec. Network exposure, virtual display layout,
    /// and keyboard shortcuts are deliberately excluded.
    public static let codecScopedKeys: Set<String> = [
        "HIDPI", "CAPTURE_SIZE", "FPS", "BITRATE", "ADAPTIVE_BITRATE",
        "AVC444", "HEVC_HIGH_SPEED", "H264_MAIN_PROFILE",
        "KEYFRAME_INTERVAL", "KEYFRAME_ON_CHANGE", "KEYFRAME_CHANGE_PCT", "KEYFRAME_CLICK_PCT",
        "H264_FRAMES_IN_FLIGHT", "FLUSH_FRAMES", "FLUSH_INTERVAL_MS", "RESPONSIVE_CAPTURE",
        "TCP_VIDEO_BACKPRESSURE", "H264_MAX_UNACKED_FRAMES", "CAPTURE_NV12",
        "ENABLE_AAC", "AUDIO_CORE_TAP", "ENABLE_UDP_MULTITRANSPORT", "UDP_MIGRATE_EGFX",
        "ENABLE_LOSSY_AUDIO", "UNMINIMIZE", "BLANK_RECOVERY", "STATS_ENDPOINT",
    ]

    public static func extract(from config: [String: String]) -> [String: String] {
        config.filter { codecScopedKeys.contains($0.key) }
    }

    private struct Document: Codable {
        var version: Int = 1
        var profiles: [String: [String: String]]
    }

    public func load() throws -> [String: [String: String]] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        let data = try Data(contentsOf: url)
        guard data.count <= 262_144 else { throw failure("Codec profile cache is too large.") }
        let document = try JSONDecoder().decode(Document.self, from: data)
        guard document.version == 1 else { throw failure("Unsupported codec profile cache version.") }
        var filtered: [String: [String: String]] = [:]
        for (codec, values) in document.profiles {
            filtered[codec] = Self.extract(from: values)
        }
        return filtered
    }

    public func save(_ profiles: [String: [String: String]]) throws {
        var sanitized: [String: [String: String]] = [:]
        for (codec, values) in profiles {
            let clean = Self.extract(from: values).filter {
                $0.value.count <= 256 && $0.value.rangeOfCharacter(from: .newlines) == nil
            }
            if !clean.isEmpty {
                sanitized[codec] = clean
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(Document(profiles: sanitized))
        guard data.count <= 262_144 else { throw failure("Codec profile cache is too large.") }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try data.write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func failure(_ message: String) -> NSError {
        NSError(domain: "macrdp.codecProfiles", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

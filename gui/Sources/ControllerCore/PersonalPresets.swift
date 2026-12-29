import Foundation

public struct PersonalPreset: Codable, Identifiable, Equatable {
    public let id: UUID
    public var name: String
    public var settings: [String: String]

    public init(id: UUID = UUID(), name: String, settings: [String: String]) {
        self.id = id
        self.name = name
        self.settings = settings.filter { Self.allowedKeys.contains($0.key) }
    }

    // Explicit allowlist: presets never carry accounts, network access, paths,
    // EXTRA_FLAGS or physical-display takeover settings.
    public static let allowedKeys: Set<String> = [
        "ENABLE_H264", "HIDPI", "CAPTURE_SIZE", "FPS", "BITRATE", "ADAPTIVE_BITRATE",
        "AVC444", "PREFER_HEVC", "HEVC_HIGH_SPEED", "H264_MAIN_PROFILE", "KEYFRAME_INTERVAL", "KEYFRAME_ON_CHANGE", "KEYFRAME_CHANGE_PCT",
        "KEYFRAME_CLICK_PCT", "H264_FRAMES_IN_FLIGHT", "FLUSH_FRAMES", "FLUSH_INTERVAL_MS", "RESPONSIVE_CAPTURE",
        "TCP_VIDEO_BACKPRESSURE", "H264_MAX_UNACKED_FRAMES", "CAPTURE_NV12",
        "ENABLE_AAC", "AUDIO_CORE_TAP", "MAP_CTRL_TO_CMD", "ALT_TAB_SWITCH", "ENABLE_UDP_MULTITRANSPORT",
        "UDP_MIGRATE_EGFX", "UNMINIMIZE", "BLANK_RECOVERY", "STATS_ENDPOINT",
        "ENABLE_LOSSY_AUDIO", "REVERSE_SCROLL", "ALT_Q_QUIT", "ALT_BACKTICK_SWITCH", "ALT_SPACE_SPOTLIGHT",
    ]
}

public struct PresetImportMergeResult: Equatable {
    public let merged: [PersonalPreset]
    public let importedIDs: [UUID]
    public let renamedCount: Int

    public init(merged: [PersonalPreset], importedIDs: [UUID], renamedCount: Int) {
        self.merged = merged
        self.importedIDs = importedIDs
        self.renamedCount = renamedCount
    }
}

public struct PersonalPresetStore {
    public let url: URL
    public init(url: URL) { self.url = url }
    private struct Document: Codable { var version: Int = 1; var presets: [PersonalPreset] }

    public func load() throws -> [PersonalPreset] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data = try ConfigurationFile.readBoundedData(
            from: url,
            maxBytes: 1_048_576,
            domain: "macrdp.presets",
            tooLargeMessage: "Preset file is too large."
        )
        return try Self.decodeDocument(data, requireNonEmpty: false)
    }

    public func save(_ presets: [PersonalPreset]) throws {
        let data = try Self.encodeDocument(presets)
        try ConfigurationFile.writePrivateAtomically(data, to: url)
    }

    /// Encode one or more presets into the shareable v1 JSON format.
    public static func encode(_ presets: [PersonalPreset]) throws -> Data {
        guard !presets.isEmpty else {
            throw failure("Choose at least one preset to export.")
        }
        return try encodeDocument(presets)
    }

    /// Decode a preset export/backup JSON payload, enforcing size, schema,
    /// allowlist, and field constraints.
    public static func decode(_ data: Data) throws -> [PersonalPreset] {
        guard data.count <= 1_048_576 else {
            throw failure("Preset file is too large.")
        }
        return try decodeDocument(data, requireNonEmpty: true)
    }

    /// Read and validate an importable preset JSON file from disk.
    public static func readExportFile(at url: URL) throws -> [PersonalPreset] {
        let data = try ConfigurationFile.readBoundedData(
            from: url,
            maxBytes: 1_048_576,
            domain: "macrdp.presets",
            tooLargeMessage: "Preset file is too large."
        )
        return try decode(data)
    }

    /// Merge imported presets into existing presets without overwriting any
    /// existing entry. Name collisions (case-insensitive) are resolved by
    /// appending `" (Imported)"` / `" (Imported 2)"`, etc., keeping every name
    /// within the 80-character limit.
    public static func merging(
        imported: [PersonalPreset],
        into existing: [PersonalPreset]
    ) throws -> PresetImportMergeResult {
        guard !imported.isEmpty else {
            throw failure("The selected file does not contain any presets.")
        }
        guard existing.count + imported.count <= 100 else {
            throw failure("Importing \(imported.count) preset(s) would exceed the 100-preset limit.")
        }
        var usedNames = Set(
            existing.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        )
        var merged = existing
        var importedIDs: [UUID] = []
        var renamedCount = 0

        for preset in imported {
            let trimmed = preset.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let finalName: String
            if usedNames.insert(trimmed.lowercased()).inserted {
                finalName = trimmed
            } else {
                finalName = uniqueImportedName(base: trimmed, usedLowercased: &usedNames)
                renamedCount += 1
            }
            let fresh = PersonalPreset(id: UUID(), name: finalName, settings: preset.settings)
            merged.append(fresh)
            importedIDs.append(fresh.id)
        }
        try validate(merged)
        return PresetImportMergeResult(
            merged: merged,
            importedIDs: importedIDs,
            renamedCount: renamedCount
        )
    }

    private static func uniqueImportedName(base: String, usedLowercased: inout Set<String>) -> String {
        var attempt = 1
        while true {
            let suffix = attempt == 1 ? " (Imported)" : " (Imported \(attempt))"
            let maxBase = max(1, 80 - suffix.count)
            let prefix = String(base.prefix(maxBase)).trimmingCharacters(in: .whitespacesAndNewlines)
            let candidate = (prefix.isEmpty ? "Preset" : prefix) + suffix
            if usedLowercased.insert(candidate.lowercased()).inserted {
                return candidate
            }
            attempt += 1
        }
    }

    private static func encodeDocument(_ presets: [PersonalPreset]) throws -> Data {
        try validate(presets)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(Document(presets: presets))
        guard data.count <= 1_048_576 else { throw failure("Preset file is too large.") }
        return data
    }

    private static func decodeDocument(_ data: Data, requireNonEmpty: Bool) throws -> [PersonalPreset] {
        let document = try JSONDecoder().decode(Document.self, from: data)
        guard document.version == 1 else { throw failure("Unsupported preset file version.") }
        let presets = document.presets.map { PersonalPreset(id: $0.id, name: $0.name, settings: $0.settings) }
        if requireNonEmpty && presets.isEmpty {
            throw failure("The selected file does not contain any presets.")
        }
        try validate(presets)
        return presets
    }

    private static let booleanKeys: Set<String> = [
        "ENABLE_H264", "HIDPI", "ADAPTIVE_BITRATE", "AVC444", "PREFER_HEVC",
        "HEVC_HIGH_SPEED", "H264_MAIN_PROFILE", "KEYFRAME_ON_CHANGE",
        "RESPONSIVE_CAPTURE", "TCP_VIDEO_BACKPRESSURE", "CAPTURE_NV12",
        "ENABLE_AAC", "AUDIO_CORE_TAP", "MAP_CTRL_TO_CMD", "ALT_TAB_SWITCH",
        "ENABLE_UDP_MULTITRANSPORT", "UDP_MIGRATE_EGFX", "UNMINIMIZE",
        "BLANK_RECOVERY", "STATS_ENDPOINT", "ENABLE_LOSSY_AUDIO",
        "REVERSE_SCROLL", "ALT_Q_QUIT", "ALT_BACKTICK_SWITCH",
        "ALT_SPACE_SPOTLIGHT",
    ]

    private static func isValidSetting(key: String, value: String) -> Bool {
        guard value.count <= 256,
              value.rangeOfCharacter(from: .controlCharacters) == nil else {
            return false
        }
        if value.isEmpty { return true }
        if booleanKeys.contains(key) {
            return value == "0" || value == "1"
        }
        switch key {
        case "FPS", "H264_FRAMES_IN_FLIGHT":
            return UInt32(value).map({ $0 > 0 }) == true
        case "BITRATE":
            return UInt32(value).map({ (1...2147).contains($0) }) == true
        case "H264_MAX_UNACKED_FRAMES", "FLUSH_FRAMES":
            return UInt32(value) != nil
        case "FLUSH_INTERVAL_MS":
            return UInt64(value).map({ (8...1000).contains($0) }) == true
        case "KEYFRAME_INTERVAL":
            return Double(value).map({ $0.isFinite && $0 > 0 }) == true
        case "KEYFRAME_CHANGE_PCT", "KEYFRAME_CLICK_PCT":
            return UInt32(value).map({ $0 <= 100 }) == true
        case "CAPTURE_SIZE":
            let parts = value.lowercased().split(separator: "x")
            guard parts.count == 2,
                  let w = UInt32(parts[0]), let h = UInt32(parts[1]),
                  (200...8192).contains(w), (200...8192).contains(h),
                  w.isMultiple(of: 2), h.isMultiple(of: 2) else {
                return false
            }
            return true
        default:
            return false
        }
    }

    private static func validate(_ presets: [PersonalPreset]) throws {
        guard presets.count <= 100, Set(presets.map(\.id)).count == presets.count else {
            throw failure("Keep at most 100 presets with unique identifiers.")
        }
        var names = Set<String>()
        for preset in presets {
            let name = preset.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name.count <= 80, name.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw failure("Use a preset name from 1 to 80 characters on one line.")
            }
            guard names.insert(name.lowercased()).inserted else { throw failure("A preset with that name already exists.") }
            guard preset.settings.keys.allSatisfy({ PersonalPreset.allowedKeys.contains($0) }),
                  preset.settings.allSatisfy({ isValidSetting(key: $0.key, value: $0.value) }) else {
                throw failure("Preset contains unsupported or invalid settings.")
            }
        }
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "macrdp.presets", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

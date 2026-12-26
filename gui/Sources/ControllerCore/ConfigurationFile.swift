import Darwin
import Foundation

/// Merge only edited settings into the latest file, then replace it atomically.
/// Comments and settings owned by other tools survive a GUI Apply.
public enum ConfigurationFile {
    public static func parse(_ text: String) -> [String: String] {
        var settings: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let (key, rawValue) = assignment(in: String(line)) else { continue }
            var value = rawValue
            if value.count >= 2, let quote = value.first,
               (quote == "\"" || quote == "'"), value.last == quote {
                value = String(value.dropFirst().dropLast())
            }
            settings[key] = value
        }
        return settings
    }

    private static func assignment(in raw: String) -> (key: String, value: String)? {
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { return nil }
        let rawKey = line[..<eq]
        let key = rawKey.hasPrefix("export ") ? rawKey.dropFirst(7) : rawKey
        return (key.trimmingCharacters(in: .whitespaces), line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces))
    }

    /// Write `data` atomically to `url` with `0600` permissions from creation
    /// inside a `0700` parent directory (temp file `O_EXCL|O_NOFOLLOW` +
    /// `fsync` + `rename(2)`), so secrets/config never exist world-readable.
    public static func writePrivateAtomically(_ data: Data, to url: URL) throws {
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: parent,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        // Re-assert 0700 if the directory already existed with looser perms.
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)

        let tmpURL = parent.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: "Could not create temporary file: \(String(cString: strerror(errno)))"]
            )
        }
        var closed = false
        var renamed = false
        defer {
            if !closed { Darwin.close(fd) }
            if !renamed { _ = Darwin.unlink(tmpURL.path) }
        }

        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw NSError(
                        domain: NSPOSIXErrorDomain,
                        code: Int(errno),
                        userInfo: [NSLocalizedDescriptionKey: "Write failed: \(String(cString: strerror(errno)))"]
                    )
                }
                written += n
            }
        }
        _ = Darwin.fsync(fd)
        Darwin.close(fd)
        closed = true

        guard Darwin.rename(tmpURL.path, url.path) == 0 else {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: "Atomic rename failed: \(String(cString: strerror(errno)))"]
            )
        }
        renamed = true
    }

    /// Check file size via `stat` before loading into memory so a huge or
    /// corrupted store file cannot cause an OOM.
    public static func readBoundedData(
        from url: URL,
        maxBytes: Int,
        domain: String,
        tooLargeMessage: String
    ) throws -> Data {
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw NSError(
                domain: domain,
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Refusing to read non-regular file."]
            )
        }
        guard st.st_size >= 0 && Int64(st.st_size) <= Int64(maxBytes) else {
            throw NSError(domain: domain, code: 1, userInfo: [NSLocalizedDescriptionKey: tooLargeMessage])
        }
        let data = try Data(contentsOf: url)
        guard data.count <= maxBytes else {
            throw NSError(domain: domain, code: 1, userInfo: [NSLocalizedDescriptionKey: tooLargeMessage])
        }
        return data
    }

    public static func save(changes: [String: String], to url: URL) throws {
        let text = try String(contentsOf: url, encoding: .utf8)
        let updated = try merging(changes: changes, into: text)
        try writePrivateAtomically(Data(updated.utf8), to: url)
    }

    public static func merging(changes: [String: String], into text: String) throws -> String {
        for (key, value) in changes {
            guard !key.isEmpty, !key.contains("="),
                  key.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
                  value.rangeOfCharacter(from: .newlines) == nil else {
                throw NSError(domain: "macrdp.Configuration", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Invalid setting: \(key). Values must fit on one line."])
            }
        }
        var remaining = changes
        var lines: [String] = []
        for raw in text.components(separatedBy: "\n") {
            if let (key, _) = assignment(in: raw) {
                if let value = changes[key] {
                    // Collapse duplicate edited keys so the last occurrence
                    // cannot silently override the user's selection.
                    if remaining.removeValue(forKey: key) != nil {
                        let prefix = raw.trimmingCharacters(in: .whitespaces).hasPrefix("export ") ? "export " : ""
                        lines.append("\(prefix)\(key)=\(value)")
                    }
                    continue
                }
            }
            lines.append(raw)
        }
        while lines.last == "" { lines.removeLast() }
        for key in remaining.keys.sorted() { lines.append("\(key)=\(remaining[key]!)") }
        return lines.joined(separator: "\n") + "\n"
    }
}

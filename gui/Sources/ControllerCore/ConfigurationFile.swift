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
    /// (temp file `O_EXCL|O_NOFOLLOW` + `fsync` + `rename(2)`), so config never
    /// exists world-readable. Newly created parent directories (and `s-macrdp`
    /// support dirs) are kept `0700`.
    public static func writePrivateAtomically(_ data: Data, to url: URL) throws {
        let parent = url.deletingLastPathComponent()
        let existed = FileManager.default.fileExists(atPath: parent.path)
        try FileManager.default.createDirectory(
            at: parent,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        if !existed || parent.lastPathComponent == "s-macrdp" {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
        }

        let tmpURL = parent.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else {
            let err = errno
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(err),
                userInfo: [NSLocalizedDescriptionKey: "Could not create temporary file: \(String(cString: strerror(err)))"]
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
                    let err = errno
                    if err == EINTR { continue }
                    throw NSError(
                        domain: NSPOSIXErrorDomain,
                        code: Int(err),
                        userInfo: [NSLocalizedDescriptionKey: "Write failed: \(String(cString: strerror(err)))"]
                    )
                }
                written += n
            }
        }
        _ = Darwin.fsync(fd)
        Darwin.close(fd)
        closed = true

        guard Darwin.rename(tmpURL.path, url.path) == 0 else {
            let err = errno
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(err),
                userInfo: [NSLocalizedDescriptionKey: "Atomic rename failed: \(String(cString: strerror(err)))"]
            )
        }
        renamed = true
    }

    /// Open `url` with `O_NOFOLLOW | O_NONBLOCK`, verify regular-file + size
    /// via `fstat(fd)`, and read up to `maxBytes` directly from the open fd
    /// (eliminating TOCTOU symlink swaps and OOM on oversized files).
    public static func readBoundedData(
        from url: URL,
        maxBytes: Int,
        domain: String,
        tooLargeMessage: String
    ) throws -> Data {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            let err = errno
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(err),
                userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(err))]
            )
        }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            let err = errno
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(err),
                userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(err))]
            )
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

        var out = Data()
        if st.st_size > 0 {
            out.reserveCapacity(Int(st.st_size))
        }
        var buf = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.read(fd, base, raw.count)
            }
            if n == 0 { break }
            if n < 0 {
                let err = errno
                if err == EINTR { continue }
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(err),
                    userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(err))]
                )
            }
            if out.count + n > maxBytes {
                throw NSError(domain: domain, code: 1, userInfo: [NSLocalizedDescriptionKey: tooLargeMessage])
            }
            out.append(buf, count: n)
        }
        return out
    }

    public static func save(changes: [String: String], to url: URL) throws {
        let data = try readBoundedData(
            from: url,
            maxBytes: 1_048_576,
            domain: "macrdp.Configuration",
            tooLargeMessage: "config.env is larger than 1 MB and cannot be safely edited."
        )
        guard let text = String(data: data, encoding: .utf8) else {
            throw NSError(
                domain: "macrdp.Configuration",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "config.env is not valid UTF-8."]
            )
        }
        let updated = try merging(changes: changes, into: text)
        try writePrivateAtomically(Data(updated.utf8), to: url)
    }

    public static func merging(changes: [String: String], into text: String) throws -> String {
        for (key, value) in changes {
            guard !key.isEmpty, !key.contains("="),
                  key.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
                  key.rangeOfCharacter(from: .controlCharacters) == nil,
                  value.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw NSError(domain: "macrdp.Configuration", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Invalid setting: \(key). Values must contain printable single-line characters."])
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

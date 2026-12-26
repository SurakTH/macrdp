import Darwin
import Foundation
import Security

/// Store password bytes through Security.framework without granting broad ACL
/// access to `/usr/bin/security`. Trusts the Controller itself and (when
/// installed) the `S MacRDP.app` server binary, which reads the Keychain entry
/// directly in-process via `SecItemCopyMatching`.
public enum PasswordKeychain {
    /// Generic-password Keychain service name shared by Controller and server.
    public static let serviceName = "s-macrdp"

    /// Default locations of the installed server app binary to include in the
    /// Keychain item's ACL when present on disk.
    public static let defaultServerCandidatePaths = [
        "/Applications/S MacRDP.app/Contents/MacOS/macrdp",
        "/Applications/S MacRDP.app",
    ]

    /// Check whether a Keychain password entry exists for `account` without
    /// reading its secret payload (metadata-only lookup: fast, in-process, and
    /// never triggers a Keychain ACL prompt).
    public static func exists(
        account: String,
        copyMatching: (CFDictionary) -> OSStatus = { SecItemCopyMatching($0, nil) }
    ) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        return copyMatching(query as CFDictionary) == errSecSuccess
    }

    public static func save(
        account: String,
        password: String,
        serverAppPath: String? = nil,
        replaceACL: Bool = false,
        add: (CFDictionary) -> OSStatus = { SecItemAdd($0, nil) },
        update: (CFDictionary, CFDictionary) -> OSStatus = { SecItemUpdate($0, $1) }
    ) -> OSStatus {
        var writer: SecTrustedApplication?
        var status = SecTrustedApplicationCreateFromPath(nil, &writer)
        guard status == errSecSuccess, let writer else { return status }

        var trustedApps: [SecTrustedApplication] = [writer]
        let candidates = serverAppPath.map { [$0] } ?? defaultServerCandidatePaths
        for path in candidates where FileManager.default.fileExists(atPath: path) {
            var serverTrusted: SecTrustedApplication?
            if SecTrustedApplicationCreateFromPath(path, &serverTrusted) == errSecSuccess,
               let serverTrusted {
                trustedApps.append(serverTrusted)
                break
            }
        }

        var access: SecAccess?
        status = SecAccessCreate(
            "S' MacRDP account password" as CFString,
            trustedApps as CFArray,
            &access
        )
        guard status == errSecSuccess, let access else { return status }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account
        ]

        // Copy UTF-8 bytes into a private raw buffer wiped via `memset_s` on
        // exit, avoiding Swift `Data` copy-on-write aliasing leaving secrets in
        // unzeroed heap buffers.
        let utf8 = Array(password.utf8)
        let rawCount = utf8.count
        let rawBuf: UnsafeMutableRawBufferPointer? = rawCount > 0
            ? UnsafeMutableRawBufferPointer.allocate(byteCount: rawCount, alignment: 1)
            : nil
        defer {
            if let rawBuf, let base = rawBuf.baseAddress {
                _ = memset_s(base, rawBuf.count, 0, rawBuf.count)
                rawBuf.deallocate()
            }
        }
        let secretData: Data
        if let rawBuf, let base = rawBuf.baseAddress {
            utf8.withUnsafeBytes { src in
                if let srcBase = src.baseAddress {
                    base.copyMemory(from: srcBase, byteCount: rawCount)
                }
            }
            secretData = Data(bytesNoCopy: base, count: rawCount, deallocator: .none)
        } else {
            secretData = Data()
        }

        let changes: [String: Any] = [
            kSecValueData as String: secretData,
            kSecAttrAccess as String: access
        ]
        let attributes = query.merging(changes) { _, value in value }
        status = add(attributes as CFDictionary)
        if status == errSecDuplicateItem {
            // Update in place so a failure cannot delete the working credential.
            // Preserve the existing ACL unless `replaceACL` is explicitly set.
            var updateChanges: [String: Any] = [kSecValueData as String: secretData]
            if replaceACL {
                updateChanges[kSecAttrAccess as String] = access
            }
            status = update(query as CFDictionary, updateChanges as CFDictionary)
        }
        return status
    }
}

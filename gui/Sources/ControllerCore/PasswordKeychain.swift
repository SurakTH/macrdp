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
    public static var defaultServerCandidatePaths: [String] {
        let homeBin = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/S MacRDP.app/Contents/MacOS/macrdp").path
        return [
            "/Applications/S MacRDP.app/Contents/MacOS/macrdp",
            homeBin,
            "/Applications/S MacRDP.app",
        ]
    }

    /// Return the Apple Developer TeamIdentifier of `path` only after verifying
    /// its cryptographic code signature is valid (`SecStaticCodeCheckValidity`).
    /// Returns `nil` for ad-hoc, unsigned, or tampered binaries.
    public static func teamIdentifier(atPath path: String) -> String? {
        let url = URL(fileURLWithPath: path) as CFURL
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url, [], &staticCode) == errSecSuccess,
              let staticCode else {
            return nil
        }
        guard SecStaticCodeCheckValidity(
            staticCode,
            SecCSFlags(rawValue: kSecCSCheckAllArchitectures),
            nil
        ) == errSecSuccess else {
            return nil
        }
        var infoRef: CFDictionary?
        guard SecCodeCopySigningInformation(
            staticCode,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &infoRef
        ) == errSecSuccess,
              let info = infoRef as? [String: Any],
              let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String,
              !teamID.isEmpty else {
            return nil
        }
        return teamID
    }

    /// True when the Mach-O or app bundle at `path` carries a cryptographically
    /// valid Apple Developer TeamIdentifier (survives rebuilds/upgrades without
    /// changing designated requirement). Ad-hoc or tampered binaries return `false`.
    public static func isDeveloperSigned(path: String) -> Bool {
        teamIdentifier(atPath: path) != nil
    }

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
        allowSecurityFallback: Bool? = nil,
        includeSelfInACL: Bool = true,
        add: (CFDictionary) -> OSStatus = { SecItemAdd($0, nil) },
        update: (CFDictionary, CFDictionary) -> OSStatus = { SecItemUpdate($0, $1) },
        delete: (CFDictionary) -> OSStatus = { SecItemDelete($0) }
    ) -> OSStatus {
        var writer: SecTrustedApplication?
        var status = SecTrustedApplicationCreateFromPath(nil, &writer)
        guard status == errSecSuccess, let writer else { return status }

        var trustedApps: [SecTrustedApplication] = includeSelfInACL ? [writer] : []
        let candidates = serverAppPath.map { [$0] } ?? defaultServerCandidatePaths
        var resolvedServerPath: String?
        for path in candidates where FileManager.default.fileExists(atPath: path) {
            var serverTrusted: SecTrustedApplication?
            if SecTrustedApplicationCreateFromPath(path, &serverTrusted) == errSecSuccess,
               let serverTrusted {
                trustedApps.append(serverTrusted)
                resolvedServerPath = path
                break
            }
        }

        // Strict ACL (no /usr/bin/security) whenever the target server carries
        // a Developer ID TeamIdentifier (or caller explicitly disables fallback).
        // For ad-hoc / Homebrew builds whose CDHash changes on every upgrade,
        // keep /usr/bin/security in the ACL so `src/credentials.rs`'s fallback
        // prevents headless LaunchAgent lockouts after `brew upgrade`.
        let includeSecurity = allowSecurityFallback
            ?? !(resolvedServerPath.map(isDeveloperSigned(path:)) ?? false)
        if includeSecurity {
            var securityTool: SecTrustedApplication?
            if SecTrustedApplicationCreateFromPath("/usr/bin/security", &securityTool) == errSecSuccess,
               let securityTool {
                trustedApps.append(securityTool)
            }
        }
        if trustedApps.isEmpty {
            trustedApps.append(writer)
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

        // Copy UTF-8 bytes directly via `withUTF8` into a private raw buffer
        // wiped via `memset_s` on exit (no unzeroed intermediate `[UInt8]`),
        // and bound bridged NSData lifetime inside `autoreleasepool`.
        var mutablePassword = password
        let rawBuf: UnsafeMutableRawBufferPointer? = mutablePassword.withUTF8 { utf8 in
            guard utf8.count > 0, let srcBase = utf8.baseAddress else { return nil }
            let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: utf8.count, alignment: 1)
            if let dstBase = buf.baseAddress {
                dstBase.copyMemory(from: srcBase, byteCount: utf8.count)
            }
            return buf
        }
        defer {
            if let rawBuf, let base = rawBuf.baseAddress {
                _ = memset_s(base, rawBuf.count, 0, rawBuf.count)
                rawBuf.deallocate()
            }
        }

        return autoreleasepool {
            let secretData: Data
            if let rawBuf, let base = rawBuf.baseAddress {
                secretData = Data(bytesNoCopy: base, count: rawBuf.count, deallocator: .none)
            } else {
                secretData = Data()
            }

            let changes: [String: Any] = [
                kSecValueData as String: secretData,
                kSecAttrAccess as String: access
            ]
            let attributes = query.merging(changes) { _, value in value }
            var opStatus = add(attributes as CFDictionary)
            if opStatus == errSecDuplicateItem {
                // Update secret bytes in place first to verify the keychain is unlocked
                // and writable before touching the item's ACL.
                let updateChanges: [String: Any] = [kSecValueData as String: secretData]
                opStatus = update(query as CFDictionary, updateChanges as CFDictionary)
                if opStatus == errSecSuccess && replaceACL {
                    // On macOS file-based Keychains, SecItemUpdate ignores kSecAttrAccess
                    // and SecKeychainItemSetAccess triggers an interactive SecurityAgent
                    // prompt (hanging headless/CI callers). Since the keychain is already
                    // verified writable and we hold the secret + SecAccess in memory,
                    // delete and re-add silently to apply the updated ACL.
                    let delStatus = delete(query as CFDictionary)
                    if delStatus == errSecSuccess || delStatus == errSecItemNotFound {
                        opStatus = add(attributes as CFDictionary)
                        if opStatus != errSecSuccess {
                            // Emergency rollback: restore the credential without kSecAttrAccess
                            // so a transient ACL re-add failure never leaves the item deleted.
                            let rollbackAttributes = query.merging(updateChanges) { _, value in value }
                            _ = add(rollbackAttributes as CFDictionary)
                        }
                    } else {
                        opStatus = delStatus
                    }
                }
            }
            return opStatus
        }
    }
}

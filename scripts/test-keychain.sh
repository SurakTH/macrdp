#!/bin/bash
# Integration test against a disposable keychain; never uses the login keychain.
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TASK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/macrdp-keychain-test.XXXXXX")"
trap 'rm -rf -- "$TASK_DIR"' EXIT
cat > "$TASK_DIR/main.swift" <<'SWIFT'
import Foundation
import Security
SecKeychainSetUserInteractionAllowed(false)
let path = ProcessInfo.processInfo.environment["MACRDP_KEYCHAIN_TEST_DIR"]! + "/test.keychain"
var keychain: SecKeychain?
let secret = "temporary-keychain-test"
let created = secret.withCString { password in
    SecKeychainCreate(path, UInt32(secret.utf8.count), password, false, nil, &keychain)
}
guard created == errSecSuccess, let keychain else {
    fputs("temporary keychain create failed: \(created)\n", stderr); exit(1)
}
defer { SecKeychainDelete(keychain) }
let add: (CFDictionary) -> OSStatus = { attributes in
    var values = attributes as! [String: Any]
    values[kSecUseKeychain as String] = keychain
    return SecItemAdd(values as CFDictionary, nil)
}
let update: (CFDictionary, CFDictionary) -> OSStatus = { query, changes in
    var values = query as! [String: Any]
    values[kSecMatchSearchList as String] = [keychain]
    return SecItemUpdate(values as CFDictionary, changes)
}
let deleteItem: (CFDictionary) -> OSStatus = { query in
    var values = query as! [String: Any]
    values[kSecMatchSearchList as String] = [keychain]
    return SecItemDelete(values as CFDictionary)
}
// 1. Test strict Developer-ID mode (allowSecurityFallback: false): /usr/bin/security must NOT be trusted.
for password in ["initial-test-value", "updated-test-value"] {
    print("testing native write (strict ACL): \(password == "initial-test-value" ? "add" : "update")")
    let status = PasswordKeychain.save(
        account: "macrdp-isolated-test",
        password: password,
        replaceACL: true,
        allowSecurityFallback: false,
        add: add,
        update: update,
        delete: deleteItem
    )
    guard status == errSecSuccess else { fputs("native keychain store failed: \(status)\n", stderr); SecKeychainDelete(keychain); exit(1) }

    // Verify direct Security.framework SecItemCopyMatching read (matches src/credentials.rs)
    let readQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "s-macrdp",
        kSecAttrAccount as String: "macrdp-isolated-test",
        kSecMatchSearchList as String: [keychain],
        kSecReturnData as String: true,
        kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    let readStatus = SecItemCopyMatching(readQuery as CFDictionary, &item)
    guard readStatus == errSecSuccess,
          let data = item as? Data,
          String(data: data, encoding: .utf8) == password else {
        fputs("direct SecItemCopyMatching verification failed: \(readStatus)\n", stderr)
        SecKeychainDelete(keychain)
        exit(1)
    }

    // Verify /usr/bin/security is NOT trusted in strict ACL mode.
    var securityApp: SecTrustedApplication?
    guard SecTrustedApplicationCreateFromPath("/usr/bin/security", &securityApp) == errSecSuccess,
          let securityApp else {
        fputs("failed to create SecTrustedApplication for /usr/bin/security\n", stderr)
        SecKeychainDelete(keychain)
        exit(1)
    }
    var secData: CFData?
    guard SecTrustedApplicationCopyData(securityApp, &secData) == errSecSuccess, let secBytes = secData as Data? else {
        fputs("failed to inspect /usr/bin/security trusted app data\n", stderr)
        SecKeychainDelete(keychain)
        exit(1)
    }
    let refQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "s-macrdp",
        kSecAttrAccount as String: "macrdp-isolated-test",
        kSecMatchSearchList as String: [keychain],
        kSecReturnRef as String: true,
        kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var itemRef: CFTypeRef?
    guard SecItemCopyMatching(refQuery as CFDictionary, &itemRef) == errSecSuccess,
          let kcItem = itemRef else {
        fputs("failed to fetch keychain item ref\n", stderr)
        SecKeychainDelete(keychain)
        exit(1)
    }
    var access: SecAccess?
    guard SecKeychainItemCopyAccess(kcItem as! SecKeychainItem, &access) == errSecSuccess,
          let access else {
        fputs("failed to inspect keychain item ACL\n", stderr)
        SecKeychainDelete(keychain)
        exit(1)
    }
    var aclList: CFArray?
    guard SecAccessCopyACLList(access, &aclList) == errSecSuccess,
          let acls = aclList as? [SecACL] else {
        fputs("failed to copy ACL list\n", stderr)
        SecKeychainDelete(keychain)
        exit(1)
    }
    for acl in acls {
        var appList: CFArray?
        var desc: CFString?
        var prompt: SecKeychainPromptSelector = []
        if SecACLCopyContents(acl, &appList, &desc, &prompt) == errSecSuccess,
           let apps = appList as? [SecTrustedApplication] {
            for app in apps {
                var appData: CFData?
                if SecTrustedApplicationCopyData(app, &appData) == errSecSuccess,
                   let bytes = appData as Data?,
                   bytes == secBytes {
                    fputs("security regression: /usr/bin/security trusted in strict ACL mode\n", stderr)
                    SecKeychainDelete(keychain)
                    exit(1)
                }
            }
        }
    }
}
// 2. Test hybrid ad-hoc fallback mode (allowSecurityFallback: true) + replaceACL delete/re-add.
let hybridStatus = PasswordKeychain.save(
    account: "macrdp-isolated-test",
    password: "hybrid-test-value",
    replaceACL: true,
    allowSecurityFallback: true,
    add: add,
    update: update,
    delete: deleteItem
)
guard hybridStatus == errSecSuccess else {
    fputs("hybrid keychain update failed: \(hybridStatus)\n", stderr)
    SecKeychainDelete(keychain)
    exit(1)
}
let reader = Process()
reader.executableURL = URL(fileURLWithPath: "/usr/bin/security")
reader.arguments = ["find-generic-password", "-s", "s-macrdp", "-a", "macrdp-isolated-test", "-w", path]
let output = Pipe()
reader.standardOutput = output
try reader.run()
let secOut = output.fileHandleForReading.readDataToEndOfFile()
reader.waitUntilExit()
guard reader.terminationStatus == 0, String(data: secOut, encoding: .utf8) == "hybrid-test-value\n" else {
    fputs("hybrid /usr/bin/security fallback verification failed\n", stderr)
    SecKeychainDelete(keychain)
    exit(1)
}
print("isolated keychain add/update, strict ACL, ACL replacement, and hybrid fallback passed")
SWIFT
swiftc "$PROJECT_DIR/gui/Sources/ControllerCore/PasswordKeychain.swift" "$TASK_DIR/main.swift" \
    -framework Security -o "$TASK_DIR/test-keychain"
MACRDP_KEYCHAIN_TEST_DIR="$TASK_DIR" "$TASK_DIR/test-keychain"

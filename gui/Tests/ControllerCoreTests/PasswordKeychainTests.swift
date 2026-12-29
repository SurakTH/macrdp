import XCTest
import Security
@testable import ControllerCore

final class PasswordKeychainTests: XCTestCase {
    func testServiceNameMatchesServerKeychainService() {
        XCTAssertEqual(PasswordKeychain.serviceName, "s-macrdp")
    }

    func testExistsUsesMetadataOnlyQueryWithoutRequestingSecretData() {
        var queried = false
        let present = PasswordKeychain.exists(account: "test-account", copyMatching: { query in
            let values = query as NSDictionary
            XCTAssertEqual(values[kSecAttrService] as? String, "s-macrdp")
            XCTAssertEqual(values[kSecAttrAccount] as? String, "test-account")
            XCTAssertNil(values[kSecReturnData], "Existence check must not read secret bytes")
            queried = true
            return errSecSuccess
        })
        XCTAssertTrue(queried)
        XCTAssertTrue(present)

        let missing = PasswordKeychain.exists(account: "test-account", copyMatching: { _ in
            errSecItemNotFound
        })
        XCTAssertFalse(missing)
    }

    func testNativeWriteIncludesHeadlessReaderAccessAndPasswordData() {
        var called = false
        let status = PasswordKeychain.save(account: "test-account", password: "test-password", add: { attributes in
            let values = attributes as NSDictionary
            XCTAssertEqual(values[kSecAttrAccount] as? String, "test-account")
            XCTAssertEqual(values[kSecValueData] as? Data, Data("test-password".utf8))
            XCTAssertNotNil(values[kSecAttrAccess])
            called = true
            return errSecSuccess
        }, update: { _, _ in
            XCTFail("New item should not use update")
            return errSecInternalError
        })
        XCTAssertEqual(status, errSecSuccess)
        XCTAssertTrue(called)
    }

    func testExistingCredentialUpdatesInPlaceAndPropagatesFailure() {
        var updated = false
        let status = PasswordKeychain.save(account: "test-account", password: "replacement", add: { _ in
            errSecDuplicateItem
        }, update: { query, changes in
            let query = query as NSDictionary
            let changes = changes as NSDictionary
            XCTAssertNil(query[kSecValueData])
            XCTAssertEqual(query[kSecAttrService] as? String, "s-macrdp")
            XCTAssertEqual(changes[kSecValueData] as? Data, Data("replacement".utf8))
            XCTAssertNil(changes[kSecAttrAccess], "Password update must preserve the existing reader ACL")
            updated = true
            return errSecAuthFailed
        })
        XCTAssertTrue(updated)
        XCTAssertEqual(status, errSecAuthFailed)
    }

    func testFailedAddDoesNotAttemptToReplaceAnExistingItem() {
        let status = PasswordKeychain.save(account: "test-account", password: "value", add: { _ in
            errSecInteractionNotAllowed
        }, update: { _, _ in
            XCTFail("Failed add must not delete or replace a credential")
            return errSecSuccess
        })
        XCTAssertEqual(status, errSecInteractionNotAllowed)
    }

    func testReplaceACLRollsBackSecretWhenReaddWithUpdatedACLFails() {
        var addCalls = 0
        var sawRollback = false
        var deleted = false
        let status = PasswordKeychain.save(
            account: "test-account",
            password: "secret-value",
            replaceACL: true,
            includeSelfInACL: false,
            add: { attributes in
                addCalls += 1
                let values = attributes as NSDictionary
                switch addCalls {
                case 1:
                    return errSecDuplicateItem
                case 2:
                    XCTAssertNotNil(values[kSecAttrAccess])
                    return errSecInternalError
                case 3:
                    XCTAssertNil(values[kSecAttrAccess], "Rollback should restore secret without failing ACL")
                    XCTAssertEqual(values[kSecValueData] as? Data, Data("secret-value".utf8))
                    sawRollback = true
                    return errSecSuccess
                default:
                    XCTFail("Unexpected add call \(addCalls)")
                    return errSecInternalError
                }
            },
            update: { _, _ in errSecSuccess },
            delete: { _ in
                deleted = true
                return errSecSuccess
            }
        )
        XCTAssertTrue(deleted)
        XCTAssertTrue(sawRollback)
        XCTAssertEqual(addCalls, 3)
        XCTAssertEqual(status, errSecInternalError)
    }
}

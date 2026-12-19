import XCTest
@testable import ControllerCore

final class AppVersionTests: XCTestCase {
    func testParsesReleasePlist() {
        let info: [String: Any] = [
            "CFBundleShortVersionString": "0.10.9.4",
            "MacRDPDisplayVersion": "0.10.9.4",
            "MacRDPGitCommit": "abc1234",
        ]
        let parsed = AppVersionInfo.fromInfoDictionary(info)
        XCTAssertEqual(parsed, AppVersionInfo(shortVersion: "0.10.9.4", displayVersion: "0.10.9.4", gitCommit: "abc1234"))
        XCTAssertEqual(parsed?.formatted, "v0.10.9.4")
    }

    func testParsesDevBuildWithCommitSuffix() {
        let info: [String: Any] = [
            "CFBundleShortVersionString": "0.10.9.4",
            "MacRDPDisplayVersion": "0.10.9.4+9f8aae3",
            "MacRDPGitCommit": "9f8aae3",
        ]
        let parsed = AppVersionInfo.fromInfoDictionary(info)
        XCTAssertEqual(parsed?.formatted, "v0.10.9.4+9f8aae3")
        XCTAssertEqual(parsed?.shortVersion, "0.10.9.4")
        XCTAssertEqual(parsed?.gitCommit, "9f8aae3")
    }

    func testFallsBackToLegacyCFBundleShortVersionString() {
        let info: [String: Any] = [
            "CFBundleShortVersionString": "0.10.9",
        ]
        let parsed = AppVersionInfo.fromInfoDictionary(info)
        XCTAssertEqual(parsed, AppVersionInfo(shortVersion: "0.10.9", displayVersion: "0.10.9", gitCommit: nil))
        XCTAssertEqual(parsed?.formatted, "v0.10.9")
    }

    func testEmptyOrMissingDictionaryReturnsNil() {
        XCTAssertNil(AppVersionInfo.fromInfoDictionary(nil))
        XCTAssertNil(AppVersionInfo.fromInfoDictionary([:]))
        XCTAssertNil(AppVersionInfo.fromInfoDictionary([
            "CFBundleShortVersionString": "   ",
            "MacRDPDisplayVersion": "",
        ]))
    }

    func testVersionComparisonMatching() {
        let v = AppVersionInfo(shortVersion: "0.10.9.4", displayVersion: "0.10.9.4", gitCommit: "abc1234")
        let cmp = VersionComparison(controller: v, server: v)
        XCTAssertFalse(cmp.isMismatch)
        XCTAssertEqual(cmp.statusSummary, "v0.10.9.4")
        XCTAssertNil(cmp.mismatchWarning)
        XCTAssertNil(cmp.menuMismatchItem)
    }

    func testVersionComparisonMismatched() {
        let ctrl = AppVersionInfo(shortVersion: "0.10.9.4", displayVersion: "0.10.9.4", gitCommit: "abc1234")
        let srv = AppVersionInfo(shortVersion: "0.10.9", displayVersion: "0.10.9", gitCommit: nil)
        let cmp = VersionComparison(controller: ctrl, server: srv)
        XCTAssertTrue(cmp.isMismatch)
        XCTAssertEqual(cmp.statusSummary, "Controller v0.10.9.4 · Server v0.10.9")
        XCTAssertNotNil(cmp.mismatchWarning)
        XCTAssertEqual(cmp.menuMismatchItem, "⚠️ Version mismatch: Server v0.10.9")
    }

    func testVersionComparisonMissingServer() {
        let ctrl = AppVersionInfo(shortVersion: "0.10.9.4", displayVersion: "0.10.9.4+9f8aae3", gitCommit: "9f8aae3")
        let cmp = VersionComparison(controller: ctrl, server: nil)
        XCTAssertFalse(cmp.isMismatch)
        XCTAssertEqual(cmp.statusSummary, "v0.10.9.4+9f8aae3 (S MacRDP.app not found)")
        XCTAssertNil(cmp.mismatchWarning)
        XCTAssertNil(cmp.menuMismatchItem)
    }
}

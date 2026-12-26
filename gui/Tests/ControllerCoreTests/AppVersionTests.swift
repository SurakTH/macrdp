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

    func testWindowTitle() {
        let release = AppVersionInfo(shortVersion: "0.10.9.5", displayVersion: "0.10.9.5")
        XCTAssertEqual(release.windowTitle, "S' MacRDP Controller — v0.10.9.5")

        let dev = AppVersionInfo(shortVersion: "0.10.9.5", displayVersion: "0.10.9.5+9f8aae3", gitCommit: "9f8aae3")
        XCTAssertEqual(dev.windowTitle, "S' MacRDP Controller — v0.10.9.5+9f8aae3")

        XCTAssertEqual(AppVersionInfo.unknown.windowTitle, "S' MacRDP Controller")
    }

    func testReleaseVersionComparisons() throws {
        let v01095 = try XCTUnwrap(ReleaseVersion(parsing: "0.10.9.5"))
        let v01096 = try XCTUnwrap(ReleaseVersion(parsing: "0.10.9.6"))
        let v010910 = try XCTUnwrap(ReleaseVersion(parsing: "0.10.9.10"))
        let v0109 = try XCTUnwrap(ReleaseVersion(parsing: "0.10.9"))
        let v01090 = try XCTUnwrap(ReleaseVersion(parsing: "0.10.9.0"))
        let vDev = try XCTUnwrap(ReleaseVersion(parsing: "0.10.9.5+abc1234"))
        let vPrefixed = try XCTUnwrap(ReleaseVersion(parsing: "v0.10.9.5"))
        let vRC1 = try XCTUnwrap(ReleaseVersion(parsing: "0.10.9.6-rc.1"))
        let vRC2 = try XCTUnwrap(ReleaseVersion(parsing: "0.10.9.6-rc.2"))

        XCTAssertLessThan(v01095, v01096)
        XCTAssertLessThan(v01096, v010910)
        XCTAssertEqual(v0109, v01090)
        XCTAssertEqual(vDev, v01095)
        XCTAssertEqual(vPrefixed, v01095)
        XCTAssertLessThan(vRC1, v01096)
        XCTAssertLessThan(vRC1, vRC2)

        XCTAssertNil(ReleaseVersion(parsing: ""))
        XCTAssertNil(ReleaseVersion(parsing: "v"))
        XCTAssertNil(ReleaseVersion(parsing: "0.10.alpha"))
        XCTAssertNil(ReleaseVersion(parsing: "0.10..9"))
        XCTAssertNil(ReleaseVersion(parsing: "0.10.9-"))
    }

    func testParseGitHubReleaseJSON() throws {
        let validJSON = """
        {
          "tag_name": "v0.10.9.6",
          "html_url": "https://github.com/SurakTH/macrdp/releases/tag/v0.10.9.6",
          "draft": false,
          "prerelease": false
        }
        """.data(using: .utf8)!
        let parsed = try XCTUnwrap(LatestReleaseInfo.parseGitHubReleaseJSON(validJSON))
        XCTAssertEqual(parsed.tagName, "v0.10.9.6")
        XCTAssertEqual(parsed.version, "v0.10.9.6")
        XCTAssertEqual(parsed.releaseURL.absoluteString, "https://github.com/SurakTH/macrdp/releases/tag/v0.10.9.6")

        let draftJSON = """
        { "tag_name": "v0.10.9.7", "draft": true, "prerelease": false }
        """.data(using: .utf8)!
        XCTAssertNil(LatestReleaseInfo.parseGitHubReleaseJSON(draftJSON))

        let prereleaseJSON = """
        { "tag_name": "v0.10.9.7-rc.1", "draft": false, "prerelease": true }
        """.data(using: .utf8)!
        XCTAssertNil(LatestReleaseInfo.parseGitHubReleaseJSON(prereleaseJSON))

        let untrustedURLJSON = """
        {
          "tag_name": "0.10.9.6",
          "html_url": "https://evil.example/phish",
          "draft": false,
          "prerelease": false
        }
        """.data(using: .utf8)!
        let fallback = try XCTUnwrap(LatestReleaseInfo.parseGitHubReleaseJSON(untrustedURLJSON))
        XCTAssertEqual(fallback.version, "v0.10.9.6")
        XCTAssertEqual(fallback.releaseURL, LatestReleaseInfo.defaultReleasePageURL)
    }

    func testVersionComparisonNormalizesVPrefix() {
        let ctrl = AppVersionInfo(shortVersion: "v0.10.9.5", displayVersion: "v0.10.9.5", gitCommit: "abc1234")
        let srv = AppVersionInfo(shortVersion: "0.10.9.5", displayVersion: "0.10.9.5", gitCommit: "abc1234")
        let cmp = VersionComparison(controller: ctrl, server: srv)
        XCTAssertFalse(cmp.isMismatch)
        XCTAssertNil(cmp.mismatchWarning)
    }

    func testParseGitHubReleaseJSONRejectsTraversalUserinfoAndPort() throws {
        let cases = [
            "https://github.com/SurakTH/macrdp/releases/../../other/repo",
            "https://user@github.com/SurakTH/macrdp/releases/tag/v0.10.9.6",
            "https://github.com:8443/SurakTH/macrdp/releases/tag/v0.10.9.6",
        ]
        for badURL in cases {
            let json = """
            {
              "tag_name": "v0.10.9.6",
              "html_url": "\(badURL)",
              "draft": false,
              "prerelease": false
            }
            """.data(using: .utf8)!
            let parsed = try XCTUnwrap(LatestReleaseInfo.parseGitHubReleaseJSON(json))
            XCTAssertEqual(parsed.releaseURL, LatestReleaseInfo.defaultReleasePageURL, "Expected fallback for \(badURL)")
        }
    }

    func testEvaluateReleaseUpdateStatus() {
        let latest = LatestReleaseInfo(
            tagName: "v0.10.9.6",
            version: "v0.10.9.6",
            releaseURL: LatestReleaseInfo.defaultReleasePageURL
        )

        let vOlder = AppVersionInfo(shortVersion: "0.10.9.5", displayVersion: "0.10.9.5")
        let vSame = AppVersionInfo(shortVersion: "0.10.9.6", displayVersion: "0.10.9.6+abc1234", gitCommit: "abc1234")
        let vCurrent = AppVersionInfo(shortVersion: "0.10.9.6", displayVersion: "0.10.9.6")
        let vNewer = AppVersionInfo(shortVersion: "0.10.9.10", displayVersion: "0.10.9.10")

        // Both matching and older
        XCTAssertEqual(
            ReleaseUpdateStatus.evaluate(comparison: VersionComparison(controller: vOlder, server: vOlder), latest: latest),
            .updateAvailable(current: "v0.10.9.5", latest: latest)
        )

        // Controller up-to-date, Server older
        XCTAssertEqual(
            ReleaseUpdateStatus.evaluate(comparison: VersionComparison(controller: vCurrent, server: vOlder), latest: latest),
            .updateAvailable(current: "S MacRDP.app v0.10.9.5 (Controller v0.10.9.6)", latest: latest)
        )

        // Controller older, Server up-to-date
        XCTAssertEqual(
            ReleaseUpdateStatus.evaluate(comparison: VersionComparison(controller: vOlder, server: vCurrent), latest: latest),
            .updateAvailable(current: "Controller v0.10.9.5 (S MacRDP.app v0.10.9.6)", latest: latest)
        )

        // Both up-to-date (dev build metadata ignored)
        XCTAssertEqual(
            ReleaseUpdateStatus.evaluate(comparison: VersionComparison(controller: vSame, server: vCurrent), latest: latest),
            .upToDate(current: "v0.10.9.6+abc1234", latest: latest)
        )

        // Both ahead
        XCTAssertEqual(
            ReleaseUpdateStatus.evaluate(comparison: VersionComparison(controller: vNewer, server: vNewer), latest: latest),
            .aheadOfLatest(current: "v0.10.9.10", latest: latest)
        )

        // Controller up-to-date, Server missing
        XCTAssertEqual(
            ReleaseUpdateStatus.evaluate(comparison: VersionComparison(controller: vCurrent, server: nil), latest: latest),
            .serverMissing(current: "v0.10.9.6", latest: latest)
        )

        // Controller older, Server missing
        XCTAssertEqual(
            ReleaseUpdateStatus.evaluate(comparison: VersionComparison(controller: vOlder, server: nil), latest: latest),
            .updateAvailable(current: "v0.10.9.5 (S MacRDP.app not found)", latest: latest)
        )

        // Unknown controller
        XCTAssertEqual(
            ReleaseUpdateStatus.evaluate(comparison: VersionComparison(controller: .unknown, server: vCurrent), latest: latest),
            .unknownCurrent(latest: latest)
        )
    }
}

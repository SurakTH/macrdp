import XCTest
@testable import ControllerCore

final class PermissionProbeTests: XCTestCase {
    func testDecodeLiveJSONParsesBothPermissions() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let data = Data("{\"screen_recording\":true,\"accessibility\":false}\n".utf8)
        let parsed = try XCTUnwrap(PermissionProbeParser.decodeLiveJSON(data, checkedAt: now))
        XCTAssertEqual(parsed.screenRecording, true)
        XCTAssertEqual(parsed.accessibility, false)
        XCTAssertEqual(parsed.source, .liveProbe)
        XCTAssertEqual(parsed.checkedAt, now)
        XCTAssertTrue(parsed.needsAttention)

        XCTAssertNil(PermissionProbeParser.decodeLiveJSON(Data("not json".utf8)))
    }

    func testParseFromLogPrefersLatestStartupLines() {
        let lines = [
            "INFO macrdp: Screen Recording permission NOT granted. Enable it...",
            "WARN macrdp: Accessibility permission NOT granted...",
            "INFO macrdp: Screen Recording permission already granted",
            "INFO macrdp: Accessibility permission already granted",
        ]
        let parsed = PermissionProbeParser.parseFromLog(lines)
        XCTAssertEqual(parsed.screenRecording, true)
        XCTAssertEqual(parsed.accessibility, true)
        XCTAssertEqual(parsed.source, .serverLog)
        XCTAssertFalse(parsed.needsAttention)

        let empty = PermissionProbeParser.parseFromLog([])
        XCTAssertNil(empty.screenRecording)
        XCTAssertNil(empty.accessibility)
        XCTAssertEqual(empty.source, .unavailable)
    }

    func testParseFromLogScopesToRunningPIDWhenTaggedAndFallsBackWhenUntagged() {
        let taggedLines = [
            "WARN macrdp: Screen Recording permission NOT granted. permission_process=100",
            "WARN macrdp: Accessibility permission NOT granted. permission_process=100",
            "INFO macrdp: Screen Recording permission already granted permission_process=200",
            "INFO macrdp: Accessibility permission already granted permission_process=200",
        ]
        let pid200 = PermissionProbeParser.parseFromLog(taggedLines, pid: 200)
        XCTAssertEqual(pid200.screenRecording, true)
        XCTAssertEqual(pid200.accessibility, true)
        XCTAssertEqual(pid200.source, .serverLog)

        let pid100 = PermissionProbeParser.parseFromLog(taggedLines, pid: 100)
        XCTAssertEqual(pid100.screenRecording, false)
        XCTAssertEqual(pid100.accessibility, false)

        // Unknown newer PID must not inherit stale PID 100/200 results.
        let pid300 = PermissionProbeParser.parseFromLog(taggedLines, pid: 300)
        XCTAssertNil(pid300.screenRecording)
        XCTAssertNil(pid300.accessibility)
        XCTAssertEqual(pid300.source, .unavailable)

        // Prefix collision check: pid 10 must not match permission_process=100.
        let pid10 = PermissionProbeParser.parseFromLog(taggedLines, pid: 10)
        XCTAssertEqual(pid10.source, .unavailable)

        // Legacy untagged log still parses when pid is passed.
        let legacyLines = [
            "INFO macrdp: Screen Recording permission already granted",
        ]
        let legacy = PermissionProbeParser.parseFromLog(legacyLines, pid: 400)
        XCTAssertEqual(legacy.screenRecording, true)
        XCTAssertEqual(legacy.source, .serverLog)
    }

    func testNeedsRestartToApplyOnlyTriggersWhenRunningServerMissedScreenRecording() {
        let liveGranted = PermissionCheckResult(
            screenRecording: true, accessibility: true, source: .liveProbe
        )
        let logDenied = PermissionCheckResult(
            screenRecording: false, accessibility: true, source: .serverLog
        )
        let logGranted = PermissionCheckResult(
            screenRecording: true, accessibility: true, source: .serverLog
        )

        XCTAssertTrue(PermissionProbeParser.needsRestartToApply(
            live: liveGranted, runningServerLog: logDenied, serverRunning: true
        ))
        XCTAssertFalse(PermissionProbeParser.needsRestartToApply(
            live: liveGranted, runningServerLog: logDenied, serverRunning: false
        ))
        XCTAssertFalse(PermissionProbeParser.needsRestartToApply(
            live: liveGranted, runningServerLog: logGranted, serverRunning: true
        ))
        XCTAssertFalse(PermissionProbeParser.needsRestartToApply(
            live: logGranted, runningServerLog: logDenied, serverRunning: true
        ))
    }
}

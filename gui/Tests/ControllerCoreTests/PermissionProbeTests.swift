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

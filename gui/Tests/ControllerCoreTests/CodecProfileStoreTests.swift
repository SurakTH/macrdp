import XCTest
@testable import ControllerCore

final class CodecProfileStoreTests: XCTestCase {
    func testSaveAndLoadRoundTripFiltersToCodecScopedKeys() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CodecProfileStore(url: dir.appendingPathComponent("codec_profiles.json"))

        try store.save([
            "h264": [
                "BITRATE": "60",
                "CAPTURE_SIZE": "1920x1080",
                "H264_MAIN_PROFILE": "1",
                "BIND": "0.0.0.0:3390",
                "PRIMARY_MODE": "detach",
                "ENABLE_AAC": "1",
                "AUDIO_CORE_TAP": "0",
                "UNMINIMIZE": "1",
                "STATS_ENDPOINT": "0",
            ],
            "hevc": [
                "BITRATE": "35",
                "CAPTURE_SIZE": "2560x1440",
                "CAPTURE_NV12": "1",
                "ALLOW_IP": "192.168.1.5",
                "ENABLE_LOSSY_AUDIO": "1",
            ],
        ])

        let loaded = try store.load()
        XCTAssertEqual(loaded["h264"]?["BITRATE"], "60")
        XCTAssertEqual(loaded["h264"]?["H264_MAIN_PROFILE"], "1")
        XCTAssertNil(loaded["h264"]?["BIND"])
        XCTAssertNil(loaded["h264"]?["PRIMARY_MODE"])
        XCTAssertNil(loaded["h264"]?["ENABLE_AAC"])
        XCTAssertNil(loaded["h264"]?["AUDIO_CORE_TAP"])
        XCTAssertNil(loaded["h264"]?["UNMINIMIZE"])
        XCTAssertNil(loaded["h264"]?["STATS_ENDPOINT"])
        XCTAssertEqual(loaded["hevc"]?["BITRATE"], "35")
        XCTAssertEqual(loaded["hevc"]?["CAPTURE_NV12"], "1")
        XCTAssertNil(loaded["hevc"]?["ALLOW_IP"])
        XCTAssertNil(loaded["hevc"]?["ENABLE_LOSSY_AUDIO"])
    }
}

import XCTest
@testable import ControllerCore

final class PersonalPresetTests: XCTestCase {
    func testAtomicRoundTripExcludesNetworkAndSecretsAndRestrictsPermissions() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = PersonalPresetStore(url: folder.appendingPathComponent("presets.json"))
        let preset = PersonalPreset(name: "1440p · 10 ms", settings: [
            "CAPTURE_SIZE": "2560x1440", "FLUSH_INTERVAL_MS": "10",
            "BIND": "0.0.0.0:3390", "PASSWORD": "must-not-save", "EXTRA_FLAGS": "--bind 0.0.0.0:1"])
        try store.save([preset])
        XCTAssertEqual(try store.load(), [preset])
        XCTAssertNil(preset.settings["BIND"])
        XCTAssertNil(preset.settings["PASSWORD"])
        XCTAssertNil(preset.settings["EXTRA_FLAGS"])
        let permissions = try FileManager.default.attributesOfItem(atPath: store.url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)
        let original = try Data(contentsOf: store.url)
        XCTAssertThrowsError(try store.save([preset, PersonalPreset(name: "1440P · 10 MS", settings: [:])]))
        XCTAssertEqual(try Data(contentsOf: store.url), original)
    }

    func testInvalidAndFutureDocumentsAreNotAccepted() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = PersonalPresetStore(url: url)
        XCTAssertEqual(try store.load(), [])
        try Data("{\"version\":2,\"presets\":[]}".utf8).write(to: url)
        XCTAssertThrowsError(try store.load())
        try Data("broken".utf8).write(to: url)
        XCTAssertThrowsError(try store.load())
    }

    func testEncodeDecodeAndMergeAutoRenamesConflictsAndFiltersUnsafeKeys() throws {
        let existing = [
            PersonalPreset(name: "Work 1440p", settings: ["BITRATE": "32"]),
            PersonalPreset(name: "Work 1440p (Imported)", settings: ["BITRATE": "45"]),
        ]
        let payload = """
        {
          "version": 1,
          "presets": [
            {
              "id": "11111111-1111-1111-1111-111111111111",
              "name": "work 1440p",
              "settings": {
                "BITRATE": "60",
                "CAPTURE_NV12": "1",
                "BIND": "0.0.0.0:3390",
                "EXTRA_FLAGS": "--skip-auth"
              }
            },
            {
              "id": "22222222-2222-2222-2222-222222222222",
              "name": "Travel Wi-Fi",
              "settings": { "BITRATE": "18" }
            }
          ]
        }
        """
        let decoded = try PersonalPresetStore.decode(Data(payload.utf8))
        XCTAssertEqual(decoded.count, 2)
        XCTAssertNil(decoded[0].settings["BIND"])
        XCTAssertNil(decoded[0].settings["EXTRA_FLAGS"])
        XCTAssertEqual(decoded[0].settings["BITRATE"], "60")

        let merged = try PersonalPresetStore.merging(imported: decoded, into: existing)
        XCTAssertEqual(merged.renamedCount, 1)
        XCTAssertEqual(merged.importedIDs.count, 2)
        XCTAssertEqual(merged.merged.count, 4)
        XCTAssertEqual(merged.merged[0].name, "Work 1440p")
        XCTAssertEqual(merged.merged[2].name, "work 1440p (Imported 2)")
        XCTAssertEqual(merged.merged[3].name, "Travel Wi-Fi")
        XCTAssertNotEqual(merged.merged[2].id.uuidString, "11111111-1111-1111-1111-111111111111")

        let exported = try PersonalPresetStore.encode(merged.merged)
        XCTAssertEqual(try PersonalPresetStore.decode(exported), merged.merged)
        XCTAssertThrowsError(try PersonalPresetStore.encode([]))
        XCTAssertThrowsError(try PersonalPresetStore.decode(Data("{\"version\":1,\"presets\":[]}".utf8)))
    }

    func testRejectsControlCharactersAndInvalidTypedValues() throws {
        // NUL byte in any setting value must be rejected before config.env write.
        let nulPayload = "{\"version\":1,\"presets\":[{\"id\":\"11111111-1111-1111-1111-111111111111\",\"name\":\"Bad\",\"settings\":{\"PREFER_HEVC\":\"1\\u0000\"}}]}"
        XCTAssertThrowsError(try PersonalPresetStore.decode(Data(nulPayload.utf8)))
        // Non-numeric KEYFRAME_INTERVAL or non-0/1 boolean must be rejected.
        let badInterval = "{\"version\":1,\"presets\":[{\"id\":\"11111111-1111-1111-1111-111111111111\",\"name\":\"Bad\",\"settings\":{\"KEYFRAME_INTERVAL\":\"not-a-float\"}}]}"
        XCTAssertThrowsError(try PersonalPresetStore.decode(Data(badInterval.utf8)))
        let badBool = "{\"version\":1,\"presets\":[{\"id\":\"11111111-1111-1111-1111-111111111111\",\"name\":\"Bad\",\"settings\":{\"ENABLE_H264\":\"yes\"}}]}"
        XCTAssertThrowsError(try PersonalPresetStore.decode(Data(badBool.utf8)))
        let badSize = "{\"version\":1,\"presets\":[{\"id\":\"11111111-1111-1111-1111-111111111111\",\"name\":\"Bad\",\"settings\":{\"CAPTURE_SIZE\":\"1921x1080\"}}]}"
        XCTAssertThrowsError(try PersonalPresetStore.decode(Data(badSize.utf8)))
    }
}

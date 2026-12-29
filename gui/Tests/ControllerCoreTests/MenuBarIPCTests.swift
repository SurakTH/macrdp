import XCTest
@testable import ControllerCore

final class MenuBarIPCTests: XCTestCase {
    func testSnapshotRoundTripAndNewlineFraming() throws {
        let snapshot = MenuBarSnapshot(
            header: "S' MacRDP Controller v0.10.9.10 — running (pid 42)",
            running: true,
            loaded: true,
            tooltip: "S' MacRDP Controller: running (pid 42)",
            hasKeychainPassword: true,
            lastServerError: nil,
            versionMismatch: "⚠️ Version mismatch",
            busyTitle: nil
        )
        let encoded = try MenuBarIPC.encodeLine(snapshot)
        XCTAssertEqual(encoded.last, 0x0A)
        let payload = encoded.dropLast()
        XCTAssertFalse(payload.contains(0x0A))
        let decoded = MenuBarIPC.decodeSnapshot(from: Data(payload))
        XCTAssertEqual(decoded, snapshot)
    }

    func testActionRoundTripAndRejectsUnknownOrOversizedLines() throws {
        let actions: [MenuBarAction] = [
            .showSettings, .setPassword, .start, .stop, .restart,
            .checkForUpdates, .quitControllerOnly, .quitWithServer,
        ]
        for action in actions {
            let line = try MenuBarIPC.encodeLine(MenuBarActionMessage(action: action))
            XCTAssertEqual(line.last, 0x0A)
            let decoded = MenuBarIPC.decodeAction(from: Data(line.dropLast()))
            XCTAssertEqual(decoded, action)
        }

        XCTAssertNil(MenuBarIPC.decodeAction(from: Data("{\"action\":\"bogus\"}".utf8)))
        XCTAssertNil(MenuBarIPC.decodeAction(from: Data()))
        let oversized = Data(repeating: 0x20, count: MenuBarIPC.maxLineBytes + 1)
        XCTAssertNil(MenuBarIPC.decodeSnapshot(from: oversized))
        XCTAssertNil(MenuBarIPC.decodeAction(from: oversized))
    }

    func testAnonymousPipeNDJSONFramingAcrossPartialChunksAndEOF() throws {
        let pipe = Pipe()
        let writer = pipe.fileHandleForWriting
        let reader = pipe.fileHandleForReading

        let line1 = try MenuBarIPC.encodeLine(MenuBarActionMessage(action: .start))
        let line2 = try MenuBarIPC.encodeLine(MenuBarActionMessage(action: .quitWithServer))
        var combined = Data()
        combined.append(line1)
        combined.append(line2)

        // Write in two split chunks across a JSON boundary, then close for EOF.
        let splitPoint = max(1, line1.count / 2)
        writer.write(combined.prefix(splitPoint))
        writer.write(combined.dropFirst(splitPoint))
        try writer.close()

        var received: [MenuBarAction] = []
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 16)
        while true {
            let n = chunk.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.read(reader.fileDescriptor, base, raw.count)
            }
            if n <= 0 { break }
            for byte in chunk[0..<n] {
                if byte == 0x0A {
                    if let action = MenuBarIPC.decodeAction(from: buffer) {
                        received.append(action)
                    }
                    buffer.removeAll(keepingCapacity: true)
                } else {
                    buffer.append(byte)
                }
            }
        }
        try reader.close()
        XCTAssertEqual(received, [.start, .quitWithServer])
    }

    func testCFRunLoopPerformBlockAllowsNestedRunLoopDispatchQueueMainCompletion() {
        let done = expectation(description: "DispatchQueue.main.async runs inside nested CFRunLoop")
        var nestedCompleted = false

        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
            DispatchQueue.global(qos: .userInitiated).async {
                DispatchQueue.main.async {
                    nestedCompleted = true
                    done.fulfill()
                }
            }
            let deadline = Date().addingTimeInterval(2.0)
            while !nestedCompleted && Date() < deadline {
                _ = CFRunLoopRunInMode(.defaultMode, 0.02, true)
            }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())

        wait(for: [done], timeout: 3.0)
        XCTAssertTrue(nestedCompleted)
    }
}

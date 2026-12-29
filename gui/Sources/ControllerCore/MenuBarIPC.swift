import Foundation

/// Wire snapshot pushed from the `.regular` main Controller app (`macrdptray`)
/// to the embedded `LSUIElement` Menu Bar Helper (`macrdpmenu`) over an
/// anonymous stdin pipe as newline-delimited JSON (NDJSON).
public struct MenuBarSnapshot: Codable, Equatable, Sendable {
    public var header: String
    public var running: Bool
    public var loaded: Bool
    public var tooltip: String
    public var hasKeychainPassword: Bool
    public var lastServerError: String?
    public var versionMismatch: String?
    public var busyTitle: String?

    public init(
        header: String,
        running: Bool,
        loaded: Bool,
        tooltip: String,
        hasKeychainPassword: Bool,
        lastServerError: String? = nil,
        versionMismatch: String? = nil,
        busyTitle: String? = nil
    ) {
        self.header = header
        self.running = running
        self.loaded = loaded
        self.tooltip = tooltip
        self.hasKeychainPassword = hasKeychainPassword
        self.lastServerError = lastServerError
        self.versionMismatch = versionMismatch
        self.busyTitle = busyTitle
    }
}

/// Actions sent from the Menu Bar Helper (`macrdpmenu`) back to the main
/// Controller (`macrdptray`) over stdout as NDJSON.
public enum MenuBarAction: String, Codable, Equatable, Sendable {
    case showSettings
    case setPassword
    case start
    case stop
    case restart
    case checkForUpdates
    case quitControllerOnly
    case quitWithServer
}

public struct MenuBarActionMessage: Codable, Equatable, Sendable {
    public let action: MenuBarAction

    public init(action: MenuBarAction) {
        self.action = action
    }
}

public enum MenuBarIPC {
    /// Strict per-line wire cap so a corrupt or malicious peer cannot trigger
    /// unbounded memory allocation.
    public static let maxLineBytes = 64 * 1024

    public static func encodeLine<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = try encoder.encode(value)
        if data.count + 1 > maxLineBytes {
            throw NSError(
                domain: "macrdp.menubar.ipc",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "MenuBar IPC payload exceeds \(maxLineBytes) bytes."]
            )
        }
        data.append(0x0A) // '\n'
        return data
    }

    public static func decodeSnapshot(from line: Data) -> MenuBarSnapshot? {
        guard !line.isEmpty, line.count <= maxLineBytes else { return nil }
        return try? JSONDecoder().decode(MenuBarSnapshot.self, from: line)
    }

    public static func decodeAction(from line: Data) -> MenuBarAction? {
        guard !line.isEmpty, line.count <= maxLineBytes else { return nil }
        return (try? JSONDecoder().decode(MenuBarActionMessage.self, from: line))?.action
    }
}

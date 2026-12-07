import Foundation
import Observation

public struct RemoraPreferences: Codable, Equatable, Sendable {
    public struct Updates: Codable, Equatable, Sendable {
        public var checkAutomatically: Bool?
        public var installAutomatically: Bool?

        public init(checkAutomatically: Bool? = nil, installAutomatically: Bool? = nil) {
            self.checkAutomatically = checkAutomatically
            self.installAutomatically = installAutomatically
        }
    }

    var schema: String?
    public var captureSystemShortcuts: Bool?
    public var openInNewWindows: Bool?
    public var showAgentPointer: Bool?
    public var showPointerInRecordings: Bool?
    public var showKeyPresses: Bool?
    public var keyPressSize: Double?
    public var saveLocation: String?
    public var updates: Updates?

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case schema = "$schema"
        case captureSystemShortcuts, openInNewWindows, showAgentPointer, showPointerInRecordings, showKeyPresses, keyPressSize, saveLocation, updates
    }

    public static func isValidSaveLocation(_ value: String) -> Bool {
        value.isEmpty || (value.hasPrefix("/") && !value.utf8.contains(0))
    }
}

@MainActor @Observable
public final class PreferencesStore {
    public private(set) var values = RemoraPreferences()
    private let file: ConfigurationFile<RemoraPreferences>
    private let schema: String
    private var revision: ConfigurationFile<RemoraPreferences>.Revision?
    public var hasLoaded: Bool { revision != nil }

    public init(fileURL: URL, schema: ConfigurationSchema) {
        file = ConfigurationFile(url: fileURL, schema: schema)
        self.schema = schema.reference
    }

    /// Imports the old preferences if the user has not supplied a file.
    public func importIfAbsent(_ legacy: @autoclosure () -> RemoraPreferences) throws {
        let current = try file.read()
        if current.data == nil {
            var preferences = legacy()
            preferences.schema = schema
            revision = try file.write(preferences, replacing: current)
            values = preferences
        } else {
            try reload()
        }
    }

    public func reload() throws {
        let current = try file.read()
        guard revision != current else { return }
        let preferences = try current.data.map(file.decode) ?? RemoraPreferences()
        if values != preferences { values = preferences }
        revision = current
    }

    public func update(_ change: (inout RemoraPreferences) -> Void) throws {
        try reload()
        guard let revision else { return }
        var updated = values
        change(&updated)
        guard updated != values else { return }
        if updated.schema == nil { updated.schema = schema }
        self.revision = try file.write(updated, replacing: revision)
        values = updated
    }
}

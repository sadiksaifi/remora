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

        private enum CodingKeys: String, CodingKey { case checkAutomatically, installAutomatically }

        public init(from decoder: any Decoder) throws {
            let fields = try decoder.configurationFields(CodingKeys.self)
            checkAutomatically = try fields.optional(Bool.self, forKey: .checkAutomatically)
            installAutomatically = try fields.optional(Bool.self, forKey: .installAutomatically)
        }
    }

    var schema: String?
    public var captureSystemShortcuts: Bool?
    public var showAgentPointer: Bool?
    public var showPointerInRecordings: Bool?
    public var showKeyPresses: Bool?
    public var keyPressSize: Double?
    public var saveLocation: String?
    public var updates: Updates?

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case schema = "$schema"
        case captureSystemShortcuts, showAgentPointer, showPointerInRecordings, showKeyPresses, keyPressSize, saveLocation, updates
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.configurationFields(CodingKeys.self)
        schema = try fields.optional(String.self, forKey: .schema)
        captureSystemShortcuts = try fields.optional(Bool.self, forKey: .captureSystemShortcuts)
        showAgentPointer = try fields.optional(Bool.self, forKey: .showAgentPointer)
        showPointerInRecordings = try fields.optional(Bool.self, forKey: .showPointerInRecordings)
        showKeyPresses = try fields.optional(Bool.self, forKey: .showKeyPresses)
        keyPressSize = try fields.optional(Double.self, forKey: .keyPressSize)
        saveLocation = try fields.optional(String.self, forKey: .saveLocation)
        updates = try fields.optional(Updates.self, forKey: .updates)
        if let keyPressSize, !KeyPressPill.sizes.contains(keyPressSize) {
            throw fields.invalid(.keyPressSize, "Use a number from 0.75 to 2.")
        }
        if let saveLocation, !Self.isValidSaveLocation(saveLocation) {
            throw fields.invalid(.saveLocation, "Use an absolute folder path or an empty string.")
        }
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

    public init(fileURL: URL, schema: String) {
        file = ConfigurationFile(url: fileURL)
        self.schema = schema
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

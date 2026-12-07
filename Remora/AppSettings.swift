import AppKit
import RemoraControl
import RemoraCore
import Sparkle
import SwiftUI

@MainActor
enum AppSettings {
    static let didChange = Notification.Name("RemoraSettingsDidChange")
    private static let importedKey = "ImportedDotfileSettings"
    private static let store = PreferencesStore(
        fileURL: AppIdentity.current.configurationDirectory.appending(path: "settings.json"), schema: schema(for: "settings"))
    private static weak var updater: SPUUpdater?
    private static var updateObservers: [NSKeyValueObservation] = []
    private static var applyingUpdatePreferences = false

    static var values: RemoraPreferences { store.values }
    static var captureSystemShortcuts: Bool { values.captureSystemShortcuts ?? true }
    static var openInNewWindows: Bool { values.openInNewWindows ?? false }
    static var showAgentPointer: Bool { values.showAgentPointer ?? true }
    static var showPointerInRecordings: Bool { values.showPointerInRecordings ?? true }
    static var showKeyPresses: Bool { values.showKeyPresses ?? false }
    static var keyPressSize: Double { values.keyPressSize ?? 1 }
    static var saveLocation: String { values.saveLocation ?? "" }
    static var saveFolder: URL? { saveLocation.isEmpty ? nil : URL(filePath: saveLocation, directoryHint: .isDirectory) }

    static func schema(for name: String) -> ConfigurationSchema {
        let source = Bundle.main.bundleURL.appending(path: "Contents/Resources/schemas/\(name).json")
        #if DEBUG
        let reference = source.absoluteString
        #else
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let reference = "https://remora.peblon.com/schema-store/v\(version)/\(name).json"
        #endif
        return ConfigurationSchema(contentsOf: source, reference: reference)
    }

    static func setUpdater(_ updater: SPUUpdater?) {
        self.updater = updater
        updateObservers =
            updater.map { updater in
                [
                    updater.observe(\.automaticallyChecksForUpdates, options: .new) { _, change in
                        if let value = change.newValue {
                            MainActor.assumeIsolated { recordUpdate(\.checkAutomatically, value) }
                        }
                    },
                    updater.observe(\.automaticallyDownloadsUpdates, options: .new) { _, change in
                        if let value = change.newValue {
                            MainActor.assumeIsolated { recordUpdate(\.installAutomatically, value) }
                        }
                    },
                ]
            } ?? []
    }

    static func reload(allowLastGood: Bool = false) throws {
        do {
            try observeChanges {
                let defaults = UserDefaults.standard
                if defaults.bool(forKey: importedKey) {
                    try store.reload()
                } else {
                    try store.importIfAbsent(legacyPreferences(defaults))
                    defaults.set(true, forKey: importedKey)
                }
            }
        } catch let issue as ConfigurationFailure {
            if allowLastGood, store.hasLoaded { return }
            throw issue
        }
    }

    static func update(_ change: (inout RemoraPreferences) -> Void) throws {
        try reload()
        try observeChanges { try store.update(change) }
    }

    static func set<Value>(_ key: WritableKeyPath<RemoraPreferences, Value>, to value: Value) {
        do { try update { $0[keyPath: key] = value } } catch { NSApplication.shared.presentError(error) }
    }

    static func binding<Value>(_ key: WritableKeyPath<RemoraPreferences, Value?>, default fallback: Value) -> Binding<Value> {
        Binding(get: { values[keyPath: key] ?? fallback }, set: { set(key, to: $0) })
    }

    static func setUpdate(_ key: WritableKeyPath<RemoraPreferences.Updates, Bool?>, to value: Bool) {
        do {
            try update { preferences in
                var updates = preferences.updates ?? RemoraPreferences.Updates()
                updates[keyPath: key] = value
                preferences.updates = updates
            }
        } catch {
            NSApplication.shared.presentError(error)
        }
    }

    private static func recordUpdate(_ key: WritableKeyPath<RemoraPreferences.Updates, Bool?>, _ value: Bool) {
        guard !applyingUpdatePreferences, let previous = values.updates?[keyPath: key], value != previous else { return }
        do {
            try observeChanges {
                try store.update { preferences in
                    if preferences.updates?[keyPath: key] == previous { preferences.updates?[keyPath: key] = value }
                }
            }
        } catch {
            NSApplication.shared.presentError(error)
        }
    }

    private static func observeChanges(_ operation: () throws -> Void) throws {
        let before = values
        defer {
            if let updater, let updates = values.updates {
                applyingUpdatePreferences = true
                defer { applyingUpdatePreferences = false }
                let defaults = UserDefaults.standard
                if let check = updates.checkAutomatically,
                    check != updater.automaticallyChecksForUpdates || defaults.object(forKey: "SUEnableAutomaticChecks") == nil
                {
                    updater.automaticallyChecksForUpdates = check
                }
                if let install = updates.installAutomatically,
                    install != updater.automaticallyDownloadsUpdates || defaults.object(forKey: "SUAutomaticallyUpdate") == nil
                {
                    updater.automaticallyDownloadsUpdates = install
                }
            }
            if before != values { NotificationCenter.default.post(name: didChange, object: nil) }
        }
        try operation()
    }

    private static func legacyPreferences(_ defaults: UserDefaults) -> RemoraPreferences {
        let stored = defaults.persistentDomain(forName: AppIdentity.current.bundleIdentifier) ?? [:]
        var preferences = RemoraPreferences()
        preferences.captureSystemShortcuts = stored["CaptureSystemShortcuts"] as? Bool
        preferences.showAgentPointer = stored["ShowAgentPointer"] as? Bool
        preferences.showPointerInRecordings = stored["ShowPointerInRecordings"] as? Bool
        preferences.showKeyPresses = stored["ShowKeyPresses"] as? Bool
        if let size = stored["KeyPressSize"] as? Double, KeyPressPill.sizes.contains(size) {
            preferences.keyPressSize = size
        }
        if let path = stored["SaveLocation"] as? String, RemoraPreferences.isValidSaveLocation(path) {
            preferences.saveLocation = path
        }
        let check = stored["SUEnableAutomaticChecks"] as? Bool
        let install = stored["SUAutomaticallyUpdate"] as? Bool
        if check != nil || install != nil {
            preferences.updates = .init(checkAutomatically: check, installAutomatically: install)
        }
        return preferences
    }
}

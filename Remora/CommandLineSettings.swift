import AppKit
import RemoraControl
import RemoraCore

func configurationFailure(_ issue: ConfigurationFailure) -> ControlFailure {
    ControlFailure(.actionFailed, kind: "store_failed", issue.localizedDescription, suggestion: issue.recoverySuggestion)
}

extension CommandLineController {
    func handleSettings(_ request: ControlRequest) throws -> ControlValue {
        guard ["settings.get", "settings.set", "settings.reset"].contains(request.command) else {
            throw ControlFailure(.invalidArgs, kind: "unknown_command", "Unknown command '\(request.command)'.")
        }
        try request.validateArguments(request.command == "settings.set" ? ["key", "value"] : ["key"])
        let key = try request.string("key", required: request.command == "settings.set")
        let keys = try key.map { [try SettingKey($0)] } ?? SettingKey.allCases
        do {
            if request.command == "settings.set" {
                try AppSettings.set(keys[0], value: request.string("value", required: true)!)
            } else if request.command == "settings.reset" {
                try AppSettings.update { preferences in
                    for key in keys { key.reset(in: &preferences) }
                }
            } else {
                try AppSettings.reload(allowLastGood: true)
            }
        } catch let error as ConfigurationFailure {
            throw configurationFailure(error)
        }
        return .object([
            "settings": .array(
                keys.map { .object(["key": .string($0.rawValue), "value": AppSettings.value($0), "values": .string($0.valueHelp)]) }),
            "accessibility": .string(SystemShortcutCapture.isTrusted ? "granted" : "not_granted"),
        ])
    }
}

extension SettingKey {
    init(_ name: String) throws {
        guard let key = Self(rawValue: name) else {
            throw ControlFailure(
                .invalidArgs, kind: "unknown_setting", "Unknown setting '\(name)'.",
                suggestion: "Use \(Self.allCases.map(\.rawValue).joined(separator: ", ")).")
        }
        self = key
    }
    func reset(in preferences: inout RemoraPreferences) {
        switch self {
        case .captureSystemShortcuts: preferences.captureSystemShortcuts = nil
        case .openInNewWindows: preferences.openInNewWindows = nil
        case .showAgentPointer: preferences.showAgentPointer = nil
        case .showPointerInRecordings: preferences.showPointerInRecordings = nil
        case .showKeyPresses: preferences.showKeyPresses = nil
        case .keyPressSize: preferences.keyPressSize = nil
        case .saveLocation: preferences.saveLocation = nil
        }
    }
}

extension AppSettings {
    static func value(_ key: SettingKey) -> ControlValue {
        switch key {
        case .captureSystemShortcuts: .bool(captureSystemShortcuts)
        case .openInNewWindows: .bool(openInNewWindows)
        case .showAgentPointer: .bool(showAgentPointer)
        case .showPointerInRecordings: .bool(showPointerInRecordings)
        case .showKeyPresses: .bool(showKeyPresses)
        case .keyPressSize: .number(keyPressSize)
        case .saveLocation: .string(saveLocation)
        }
    }

    static func set(_ key: SettingKey, value: String) throws {
        let invalid = ControlFailure(.invalidArgs, kind: "invalid_value", "\(key.rawValue) takes a \(key.valueHelp).")
        switch key {
        case .saveLocation:
            guard RemoraPreferences.isValidSaveLocation(value) else { throw invalid }
            try update { $0.saveLocation = value }
        case .keyPressSize:
            guard let size = Double(value), KeyPressPill.sizes.contains(size) else { throw invalid }
            try update { $0.keyPressSize = size }
        default:
            guard value == "true" || value == "false" else { throw invalid }
            let enabled = value == "true"
            try update {
                switch key {
                case .captureSystemShortcuts: $0.captureSystemShortcuts = enabled
                case .openInNewWindows: $0.openInNewWindows = enabled
                case .showAgentPointer: $0.showAgentPointer = enabled
                case .showPointerInRecordings: $0.showPointerInRecordings = enabled
                case .showKeyPresses: $0.showKeyPresses = enabled
                case .keyPressSize, .saveLocation: break
                }
            }
        }
    }
}

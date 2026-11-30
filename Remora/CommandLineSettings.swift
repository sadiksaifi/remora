import AppKit
import RemoraControl
import RemoraCore

func configurationFailure(_ issue: ConfigurationFailure) -> ControlFailure {
    ControlFailure(.storeFailed, issue.localizedDescription, hint: issue.recoverySuggestion)
}

extension CommandLineController {
    func handleSettings(_ request: ControlRequest) throws -> ControlValue {
        switch request.command {
        case "settings.get", "settings.set", "settings.reset":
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
            return .object(Dictionary(uniqueKeysWithValues: keys.map { ($0.rawValue, AppSettings.value($0)) }))
        case "settings.permission":
            try request.validateArguments(["open"])
            let open = try request.flag("open")
            if open { SystemShortcutCapture.openAccessibilitySettings() }
            return .object(["accessibility": .string(SystemShortcutCapture.isTrusted ? "allowed" : "notAllowed"), "opened": .bool(open)])
        default: throw ControlFailure(.unknownCommand, "Unknown settings command.")
        }
    }
}

extension SettingKey {
    init(_ name: String) throws {
        guard let key = Self(rawValue: name) else {
            throw ControlFailure(
                .invalidArgument, "Unknown setting '\(name)'.",
                hint: "Use \(Self.allCases.map(\.rawValue).joined(separator: ", ")).")
        }
        self = key
    }
    func reset(in preferences: inout RemoraPreferences) {
        switch self {
        case .captureSystemShortcuts: preferences.captureSystemShortcuts = nil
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
        case .showAgentPointer: .bool(showAgentPointer)
        case .showPointerInRecordings: .bool(showPointerInRecordings)
        case .showKeyPresses: .bool(showKeyPresses)
        case .keyPressSize: .number(keyPressSize)
        case .saveLocation: .string(saveLocation)
        }
    }

    static func set(_ key: SettingKey, value: String) throws {
        switch key {
        case .saveLocation:
            guard RemoraPreferences.isValidSaveLocation(value) else {
                throw ControlFailure(.invalidArgument, "saveLocation must be an absolute folder path, or empty for the macOS screenshot location.")
            }
            try update { $0.saveLocation = value }
        case .keyPressSize:
            guard let size = Double(value), KeyPressPill.sizes.contains(size) else {
                throw ControlFailure(.invalidArgument, "keyPressSize must be a number from 0.75 to 2, where 1 is the standard size.")
            }
            try update { $0.keyPressSize = size }
        default:
            guard value == "true" || value == "false" else { throw ControlFailure(.invalidArgument, "\(key.rawValue) must be true or false.") }
            let enabled = value == "true"
            try update {
                switch key {
                case .captureSystemShortcuts: $0.captureSystemShortcuts = enabled
                case .showAgentPointer: $0.showAgentPointer = enabled
                case .showPointerInRecordings: $0.showPointerInRecordings = enabled
                case .showKeyPresses: $0.showKeyPresses = enabled
                case .keyPressSize, .saveLocation: break
                }
            }
        }
    }
}

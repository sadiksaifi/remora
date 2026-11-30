import CryptoKit
import Foundation
import Testing

@testable import RemoraCore

@MainActor
struct DotfilesTests {
    @Test func externalConnectionEditsKeepPasswordsBoundAndLeaveInvalidFilesAlone() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appending(path: "legacy.json")
        let file = root.appending(path: "connections.json")
        let state = root.appending(path: "history.json")
        let id = UUID()
        let date = Date(timeIntervalSinceReferenceDate: 10)
        let original = Connection(id: id, name: "Mac", host: "mac.local", username: "alex", kind: .vnc, lastConnected: date)
        try JSONEncoder().encode([original]).write(to: legacy)
        let store = try ConnectionStore(fileURL: file, schema: schema("connections"), legacyURL: legacy, stateURL: state)
        #expect(store.connections == [original])
        #expect(store.permitsSavedPassword(for: original))
        #expect(try String(contentsOf: file, encoding: .utf8).hasPrefix("{\n  \"$schema\""))
        #expect(try Data(contentsOf: file) != Data(contentsOf: legacy))
        let edited = Data(
            """
            {"connections":[{"id":"\(id)","kind":"vnc","host":"another.local","username":"alex"}]}
            """.utf8)
        try edited.write(to: file, options: .atomic)
        try store.reload()
        let changed = try #require(store.connections.first)
        #expect(changed.host == "another.local")
        #expect(!store.permitsSavedPassword(for: changed))
        #expect(changed.lastConnected == date)
        try store.sessionChanged(to: .connected, id: id)
        #expect(try Data(contentsOf: file) == edited)
        let invalid = edited.replacingUTF8("\"username\":\"alex\"", with: "\"resolution\":\"fitToWindow\"")
        try invalid.write(to: file, options: .atomic)
        #expect(throws: ConfigurationFailure.self) { try store.reload() }
        #expect(throws: ConfigurationFailure.self) { try store.delete(ids: [id]) }
        #expect(store.connections.first?.host == "another.local")
        #expect(try Data(contentsOf: file) == invalid)
    }

    @Test func vncResolutionFromTheCLIStaysPrivateAcrossReloads() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "connections.json")
        let legacy = root.appending(path: "legacy.json")
        let state = root.appending(path: "history.json")
        let store = try ConnectionStore(fileURL: file, schema: schema("connections"), legacyURL: legacy, stateURL: state)
        let vnc = Connection(
            name: "Lab", host: "lab.local", username: "", kind: .vnc, resolution: .fixed(width: 1600, height: 900))
        try store.add(vnc)

        let document = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let profiles = try #require(document["connections"] as? [[String: Any]])
        #expect(profiles.first?["resolution"] == nil)
        #expect(document["$schema"] as? String == "example-schema")

        let restarted = try ConnectionStore(fileURL: file, schema: schema("connections"), legacyURL: legacy, stateURL: state)
        #expect(restarted.connections == [vnc])
    }

    @Test func settingsFollowASymlinkAndKeepExplicitDefaults() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let physical = root.appending(path: "physical", directoryHint: .isDirectory)
        let folder = physical.appending(path: "remora", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let link = root.appending(path: "remora", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        let target = physical.appending(path: "managed.json")
        let file = link.appending(path: "settings.json")
        try Data(#"{"keyPressSize":1, "showKeyPresses":false}"#.utf8).write(to: target)
        try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: "../managed.json")
        let store = PreferencesStore(fileURL: file, schema: schema("settings"))
        try store.reload()
        try store.update { $0.showAgentPointer = false }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: file.path) == "../managed.json")
        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: target)) as? [String: Any])
        #expect(json["keyPressSize"] as? Double == 1)
        #expect(json["showKeyPresses"] as? Bool == false)
        #expect(json["showAgentPointer"] as? Bool == false)
        #expect(json["saveLocation"] == nil)
    }

    @Test func settingsStoreUsesTheBundledSchemaBeforePublishingValues() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "settings.json")
        try Data(#"{"$schema":"https://example.invalid/schema.json","showKeyPresses":true}"#.utf8).write(to: file)
        let store = PreferencesStore(fileURL: file, schema: schema("settings"))
        try store.reload()
        #expect(store.values.showKeyPresses == true)

        let invalid = Data(#"{"showKeyPresses":false,"keyPressSize":2.5}"#.utf8)
        try invalid.write(to: file, options: .atomic)
        do {
            try store.reload()
            Issue.record("Expected the bundled schema to reject the new value.")
        } catch let error as ConfigurationFailure {
            #expect(error.reason.contains("/keyPressSize"))
        }
        #expect(store.values.showKeyPresses == true)
        #expect(try Data(contentsOf: file) == invalid)
    }

    @Test func aPasswordReplacementCannotAuthorizeThePreviousPasswordAfterRestart() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "connections.json")
        let legacy = root.appending(path: "legacy.json")
        let state = root.appending(path: "history.json")
        let store = try ConnectionStore(fileURL: file, schema: schema("connections"), legacyURL: legacy, stateURL: state)
        var profile = Connection(name: "Lab", host: "old.local", username: "alex")
        try store.add(profile)
        #expect(store.permitsSavedPassword(for: profile))
        profile.host = "new.local"
        try store.update(profile, replacingPassword: true)

        // The app can quit or Keychain can fail after the profile is saved.
        let restarted = try ConnectionStore(fileURL: file, schema: schema("connections"), legacyURL: legacy, stateURL: state)
        #expect(restarted.connections == [profile])
        #expect(!restarted.permitsSavedPassword(for: profile))
    }

    @Test func interruptedDeletionUsesTheCommittedConnectionFileOnRestart() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "connections.json")
        let legacy = root.appending(path: "legacy.json")
        let state = root.appending(path: "history.json")
        func openStore() throws -> ConnectionStore {
            try ConnectionStore(fileURL: file, schema: schema("connections"), legacyURL: legacy, stateURL: state)
        }

        let store = try openStore()
        let profile = Connection(name: "Lab", host: "lab.local", username: "", kind: .vnc, resolution: .fixed(width: 1600, height: 900))
        try store.add(profile)
        try store.sessionChanged(to: .connected, id: profile.id)
        let saved = try #require(store.connections.first)
        let original = try Data(contentsOf: file)

        func recordDeletionIntent() throws {
            var privateState = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
            privateState["pendingDeletions"] = [try ConfigurationFile<ConnectionDocument>(url: file).read().target.path: [profile.id.uuidString]]
            try JSONSerialization.data(withJSONObject: privateState).write(to: state, options: .atomic)
        }

        try recordDeletionIntent()
        let beforeCommit = try openStore()
        #expect(beforeCommit.connections == [saved])
        #expect(beforeCommit.permitsSavedPassword(for: saved))

        try recordDeletionIntent()
        try Data(#"{"connections":[]}"#.utf8).write(to: file, options: .atomic)
        let afterCommit = try openStore()
        #expect(afterCommit.connections.isEmpty)
        try original.write(to: file, options: .atomic)
        try afterCommit.reload()
        #expect(afterCommit.connections.first?.lastConnected == nil)
        #expect(afterCommit.connections.first?.resolution == .fitToWindow)
        #expect(!afterCommit.permitsSavedPassword(for: saved))
    }

    @Test func malformedLegacyConnectionsAreArchivedAndCanBeReplaced() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "connections.json")
        let legacy = root.appending(path: "legacy.json")
        let state = root.appending(path: "history.json")
        let damaged = Data("[{".utf8)
        try damaged.write(to: legacy)
        let store = try ConnectionStore(fileURL: file, schema: schema("connections"), legacyURL: legacy, stateURL: state)

        let profile = Connection(name: "Lab", host: "lab.local", username: "")
        try store.add(profile)
        #expect(store.connections == [profile])
        #expect(try Data(contentsOf: legacy.appendingPathExtension("corrupt")) == damaged)
    }

    @Test func concurrentEditorSaveSurvivesAnExchange() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "settings.json")
        try Data(#"{"showKeyPresses":false}"#.utf8).write(to: url)
        let file = ConfigurationFile<RemoraPreferences>(url: url, schema: schema("settings"))
        let original = try file.read()
        let edit = Data("{broken".utf8)
        var new = RemoraPreferences()
        new.showKeyPresses = true
        #expect(throws: ConfigurationFailure.self) {
            try file.write(new, replacing: original) { _ in try edit.write(to: url, options: .atomic) }
        }
        #expect(try Data(contentsOf: url) == edit)
    }

    @Test func symlinkComponentsAreResolvedBeforeParentTraversal() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "external", directoryHint: .isDirectory)
        let child = directory.appending(path: "child", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appending(path: "alias"), withDestinationURL: child)
        let file = root.appending(path: "settings.json")
        try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: "alias/../managed.json")
        let target = directory.appending(path: "managed.json")
        try Data(#"{"showKeyPresses":true}"#.utf8).write(to: target)

        let store = PreferencesStore(fileURL: file, schema: schema("settings"))
        try store.reload()
        #expect(store.values.showKeyPresses == true)
        try store.update { $0.showAgentPointer = false }
        #expect(try String(contentsOf: target, encoding: .utf8).contains("showAgentPointer"))
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "managed.json").path))
    }

    @Test func duplicateKeysCannotApplyValuesThatFailedSchemaValidation() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "settings.json")
        try Data(#"{"keyPressSize":999,"keyPressSize":1,"saveLocation":"relative","saveLocation":"/valid"}"#.utf8).write(to: file)
        let store = PreferencesStore(fileURL: file, schema: schema("settings"))
        do {
            try store.reload()
            #expect(store.values.keyPressSize == 1)
            #expect(store.values.saveLocation == "/valid")
        } catch is ConfigurationFailure {
            #expect(!store.hasLoaded)
        }
    }

    @Test func remarksOnInvalidProfileFieldsUseTheSelectedSchema() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = ConfigurationFile<ConnectionDocument>(url: root.appending(path: "connections.json"), schema: schema("connections"))
        let id = UUID()
        for (invalid, field) in [
            (#""kind":"rdp","port":70000"#, "/port"),
            (#""kind":"rdp","resolution":{"width":1919,"height":1080}"#, "/resolution/width"),
            (#""kind":"vnc","domain":"OFFICE""#, "/domain"),
        ] {
            let data = Data(
                """
                {"connections":[{"id":"\(id)","host":"lab.local",\(invalid)}]}
                """.utf8)
            do {
                _ = try file.decode(data)
                Issue.record("Expected the schema to reject \(invalid).")
            } catch let error as ConfigurationFailure {
                #expect(error.reason.contains("/connections/0" + field))
            }
        }
    }

    @Test func damagedPrivateStateDoesNotRebindPasswordsFromLegacyProfiles() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "connections.json")
        let legacy = root.appending(path: "legacy.json")
        let state = root.appending(path: "history.json")
        let profile = Connection(name: "Lab", host: "lab.local", username: "alex")
        try JSONEncoder().encode([profile]).write(to: legacy)
        _ = try ConnectionStore(fileURL: file, schema: schema("connections"), legacyURL: legacy, stateURL: state)
        let damaged = Data("{".utf8)
        try damaged.write(to: state, options: .atomic)

        let recovered = try ConnectionStore(fileURL: file, schema: schema("connections"), legacyURL: legacy, stateURL: state)
        #expect(recovered.connections == [profile])
        #expect(!recovered.permitsSavedPassword(for: profile))
        #expect(try Data(contentsOf: state.appendingPathExtension("corrupt")) == damaged)
    }

    @Test func interruptedUpdateOnlyAppliesStateForThePublishedFile() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "connections.json")
        let legacy = root.appending(path: "legacy.json")
        let state = root.appending(path: "history.json")
        func open() throws -> ConnectionStore {
            try ConnectionStore(fileURL: url, schema: schema("connections"), legacyURL: legacy, stateURL: state)
        }
        let profile = Connection(name: "Lab", host: "old.local", username: "", kind: .vnc, resolution: .fixed(width: 1600, height: 900))
        try open().add(profile)
        let stagedURL = root.appending(path: "staged.json")
        let bytes = Data(
            """
            {"connections":[{"id":"\(profile.id)","host":"new.local","kind":"vnc","name":"Lab"}]}
            """.utf8)
        try bytes.write(to: stagedURL)
        let identity = try #require(ConfigurationFile<ConnectionDocument>(url: stagedURL).read().identity)
        var privateState = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
        privateState["pendingUpdates"] = [
            try ConfigurationFile<ConnectionDocument>(url: url).read().target.path: [String: Any](
                dictionaryLiteral: ("profile", profile.id.uuidString),
                ("identity", try JSONSerialization.jsonObject(with: JSONEncoder().encode(identity))),
                ("digest", Data(SHA256.hash(data: bytes)).base64EncodedString())
            )
        ]
        let pending = try JSONSerialization.data(withJSONObject: privateState)
        try pending.write(to: state, options: .atomic)
        let before = try open()
        #expect(before.connections == [profile])
        #expect(before.permitsSavedPassword(for: profile))

        try pending.write(to: state, options: .atomic)
        try bytes.write(to: url, options: .atomic)
        let external = try open()
        #expect(external.connections.first?.resolution == profile.resolution)
        #expect(external.connections.first.map { !external.permitsSavedPassword(for: $0) } == true)

        try pending.write(to: state, options: .atomic)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: stagedURL, to: url)
        let committed = try open()
        #expect(committed.connections.first?.resolution == .fitToWindow)
    }

    private func schema(_ name: String) -> ConfigurationSchema {
        let file = URL(fileURLWithPath: #filePath)
        let source = file.deletingLastPathComponent().appending(path: "../../../../schemas/\(name).json").standardizedFileURL
        return ConfigurationSchema(contentsOf: source, reference: "example-schema")
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

extension Data {
    fileprivate func replacingUTF8(_ old: String, with new: String) -> Data {
        Data(String(decoding: self, as: UTF8.self).replacingOccurrences(of: old, with: new).utf8)
    }
}

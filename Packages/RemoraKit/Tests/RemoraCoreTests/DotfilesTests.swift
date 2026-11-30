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
            privateState["pendingDeletions"] = [file.resolvingSymlinksInPath().path: [profile.id.uuidString]]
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

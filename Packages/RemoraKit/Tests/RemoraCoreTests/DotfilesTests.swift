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
        let store = try ConnectionStore(fileURL: file, schema: "example-schema", legacyURL: legacy, stateURL: state)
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
        let store = try ConnectionStore(fileURL: file, schema: "example-schema", legacyURL: legacy, stateURL: state)
        let vnc = Connection(
            name: "Lab", host: "lab.local", username: "", kind: .vnc, resolution: .fixed(width: 1600, height: 900))
        try store.add(vnc)

        let document = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let profiles = try #require(document["connections"] as? [[String: Any]])
        #expect(profiles.first?["resolution"] == nil)
        #expect(document["$schema"] as? String == "example-schema")

        let restarted = try ConnectionStore(fileURL: file, schema: "example-schema", legacyURL: legacy, stateURL: state)
        #expect(restarted.connections == [vnc])
    }

    @Test func settingsFollowASymlinkAndKeepExplicitDefaults() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appending(path: "managed.json")
        let file = root.appending(path: "settings.json")
        try Data(#"{"keyPressSize":1, "showKeyPresses":false}"#.utf8).write(to: target)
        try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: target.lastPathComponent)
        let store = PreferencesStore(fileURL: file, schema: "example-schema")
        try store.reload()
        try store.update { $0.showAgentPointer = false }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: file.path) == target.lastPathComponent)
        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: target)) as? [String: Any])
        #expect(json["keyPressSize"] as? Double == 1)
        #expect(json["showKeyPresses"] as? Bool == false)
        #expect(json["showAgentPointer"] as? Bool == false)
        #expect(json["saveLocation"] == nil)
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

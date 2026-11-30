import CryptoKit
import Foundation
import Observation

@MainActor @Observable
public final class ConnectionStore {
    private struct PendingUpdate: Codable, Equatable {
        let profile: UUID
        let account: ConnectionAccount?
        let vncResolution: ConnectionResolution?
        let identity: ConfigurationFileIdentity
        let digest: Data
    }

    private struct State: Codable, Equatable {
        var imported = false
        var pendingDeletions: [String: Set<UUID>]?
        var pendingUpdates: [String: PendingUpdate]?
        var lastConnected: [UUID: Date] = [:]
        var accounts: [UUID: ConnectionAccount] = [:]
        // The CLI has always accepted this option for VNC. Keep its value in app state.
        var vncResolutions: [UUID: ConnectionResolution] = [:]
    }

    public private(set) var connections: [Connection] = []
    private let file: ConfigurationFile<ConnectionDocument>
    private let schema: String
    private let legacyURL: URL
    private let stateFile: ConfigurationFile<State>
    private var stateRevision: ConfigurationFile<State>.Revision
    private var state: State
    private var document = ConnectionDocument()
    private var revision: ConfigurationFile<ConnectionDocument>.Revision?
    public var hasLoaded: Bool { revision != nil }

    public init(fileURL: URL, schema: ConfigurationSchema, legacyURL: URL, stateURL: URL) throws {
        file = ConfigurationFile(url: fileURL, schema: schema)
        self.schema = schema.reference
        self.legacyURL = legacyURL
        let local = ConfigurationFile<State>(url: stateURL)
        stateFile = local
        let initial = try local.read()
        do {
            state = try initial.data.map(local.decode) ?? State()
            stateRevision = initial
        } catch {
            try local.archiveInvalid(initial)
            // The old profiles may no longer identify the current Keychain accounts.
            let recovered = State(imported: true)
            state = recovered
            stateRevision = try local.write(recovered, replacing: local.read())
        }
        // Keep the app available to report a bad editable file and reload it after a fix.
        try? reload()
    }

    public func reload() throws {
        let current = try file.read()
        if !state.imported {
            try importLegacy(existing: current)
        } else if revision != current {
            document = try current.data.map(file.decode) ?? ConnectionDocument()
            revision = current
        }
        try finishUpdates()
        try finishDeletions()
        publish()
    }

    public func add(_ connection: Connection) throws {
        var updated = document
        updated.connections.append(ConnectionProfile(connection))
        try saveUpdate(updated, connection: connection, account: ConnectionAccount(connection))
    }

    public func update(_ connection: Connection, replacingPassword: Bool = false) throws {
        guard let index = document.connections.firstIndex(where: { $0.id == connection.id }) else { return }
        var updated = document
        updated.connections[index] = ConnectionProfile(connection, preserving: updated.connections[index])
        let previous = state.accounts[connection.id]
        let account: ConnectionAccount? =
            if replacingPassword { nil } else if previous == ConnectionAccount(document.connections[index].connection) { ConnectionAccount(connection) } else {
                previous
            }
        try saveUpdate(updated, connection: connection, account: account)
    }

    private func saveUpdate(_ document: ConnectionDocument, connection: Connection, account: ConnectionAccount?) throws {
        let id = connection.id
        let resolution = privateResolution(connection)
        if state.accounts[id] == account, state.vncResolutions[id] == resolution {
            try save(document)
            return
        }
        try save(document) { staged in
            guard let identity = staged.identity, let data = staged.data else {
                throw ConfigurationFailure(url: self.file.url, reason: "Could not stage the connection change.")
            }
            var local = self.state
            var pending = local.pendingUpdates ?? [:]
            pending[staged.target.path] = PendingUpdate(
                profile: id, account: account, vncResolution: resolution, identity: identity, digest: Data(SHA256.hash(data: data)))
            local.pendingUpdates = pending
            try self.saveState(local)
        }
    }

    private func finishUpdates() throws {
        guard let revision, var pending = state.pendingUpdates, let update = pending.removeValue(forKey: revision.target.path) else { return }
        var local = state
        if update.identity == revision.identity, let data = revision.data, Data(SHA256.hash(data: data)) == update.digest {
            local.accounts[update.profile] = update.account
            local.vncResolutions[update.profile] = update.vncResolution
        }
        local.pendingUpdates = pending.isEmpty ? nil : pending
        try saveState(local)
    }

    public func delete(ids: Set<UUID>) throws {
        try finishDeletions()
        guard let revision else {
            try reload()
            throw ConfigurationFailure(url: file.url, reason: "Reloaded the configuration. Try the edit again.")
        }
        let removed = ids.intersection(document.connections.map(\.id))
        guard !removed.isEmpty else { return }
        var updated = document
        updated.connections.removeAll { removed.contains($0.id) }
        var local = state
        var pending = local.pendingDeletions ?? [:]
        pending[revision.target.path] = removed
        local.pendingDeletions = pending
        // Record the intent first and keep the private data until the profile is absent.
        try save(updated) { _ in try self.saveState(local) }
    }

    private func finishDeletions() throws {
        guard let path = revision?.target.path, var pending = state.pendingDeletions, let ids = pending.removeValue(forKey: path) else { return }
        let surviving = Set(document.connections.map(\.id))
        var local = state
        for id in ids.subtracting(surviving) {
            local.lastConnected[id] = nil
            local.accounts[id] = nil
            local.vncResolutions[id] = nil
        }
        local.pendingDeletions = pending.isEmpty ? nil : pending
        try saveState(local)
    }

    public func sessionChanged(to session: SessionState, id: UUID) throws {
        guard session == .connected, connections.contains(where: { $0.id == id }) else { return }
        var local = state
        local.lastConnected[id] = Date()
        try saveState(local)
        publish()
    }

    func permitsSavedPassword(for connection: Connection) -> Bool {
        let account = ConnectionAccount(connection)
        return state.accounts[connection.id] == account
            && connections.contains {
                $0.id == connection.id && ConnectionAccount($0) == account
            }
    }

    public func password(for connection: Connection, using credentials: CredentialStore) throws -> String? {
        guard permitsSavedPassword(for: connection) else { return nil }
        return try credentials.password(for: connection.id)
    }

    public func setPassword(_ password: String, for connection: Connection, using credentials: CredentialStore) throws {
        if password.isEmpty {
            try credentials.removePassword(for: connection.id)
            return
        }
        guard connections.contains(where: { $0.id == connection.id && ConnectionAccount($0) == ConnectionAccount(connection) }) else {
            throw ConfigurationFailure(url: file.url, reason: "The saved account changed. Open the current connection before saving a password.")
        }
        if permitsSavedPassword(for: connection) {
            try credentials.setPassword(password, for: connection.id)
            return
        }
        var local = state
        local.accounts[connection.id] = nil
        try saveState(local)
        try credentials.setPassword(password, for: connection.id)
        local.accounts[connection.id] = ConnectionAccount(connection)
        try saveState(local)
    }

    private func importLegacy(existing: ConfigurationFile<ConnectionDocument>.Revision) throws {
        let imported = try existing.data.map(file.decode)
        let legacy = ConfigurationFile<[Connection]>(url: legacyURL)
        let previous: [Connection]
        if imported != nil {
            // A usable dotfile takes precedence even if the old file cannot be read.
            previous = (try? legacy.read().data.map(legacy.decode)) ?? []
        } else {
            let source = try legacy.read()
            do {
                previous = try source.data.map(legacy.decode) ?? []
            } catch {
                try legacy.archiveInvalid(source)
                previous = []
            }
        }
        var local = state
        local.imported = true
        for connection in previous {
            local.lastConnected[connection.id] = connection.lastConnected
            local.accounts[connection.id] = ConnectionAccount(connection)
            local.vncResolutions[connection.id] = privateResolution(connection)
        }
        if let imported {
            try saveState(local)
            revision = existing
            document = imported
        } else {
            let replacement = ConnectionDocument(schema: schema, connections: previous.map { ConnectionProfile($0) })
            // Leave import pending until both writes succeed. An interrupted import can safely resume.
            local.imported = false
            try saveState(local)
            revision = try file.write(replacement, replacing: existing)
            document = replacement
            local.imported = true
            try saveState(local)
        }
        publish()
    }

    private func privateResolution(_ connection: Connection) -> ConnectionResolution? {
        connection.kind == .vnc && connection.resolution != .fitToWindow ? connection.resolution : nil
    }

    private func save(
        _ edited: ConnectionDocument, prepare: ((ConfigurationFile<ConnectionDocument>.Revision) throws -> Void)? = nil
    ) throws {
        guard let revision else {
            try reload()
            throw ConfigurationFailure(url: file.url, reason: "Reloaded the configuration. Try the edit again.")
        }
        var edited = edited
        if edited.schema == nil { edited.schema = schema }
        self.revision = try file.write(edited, replacing: revision, prepare: prepare)
        document = edited
        try finishUpdates()
        try finishDeletions()
        publish()
    }

    private func saveState(_ edited: State) throws {
        guard edited != state else { return }
        stateRevision = try stateFile.write(edited, replacing: stateRevision)
        state = edited
    }

    private func publish() {
        let updated = document.connections.map { entry in
            var connection = entry.connection
            connection.lastConnected = state.lastConnected[entry.id]
            if entry.kind == .vnc, let override = state.vncResolutions[entry.id] { connection.resolution = override }
            return connection
        }
        if connections != updated { connections = updated }
    }
}

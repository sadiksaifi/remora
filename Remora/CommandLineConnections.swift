import Foundation
import RemoraControl
import RemoraCore

extension CommandLineController {
    func resolveConnection(_ request: ControlRequest) throws -> Connection {
        let notFound = ControlFailure(.connectionNotFound, "No connection has this ID.")
        let id = try request.id("connection", notFound: notFound)
        guard let connection = connectionStore.connections.first(where: { $0.id == id }) else { throw notFound }
        return connection
    }

    /// A connection's fields. Only `get`, `create` and `update` read the Keychain for has_password.
    func connectionInfo(_ connection: Connection, password: Bool = false, metadataSaved: Bool = false) throws -> ControlValue {
        let resolution =
            switch connection.resolution {
            case .fitToWindow: "fit"
            case .fixed(let width, let height): "\(width)x\(height)"
            }
        var fields: [String: ControlValue] = [
            "id": .string(connection.id.uuidString), "name": .string(connection.name), "kind": .string(connection.kind.rawValue),
            "host": .string(connection.host), "port": .number(Double(connection.port)), "username": .string(connection.username),
            "domain": connection.domain.map(ControlValue.string) ?? .null,
            "resolution": .string(resolution),
            "vnc_mode": .string(connection.vncMode.rawValue),
            "last_connected": connection.lastConnected.map { .string($0.ISO8601Format()) } ?? .null,
            "session_open": .bool(sessions.session(for: connection.id) != nil),
        ]
        if password {
            fields["has_password"] = .bool(
                try credential({ try connectionStore.password(for: connection, using: credentialStore) != nil }, metadataSaved: metadataSaved))
        }
        return .object(fields)
    }

    func credential<T>(_ operation: () throws -> T, metadataSaved: Bool = false) throws -> T {
        do { return try operation() } catch {
            throw ControlFailure(
                .actionFailed, kind: "credential_failed",
                metadataSaved ? "The connection was saved, but the password operation failed." : "The password operation failed.",
                details: .object(["record_saved": .bool(metadataSaved)]), disposition: metadataSaved ? .deliveredUnverified : .notDelivered)
        }
    }

    private func store(_ operation: () throws -> Void) throws {
        do {
            try operation()
        } catch let issue as ConfigurationFailure {
            throw configurationFailure(issue).with(.notDelivered)
        } catch {
            throw ControlFailure(.actionFailed, kind: "store_failed", "Could not save the connection.", disposition: .notDelivered)
        }
    }

    private func savePassword(_ password: String, for connection: Connection) throws {
        try credential({ try connectionStore.setPassword(password, for: connection, using: credentialStore) }, metadataSaved: true)
    }

    func handleConnection(_ request: ControlRequest) throws -> ControlValue {
        let fields: Set<String> = ["kind", "host", "name", "port", "username", "domain", "resolution", "vnc_mode", "password"]
        switch request.command {
        case "connection.list": try request.validateArguments(["search"])
        case "connection.create": try request.validateArguments(fields)
        case "connection.update": try request.validateArguments(fields.union(["connection", "clear_password"]))
        case "connection.get", "connection.remove": try request.validateArguments(["connection"])
        default: throw ControlFailure(.invalidArgs, kind: "unknown_command", "Unknown command '\(request.command)'.")
        }
        let isRead = request.command == "connection.list" || request.command == "connection.get"
        try store { try sessions.reloadConnections(allowLastGood: isRead) }
        switch request.command {
        case "connection.list":
            let search = try request.string("search")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // Listing never reads passwords or their Keychain items.
            let matches = connectionStore.connections.filter {
                search.isEmpty || $0.name.localizedStandardContains(search) || $0.host.localizedStandardContains(search)
                    || $0.username.localizedStandardContains(search)
            }
            return .object(["connections": .array(try matches.map { try connectionInfo($0) })])
        case "connection.get":
            return .object(["connection": try connectionInfo(resolveConnection(request), password: true)])
        case "connection.remove":
            let connection = try resolveConnection(request)
            try store { try connectionStore.delete(ids: [connection.id]) }
            try savePassword("", for: connection)
            return .object(["removed": .bool(true), "connection_id": .string(connection.id.uuidString)])
        default: break
        }
        let isNew = request.command == "connection.create"
        let original = try isNew ? Connection(name: "", host: "", username: "") : resolveConnection(request)
        let kind: Connection.Kind?
        if let text = try request.string("kind") {
            guard let parsed = Connection.Kind(rawValue: text) else { throw ControlFailure(.invalidArgs, "--kind must be rdp or vnc.") }
            kind = parsed
        } else {
            kind = nil
        }
        let vncMode: VNCMode?
        if let text = try request.string("vnc_mode") {
            guard let parsed = VNCMode(rawValue: text) else { throw ControlFailure(.invalidArgs, "--vnc-mode must be standard or apple.") }
            vncMode = parsed
        } else {
            vncMode = nil
        }
        let password = try request.string("password")
        let clear = try request.flag("clear_password")
        guard password == nil || !clear else { throw ControlFailure(.invalidArgs, "Choose --password-stdin or --clear-password.") }
        let domain = try request.string("domain")
        if domain != nil, (kind ?? original.kind) == .vnc { throw ControlFailure(.invalidArgs, "--domain applies only to RDP.") }
        let patch = try ConnectionPatch(
            name: request.string("name"), host: request.string("host", required: isNew),
            port: request.integer("port", in: 1...65535), username: request.string("username"), domain: domain,
            resolution: request.string("resolution").map { try parseResolution($0) }, kind: kind, vncMode: vncMode)
        let updated: Connection
        do { updated = try patch.applying(to: original) } catch { throw ControlFailure(.invalidArgs, error.localizedDescription) }
        try store {
            if isNew {
                try connectionStore.add(updated)
            } else {
                try connectionStore.update(updated, replacingPassword: password != nil || clear)
            }
        }
        sessions.update(updated)
        if let password {
            try savePassword(password, for: updated)
        } else if clear {
            try savePassword("", for: updated)
        }
        return .object(["connection": try connectionInfo(updated, password: true, metadataSaved: true)])
    }
}

func parseResolution(_ text: String) throws -> ConnectionResolution {
    let value = try ControlResolution(text)
    if let width = value.width, let height = value.height { return .fixed(width: width, height: height) }
    return .fitToWindow
}

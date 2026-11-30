import Foundation

struct ConnectionDocument: Codable {
    var schema: String?
    var connections: [ConnectionProfile] = []

    init(schema: String? = nil, connections: [ConnectionProfile] = []) {
        self.schema = schema
        self.connections = connections
    }

    private enum CodingKeys: String, CodingKey {
        case schema = "$schema"
        case connections
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        schema = try fields.decodeIfPresent(String.self, forKey: .schema)
        connections = try fields.decode([ConnectionProfile].self, forKey: .connections)
        var seen: Set<UUID> = []
        for (index, connection) in connections.enumerated() where !seen.insert(connection.id).inserted {
            throw DecodingError.dataCorruptedError(
                forKey: .connections, in: fields, debugDescription: "Entry \(index + 1) repeats ID \(connection.id.uuidString).")
        }
    }
}

/// Keeps optional fields intact across edits while presenting the app and CLI with a complete Connection.
struct ConnectionProfile: Codable {
    let id: UUID
    let kind: Connection.Kind
    let host: String
    let name: String?
    let port: Int?
    let username: String?
    let domain: String?
    let resolution: ProfileResolution?
    let vncMode: VNCMode?

    var connection: Connection {
        Connection(
            id: id, name: name ?? host, host: host, port: port, username: username ?? "", domain: domain, kind: kind,
            resolution: resolution?.value ?? .fitToWindow, vncMode: vncMode ?? .standard)
    }

    init(_ connection: Connection, preserving previous: Self? = nil) {
        func override<Value: Equatable>(_ value: Value, _ fallback: Value, _ prior: Value?) -> Value? {
            value != fallback || prior == value ? value : nil
        }
        id = connection.id
        kind = connection.kind
        host = connection.host
        name = override(connection.name, connection.host, previous?.name)
        port = override(connection.port, connection.kind.defaultPort, previous?.port)
        username = override(connection.username, "", previous?.username)
        domain = kind == .rdp ? connection.domain : nil
        resolution = kind == .rdp ? override(connection.resolution, .fitToWindow, previous?.resolution?.value).map(ProfileResolution.init) : nil
        vncMode = kind == .vnc ? override(connection.vncMode, .standard, previous?.vncMode) : nil
    }
}

struct ProfileResolution: Codable {
    let value: ConnectionResolution

    init(_ value: ConnectionResolution) { self.value = value }

    private enum CodingKeys: String, CodingKey { case width, height }

    init(from decoder: any Decoder) throws {
        if let mode = try? decoder.singleValueContainer().decode(String.self) {
            guard mode == "fitToWindow" else {
                throw DecodingError.dataCorrupted(
                    .init(codingPath: decoder.codingPath, debugDescription: "Use fitToWindow or specify a width and height."))
            }
            value = .fitToWindow
        } else {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            value = .fixed(width: try fields.decode(Int.self, forKey: .width), height: try fields.decode(Int.self, forKey: .height))
        }
    }

    func encode(to encoder: any Encoder) throws {
        switch value {
        case .fitToWindow:
            var container = encoder.singleValueContainer()
            try container.encode("fitToWindow")
        case .fixed(let width, let height):
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(width, forKey: .width)
            try fields.encode(height, forKey: .height)
        }
    }
}

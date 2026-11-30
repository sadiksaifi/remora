import Foundation

/// An editable file could not be read or changed. The app keeps the last document it successfully loaded.
public struct ConfigurationFailure: LocalizedError {
    public let url: URL
    public let reason: String

    public var errorDescription: String? { "\(url.path): \(reason)" }
    public var recoverySuggestion: String? { "Check this file in your editor and try again." }
}

/// Reads and replaces one JSON document. A write uses the exact file revision the caller worked from.
struct ConfigurationFile<Document: Codable> {
    struct Revision: Equatable {
        let target: URL
        let data: Data?
    }

    let url: URL

    func read() throws -> Revision {
        try accessing {
            let target = try target(for: url)
            do {
                return Revision(target: target, data: try Data(contentsOf: target))
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                return Revision(target: target, data: nil)
            }
        }
    }

    func decode(_ data: Data) throws -> Document {
        try accessing { try JSONDecoder().decode(Document.self, from: data) }
    }

    func write(_ document: Document, replacing revision: Revision) throws -> Revision {
        try accessing {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(document) + Data([10])
            let folder = revision.target.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard try read() == revision else {
                throw ConfigurationFailure(url: url, reason: "The file changed while Remora was editing it.")
            }
            if revision.data == nil {
                // Link only after the new document is complete. Linking fails if an editor created it first.
                let temporary = folder.appending(path: ".remora-\(UUID().uuidString).tmp")
                defer { try? FileManager.default.removeItem(at: temporary) }
                try data.write(to: temporary, options: .withoutOverwriting)
                try FileManager.default.linkItem(at: temporary, to: revision.target)
            } else {
                try data.write(to: revision.target, options: .atomic)
            }
            return Revision(target: revision.target, data: data)
        }
    }

    func archiveInvalid(_ revision: Revision) throws {
        try accessing {
            guard try read() == revision else {
                throw ConfigurationFailure(url: url, reason: "The file changed during import. Try again.")
            }
            var archive = url.appendingPathExtension("corrupt")
            if FileManager.default.fileExists(atPath: archive.path) {
                archive = archive.appendingPathExtension(UUID().uuidString)
            }
            try FileManager.default.moveItem(at: url, to: archive)
        }
    }

    private func target(for file: URL) throws -> URL {
        var path = file
        var visited: Set<URL> = []
        while true {
            let parent = path.deletingLastPathComponent().resolvingSymlinksInPath()
            path = parent.appending(path: path.lastPathComponent)
            guard visited.insert(path).inserted else {
                throw ConfigurationFailure(url: url, reason: "The file is a circular symbolic link.")
            }
            do {
                let destination = try FileManager.default.destinationOfSymbolicLink(atPath: path.path)
                path = URL(filePath: destination, relativeTo: parent).standardizedFileURL
            } catch let error as CocoaError {
                // readlink reports EINVAL for a regular file and ENOENT for a missing one.
                if let posix = error.userInfo[NSUnderlyingErrorKey] as? POSIXError, posix.code == .EINVAL || posix.code == .ENOENT {
                    return path
                }
                throw error
            }
        }
    }

    private func accessing<T>(_ operation: () throws -> T) throws -> T {
        do {
            return try operation()
        } catch let issue as ConfigurationFailure {
            throw issue
        } catch let error as DecodingError {
            let context: DecodingError.Context
            let missingKey: (any CodingKey)?
            switch error {
            case .dataCorrupted(let details), .typeMismatch(_, let details), .valueNotFound(_, let details):
                context = details
                missingKey = nil
            case .keyNotFound(let key, let details):
                context = details
                missingKey = key
            @unknown default:
                throw ConfigurationFailure(url: url, reason: error.localizedDescription)
            }
            let path = (context.codingPath + [missingKey].compactMap { $0 }).map { $0.intValue.map { "[\($0)]" } ?? $0.stringValue }.joined(separator: ".")
            let reason = path.isEmpty ? context.debugDescription : "\(path): \(context.debugDescription)"
            throw ConfigurationFailure(url: url, reason: reason)
        } catch {
            throw ConfigurationFailure(url: url, reason: error.localizedDescription)
        }
    }
}

extension Decoder {
    func configurationFields<Key: CodingKey>(_ keys: Key.Type) throws -> KeyedDecodingContainer<Key> {
        let raw = try container(keyedBy: ConfigurationKey.self)
        if let unknown = raw.allKeys.first(where: { Key(stringValue: $0.stringValue) == nil }) {
            throw DecodingError.dataCorruptedError(forKey: unknown, in: raw, debugDescription: "Unknown field.")
        }
        return try container(keyedBy: keys)
    }
}

extension KeyedDecodingContainer {
    func optional<Value: Decodable>(_ type: Value.Type, forKey key: Key) throws -> Value? {
        try contains(key) ? decode(type, forKey: key) : nil
    }

    func invalid(_ key: Key, _ reason: String) -> DecodingError {
        .dataCorruptedError(forKey: key, in: self, debugDescription: reason)
    }
}

private struct ConfigurationKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

import Darwin
import Foundation

/// An editable file could not be read or changed. The app keeps the last document it successfully loaded.
public struct ConfigurationFailure: LocalizedError {
    public let url: URL
    public let reason: String

    public var errorDescription: String? { "\(url.path): \(reason)" }
    public var recoverySuggestion: String? { "Check this file in your editor and try again." }
}

/// Identity of the staged file, retained when it is published by a rename.
struct ConfigurationFileIdentity: Codable, Equatable {
    let device: Int32
    let inode: UInt64
    let mode: UInt16
}

/// Reads and replaces one JSON document. A write uses the exact file revision the caller worked from.
struct ConfigurationFile<Document: Codable> {
    struct Revision: Equatable {
        let target: URL
        let data: Data?
        let identity: ConfigurationFileIdentity?
    }

    let url: URL
    private let schema: ConfigurationSchema?

    init(url: URL, schema: ConfigurationSchema? = nil) {
        self.url = url
        self.schema = schema
    }

    func read() throws -> Revision {
        try accessing { try snapshot(at: target(for: url)) }
    }

    func decode(_ data: Data) throws -> Document {
        try accessing {
            guard let schema else { return try JSONDecoder().decode(Document.self, from: data) }
            // Foundation and Corvus choose different values for repeated keys. Both must see the same document.
            try schema.validate(data, in: url)
            let json = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
            let normalized = try JSONSerialization.data(withJSONObject: json, options: .fragmentsAllowed)
            let document = try JSONDecoder().decode(Document.self, from: normalized)
            try schema.validate(normalized, in: url)
            return document
        }
    }

    func write(
        _ document: Document, replacing revision: Revision, prepare: ((Revision) throws -> Void)? = nil
    ) throws -> Revision {
        try accessing {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(document) + Data([10])
            try schema?.validate(data, in: url)
            let folder = revision.target.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let temporary = folder.appending(path: ".remora-\(UUID().uuidString).tmp")
            try data.write(to: temporary, options: .withoutOverwriting)
            var discardTemporary = true
            defer { if discardTemporary { try? FileManager.default.removeItem(at: temporary) } }
            guard chmod(temporary.path, revision.identity.map { $0.mode & 0o777 } ?? 0o600) == 0 else { throw posixFailure() }
            let staged = try snapshot(at: temporary)
            let published = Revision(target: revision.target, data: data, identity: staged.identity)
            guard try read() == revision else { throw changed() }
            try prepare?(published)
            if revision.data == nil {
                // Linking fails if an editor created the destination after the comparison.
                try FileManager.default.linkItem(at: temporary, to: revision.target)
            } else {
                try exchange(temporary, revision.target)
                discardTemporary = false
                // Check the file actually displaced by the atomic swap, so a late editor save is recoverable.
                let displaced: Revision
                do { displaced = try snapshot(at: temporary) } catch { throw self.conflict(at: temporary) }
                if displaced.data == revision.data, displaced.identity == revision.identity {
                    discardTemporary = true
                } else {
                    do {
                        if try snapshot(at: revision.target) == published {
                            try exchange(temporary, revision.target)
                            discardTemporary = try snapshot(at: temporary) == staged
                        }
                    } catch {
                        throw self.conflict(at: temporary)
                    }
                    if !discardTemporary {
                        let conflict = revision.target.appendingPathExtension("conflict-\(UUID().uuidString)")
                        do {
                            try FileManager.default.moveItem(at: temporary, to: conflict)
                        } catch {
                            throw self.conflict(at: temporary)
                        }
                        throw self.conflict(at: conflict)
                    }
                    throw changed()
                }
            }
            return published
        }
    }

    private func snapshot(at target: URL) throws -> Revision {
        let fd = open(target.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return Revision(target: target, data: nil, identity: nil) }
            throw posixFailure()
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixFailure() }
        guard info.st_mode & S_IFMT == S_IFREG else {
            throw ConfigurationFailure(url: url, reason: "Use a regular JSON file.")
        }
        let identity = ConfigurationFileIdentity(device: info.st_dev, inode: info.st_ino, mode: info.st_mode)
        return Revision(target: target, data: try handle.readToEnd() ?? Data(), identity: identity)
    }

    private func exchange(_ first: URL, _ second: URL) throws {
        guard renameatx_np(AT_FDCWD, first.path, AT_FDCWD, second.path, UInt32(RENAME_SWAP)) == 0 else { throw posixFailure() }
    }

    private func posixFailure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    private func changed() -> ConfigurationFailure {
        ConfigurationFailure(url: url, reason: "The file changed while Remora was editing it.")
    }

    private func conflict(at retainedFile: URL) -> ConfigurationFailure {
        ConfigurationFailure(url: url, reason: "The file changed. The competing edit is at \(retainedFile.path).")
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
        var remaining = Array(file.path.split(separator: "/").reversed())
        var resolved: [Substring] = []
        var links = 0
        while let component = remaining.popLast() {
            switch component {
            case ".": continue
            case "..":
                _ = resolved.popLast()
                continue
            default: break
            }
            let candidate = "/" + (resolved + [component]).joined(separator: "/")
            do {
                let destination = try FileManager.default.destinationOfSymbolicLink(atPath: candidate)
                links += 1
                guard links <= 40 else { throw ConfigurationFailure(url: url, reason: "The file has too many symbolic links.") }
                if destination.hasPrefix("/") { resolved.removeAll() }
                remaining.append(contentsOf: destination.split(separator: "/").reversed())
            } catch let error as CocoaError {
                if let posix = error.userInfo[NSUnderlyingErrorKey] as? POSIXError, posix.code == .EINVAL || posix.code == .ENOENT {
                    resolved.append(component)
                } else {
                    throw error
                }
            }
        }
        return URL(fileURLWithPath: "/" + resolved.joined(separator: "/"))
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

import CorvusJsonSchema
import Foundation

/// The schema bundled with Remora and the editor URL for the matching release.
public struct ConfigurationSchema: Sendable {
    let reference: String
    private let definition: Result<Data, any Error>
    private let compiled: Result<Validator, any Error>

    public init(contentsOf url: URL, reference: String) {
        self.reference = reference
        let definition = Result { try Data(contentsOf: url) }
        self.definition = definition
        compiled = Result { try Validator(schema: definition.get()) }
    }

    func validate(_ data: Data, in file: URL) throws {
        let validator = try compiled.get()
        guard try !validator.isValid(json: data) else { return }
        let failure = try issue(in: data, against: validator)
        if let failure, let profileIssue = try? profileIssue(for: failure, document: data) {
            throw ConfigurationFailure(url: file, reason: profileIssue)
        }
        throw ConfigurationFailure(url: file, reason: failure.map { message(for: $0) } ?? "The file does not match Remora’s configuration schema.")
    }

    private func issue(in data: Data, against validator: Validator) throws -> SchemaResult? {
        let collector = Collector(level: .detailed)
        try validator.evaluate(json: data, collector: collector)
        return collector.results
            .filter { !$0.isMatch && !$0.message.isEmpty }
            .max { $0.instanceLocation.count < $1.instanceLocation.count }
    }

    // Corvus reports the outer oneOf when a profile is invalid. Evaluate its selected branch for field-level diagnostics.
    private func profileIssue(for failure: SchemaResult, document: Data) throws -> String? {
        let path = failure.instanceLocation.split(separator: "/")
        guard path.count == 2, path[0] == "connections", let index = Int(path[1]),
            let root = try JSONSerialization.jsonObject(with: document) as? [String: Any],
            let profiles = root["connections"] as? [[String: Any]], profiles.indices.contains(index)
        else { return nil }
        let profile = profiles[index]
        let prefix = failure.instanceLocation
        guard let kind = profile["kind"] as? String, kind == "rdp" || kind == "vnc" else { return "\(prefix)/kind: Use rdp or vnc." }
        let schema = try JSONSerialization.jsonObject(with: definition.get()) as? [String: Any] ?? [:]
        func diagnose(_ value: Any, reference: String) throws -> SchemaResult? {
            var extracted = schema
            extracted["$ref"] = reference
            let validator = try Validator(schema: JSONSerialization.data(withJSONObject: extracted))
            return try issue(in: JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed), against: validator)
        }
        guard let result = try diagnose(profile, reference: "#/definitions/\(kind)") else { return nil }
        if kind == "rdp", result.instanceLocation == "/resolution", let dimensions = profile["resolution"] as? [String: Any],
            let dimension = try diagnose(dimensions, reference: "#/definitions/resolution/oneOf/1")
        {
            return message(for: dimension, prefix: "\(prefix)/resolution")
        }
        return message(for: result, prefix: prefix)
    }

    private func message(for issue: SchemaResult, prefix: String = "") -> String {
        let path = prefix + issue.instanceLocation
        let reason = issue.evaluationLocation.contains("/additionalProperties") ? "Unknown or unsupported field." : issue.message
        return path.isEmpty ? reason : "\(path): \(reason)"
    }
}

import CorvusJsonSchema
import Foundation

/// The schema bundled with Remora and the editor URL for the matching release.
public struct ConfigurationSchema: Sendable {
    let reference: String
    private let compiled: Result<Validator, any Error>

    public init(contentsOf url: URL, reference: String) {
        self.reference = reference
        compiled = Result { try Validator(schema: Data(contentsOf: url)) }
    }

    func validate(_ data: Data, in file: URL) throws {
        let validator = try compiled.get()
        guard try !validator.isValid(json: data) else { return }
        let collector = Collector(level: .detailed)
        try validator.evaluate(json: data, collector: collector)
        let issue = collector.results
            .filter { !$0.isMatch && !$0.message.isEmpty }
            .max { $0.instanceLocation.count < $1.instanceLocation.count }
        let message = issue.map { $0.instanceLocation.isEmpty ? $0.message : "\($0.instanceLocation): \($0.message)" }
        throw ConfigurationFailure(url: file, reason: message ?? "The file does not match Remora’s configuration schema.")
    }
}

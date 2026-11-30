import Foundation

/// JSON payloads keep the transport independent of app stores and command adapters.
public enum ControlValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([ControlValue])
    case object([String: ControlValue])

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() {
            self = .null
        } else if let decoded = try? value.decode(Bool.self) {
            self = .bool(decoded)
        } else if let decoded = try? value.decode(Double.self) {
            self = .number(decoded)
        } else if let decoded = try? value.decode(String.self) {
            self = .string(decoded)
        } else if let decoded = try? value.decode([ControlValue].self) {
            self = .array(decoded)
        } else {
            self = .object(try value.decode([String: ControlValue].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .null: try value.encodeNil()
        case .bool(let item): try value.encode(item)
        case .number(let item): try value.encode(item)
        case .string(let item): try value.encode(item)
        case .array(let item): try value.encode(item)
        case .object(let item): try value.encode(item)
        }
    }
}

/// The helper and the app speak this version. A helper refuses an app that speaks another, before it sends any command.
public enum ControlProtocol {
    public static let version = 2
    /// The private readiness handshake. It returns `{"protocol": version}`.
    public static let readyCommand = "app.ready"
}

public struct ControlRequest: Codable, Sendable {
    public let command: String
    public let timeout: Double?
    public let arguments: [String: ControlValue]

    public init(command: String, timeout: Double? = nil, arguments: [String: ControlValue] = [:]) {
        self.command = command
        self.timeout = timeout
        self.arguments = arguments
    }

    public init(from decoder: any Decoder) throws {
        let fields = try [String: ControlValue](from: decoder)
        guard Set(fields.keys).isSubset(of: ["command", "timeout", "arguments"]),
            case .string(let command) = fields["command"], !command.isEmpty
        else {
            throw ControlFailure(.invalidArgs, "A request needs a command and only known fields.")
        }
        self.command = command
        switch fields["timeout"] {
        case nil, .null: timeout = nil
        case .number(let seconds) where seconds.isFinite && seconds >= 0 && seconds <= 86_400: timeout = seconds
        default: throw ControlFailure(.invalidArgs, "Invalid command timeout.")
        }
        switch fields["arguments"] {
        case nil: arguments = [:]
        case .object(let value): arguments = value
        default: throw ControlFailure(.invalidArgs, "arguments must be an object.")
        }
    }
}

/// Whether a failed or successful command reached the remote or changed local state, and whether repeating it is safe.
public struct Disposition: Codable, Sendable, Equatable {
    public enum Delivery: String, Codable, Sendable {
        case notDelivered = "not_delivered"
        case deliveredUnverified = "delivered_unverified"
        case deliveredVerified = "delivered_verified"
        case deliveryUncertain = "delivery_uncertain"
    }
    public enum Retry: String, Codable, Sendable { case safe, unsafe }

    public let delivery: Delivery
    public let retry: Retry

    public init(_ delivery: Delivery, _ retry: Retry) {
        self.delivery = delivery
        self.retry = retry
    }

    /// Refused before anything was submitted, or a read that failed.
    public static let notDelivered = Disposition(.notDelivered, .safe)
    /// Submitted to the remote, effect not verified.
    public static let deliveredUnverified = Disposition(.deliveredUnverified, .unsafe)
    /// A local change that was saved.
    public static let deliveredVerified = Disposition(.deliveredVerified, .unsafe)
    /// The reply was lost, or the command timed out or was cancelled, after submission.
    public static let deliveryUncertain = Disposition(.deliveryUncertain, .unsafe)
}

public struct ControlFailure: Error, Codable, Sendable, Equatable, LocalizedError {
    public enum Code: String, Codable, Sendable, CaseIterable {
        case invalidArgs = "INVALID_ARGS"
        case timeout = "TIMEOUT"
        case `internal` = "INTERNAL"
        case cancelled = "CANCELLED"
        case actionFailed = "ACTION_FAILED"
        case actionNotSupported = "ACTION_NOT_SUPPORTED"
        case policyDenied = "POLICY_DENIED"
        case appUnresponsive = "APP_UNRESPONSIVE"
        case staleScreenshot = "STALE_SCREENSHOT"
        case sessionNotReady = "SESSION_NOT_READY"
        case sessionNotFound = "SESSION_NOT_FOUND"
        case connectionNotFound = "CONNECTION_NOT_FOUND"
        case displayNotFound = "DISPLAY_NOT_FOUND"
        case controlRequired = "CONTROL_REQUIRED"
        case controlHeld = "CONTROL_HELD"
        case controlNotFound = "CONTROL_NOT_FOUND"

        /// 2 for arguments that did not parse or validate, 1 for every other failure.
        public var exitCode: Int32 { self == .invalidArgs ? 2 : 1 }
    }

    /// The next step for a code, or for one of its kinds, as "CODE" or "CODE/kind". A failure without its own suggestion takes the most specific one.
    /// Commands sit in backticks, and the build checks that each one still parses.
    public static let suggestions: [String: String] = [
        "INVALID_ARGS": "Run `remora help` for the command's usage.",
        "INVALID_ARGS/unknown_key": "Run `remora help keyboard` for the key names.",
        "TIMEOUT": "Check the session with `remora session status <connection-id>` before you retry. A command that changes the session may have taken effect.",
        "TIMEOUT/not_resumed": "Run `remora control wait <control-id>` again, or ask the user when they will give control back.",
        "INTERNAL": "This is a Remora bug. Report the message.",
        "INTERNAL/bad_reply": "Quit Remora and open it again, so the app and this command come from the same build. The command may have taken effect.",
        "INTERNAL/reply_lost": "The command may have taken effect. Check the session, such as with a new screenshot, before you retry.",
        "ACTION_FAILED": "Check the session with `remora session status <connection-id>` before you retry.",
        "ACTION_FAILED/recording_busy":
            "Check the recording with `remora recording status <connection-id>`, or stop it with `remora recording stop <connection-id>`.",
        "ACTION_FAILED/no_recording": "Start a recording with `remora recording start <connection-id>`.",
        "ACTION_FAILED/resize_mismatch":
            "Use the size in details.desktop, or try another size with `remora display resize <control-id> <WxH>`. Take a new screenshot first.",
        "ACTION_FAILED/session_exists": "Change it with `remora display resize <control-id> <WxH>`, or end the session first.",
        "ACTION_FAILED/other_link": "Ask the user first. If they agree, run the same command with --replace.",
        "ACTION_FAILED/conflict": "Move or rename the file or folder in the way, or pass --dir with another skills folder.",
        "ACTION_FAILED/store_failed": "Fix the configuration file named in the message, then retry.",
        "ACTION_FAILED/credential_failed": "Check the connection with `remora connection get <connection-id>` before you retry the password change.",
        "ACTION_NOT_SUPPORTED": "Reach the goal another way.",
        "POLICY_DENIED": "Ask the user how to continue.",
        "POLICY_DENIED/taken_over":
            "If you hold control, run `remora control wait <control-id>`, then take a new screenshot. Otherwise ask the user to press Resume before you run `remora control start` again.",
        "POLICY_DENIED/stopped": "End the task and leave the session open. Only the user can resume agent control, in Remora.",
        "POLICY_DENIED/blocked_combo": "Ask the user first. If they agree, send it again with --force.",
        "APP_UNRESPONSIVE": "Open Remora and check its launch error.",
        "APP_UNRESPONSIVE/version_mismatch": "Quit Remora and open it again, so the app and this command come from the same build.",
        "STALE_SCREENSHOT": "Take a new screenshot with `remora screenshot <connection-id>`, then use its image_id.",
        "SESSION_NOT_READY": "Check the session with `remora session status <connection-id>`.",
        "SESSION_NOT_READY/not_connected": "Start it again with `remora session start <connection-id> --background`.",
        "SESSION_NOT_READY/certificate_untrusted":
            "Ask the user whether to trust this certificate. If they agree, run `remora session start <connection-id> --challenge <challenge-id> --trust-certificate <fingerprint>`.",
        "SESSION_NOT_READY/credentials_required":
            "Ask the user for the credentials. Then run `remora session start <connection-id> --challenge <challenge-id> --password-stdin` with the password on stdin, adding --username and --domain when details.fields asks for them.",
        "SESSION_NOT_READY/challenge_changed": "Find the current challenge with `remora session status <connection-id>`.",
        "SESSION_NOT_READY/replaced": "The session connected again. Take a new screenshot with `remora screenshot <connection-id>`.",
        "SESSION_NOT_READY/display_not_ready": "Wait with `remora session wait <connection-id> --event frame`, then take a new screenshot.",
        "SESSION_NOT_READY/no_frame": "Wait with `remora session wait <connection-id> --event frame`, then try again.",
        "SESSION_NOT_FOUND": "Start a session with `remora session start <connection-id>`, or list open ones with `remora session list`.",
        "CONNECTION_NOT_FOUND": "List connections with `remora connection list`.",
        "DISPLAY_NOT_FOUND": "List displays with `remora display list <connection-id>`.",
        "CONTROL_REQUIRED": "Get a control ID with `remora control start <connection-id> --client <name>`.",
        "CONTROL_HELD":
            "If that client is gone, ask the user to choose Stop Agent Control and then Resume in Remora, or wait until expires_at.",
        "CONTROL_NOT_FOUND": "Get a new control ID with `remora control start <connection-id> --client <name>`.",
        "CONTROL_NOT_FOUND/stopped": "End the task and leave the session open. Only the user can resume agent control, in Remora.",
    ]

    public let code: Code
    /// The specific case, such as taken_over. Output carries it as details.kind.
    public let kind: String?
    public let message: String
    public let suggestion: String
    public let details: ControlValue?
    /// Set by a command that knows how far it got. Without it, the helper derives one from the transport.
    public let disposition: Disposition?
    public var errorDescription: String? { message }

    /// A nil `suggestion` takes the kind's, then the code's.
    public init(
        _ code: Code, kind: String? = nil, _ message: String, suggestion: String? = nil, details: ControlValue? = nil, disposition: Disposition? = nil
    ) {
        self.code = code
        self.kind = kind
        self.message = message
        self.suggestion = suggestion ?? Self.suggestions[kind.map { "\(code.rawValue)/\($0)" } ?? ""] ?? Self.suggestions[code.rawValue] ?? ""
        self.details = details
        self.disposition = disposition
    }

    /// The same failure with another disposition.
    public func with(_ disposition: Disposition) -> Self {
        Self(code, kind: kind, message, suggestion: suggestion, details: details, disposition: disposition)
    }

    /// The same failure with these fields added to its details.
    public func adding(_ fields: [String: ControlValue]) -> Self {
        var merged: [String: ControlValue] = if case .object(let existing) = details { existing } else { [:] }
        merged.merge(fields) { _, new in new }
        return Self(code, kind: kind, message, suggestion: suggestion, details: .object(merged), disposition: disposition)
    }

    public static let interrupted = ControlFailure(.cancelled, "The command was interrupted.")
}

/// The private wire between the helper and the app. The helper prints its own envelope.
public enum ControlResponse: Codable, Sendable, Equatable {
    case success(ControlValue)
    case failure(ControlFailure)

    private enum CodingKeys: String, CodingKey { case ok, result, error }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        if try fields.decode(Bool.self, forKey: .ok) {
            self = .success(try fields.decode(ControlValue.self, forKey: .result))
        } else {
            self = .failure(try fields.decode(ControlFailure.self, forKey: .error))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .success(let value):
            try fields.encode(true, forKey: .ok)
            try fields.encode(value, forKey: .result)
        case .failure(let value):
            try fields.encode(false, forKey: .ok)
            try fields.encode(value, forKey: .error)
        }
    }
}

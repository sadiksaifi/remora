import AppKit
import ArgumentParser
import RemoraControl

@main
enum RemoraEntry {
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        // ArgumentParser describes the parser for the build's drift check.
        if arguments == ["--experimental-dump-help"] { await RemoraCommand.main(arguments) }
        if arguments.count == 2, arguments[0] == "__check-help" { Darwin.exit(HelpCheck.run(skill: arguments[1])) }
        if let topic = Help.topic(in: arguments) {
            guard let page = Help.page(for: topic) else {
                Darwin.exit(Envelope.fail("remora", ControlFailure(.invalidArgs, "Unknown help topic '\(topic.joined(separator: " "))'.")))
            }
            print(page)
            Darwin.exit(0)
        }
        let task = Task.detached { () -> Int32 in
            let command: any ParsableCommand
            do { command = try RemoraCommand.parseAsRoot(arguments) } catch {
                let name = Help.commandName(in: arguments)
                let page = Help.commandPath(in: arguments).first.map { "Run `remora help \($0)` for its usage." }
                return Envelope.fail(name, ControlFailure(.invalidArgs, RemoraCommand.message(for: error), suggestion: page))
            }
            let name = (command as? any WireCommand).map { type(of: $0).displayName } ?? Help.commandName(in: arguments)
            do {
                if var command = command as? any AsyncParsableCommand {
                    try await command.run()
                } else {
                    var command = command
                    try command.run()
                }
                return 0
            } catch let failure as ControlFailure {
                return Envelope.fail(name, failure)
            } catch let error as ValidationError {
                return Envelope.fail(name, ControlFailure(.invalidArgs, error.message))
            } catch {
                return Envelope.fail(name, ControlFailure(.internal, error.localizedDescription))
            }
        }
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        interrupt.setEventHandler { task.cancel() }
        interrupt.resume()
        let code = await task.value
        interrupt.cancel()
        Darwin.exit(code)
    }
}

struct RemoraCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: AppIdentity.current.commandName,
        abstract: "Computer use for remote machines (Windows, macOS, Linux) over RDP or VNC.",
        subcommands: [
            HelpCommand.self, ConnectionCommand.self, SessionCommand.self, ControlCommand.self, ScreenshotCommand.self, MouseCommand.self,
            KeyboardCommand.self, ClipboardCommand.self, DisplayCommand.self, RecordingCommand.self, SettingsCommand.self, SkillCommand.self,
            VersionCommand.self,
        ])

    func run() { print(Help.page(for: [])!) }
}

/// A group without a subcommand prints its help page.
protocol GroupCommand: ParsableCommand {}
extension GroupCommand {
    func run() { print(Help.page(for: [Self._commandName])!) }
}

struct HelpCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "help", abstract: "Print help for a command.")
    @Argument var topic: [String] = []
    func run() throws {
        guard let page = Help.page(for: topic) else { throw ControlFailure(.invalidArgs, "Unknown help topic '\(topic.joined(separator: " "))'.") }
        print(page)
    }
}

struct VersionCommand: ParsableCommand, WireCommand {
    static let configuration = CommandConfiguration(commandName: "version", abstract: "Print the Remora version.")
    static let wireName = "version"
    func run() {
        let version = Bundle(url: AppIdentity.current.app)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        Envelope.succeed(Self.displayName, .object(["version": version.map(ControlValue.string) ?? .null]))
    }
}

/// What a successful command changed, which decides the disposition its envelope reports.
enum Effect {
    case none, local, remote

    var disposition: Disposition? {
        switch self {
        case .none: nil
        case .local: .deliveredVerified
        case .remote: .deliveredUnverified
        }
    }
}

/// A command that the app runs. `wireName` is its request command, such as mouse.click.
protocol WireCommand {
    static var wireName: String { get }
}

extension WireCommand {
    /// The envelope's command, such as "mouse click".
    static var displayName: String { wireName.replacing(".", with: " ") }
}

struct AppOptions: ParsableArguments {
    @Option(help: "Command deadline in milliseconds.") var timeout: Int?

    /// The deadline in seconds, from --timeout or the command's default.
    func seconds(default milliseconds: Int) throws -> Double {
        let value = timeout ?? milliseconds
        guard (1...86_400_000).contains(value) else { throw ControlFailure(.invalidArgs, "--timeout takes 1 to 86400000 milliseconds.") }
        return Double(value) / 1000
    }
}

extension WireCommand {
    /// Sends the request to the app and prints its envelope. A command that reads stdin passes the deadline it started, so both share it.
    @MainActor func send(
        _ arguments: [String: ControlValue], options: AppOptions, effect: Effect, defaultTimeout: Int = 10_000, deadline: ContinuousClock.Instant? = nil
    ) async throws {
        let budget = try options.seconds(default: defaultTimeout)
        let seconds = deadline.map { max(0, ContinuousClock.now.duration(to: $0) / .seconds(1)) } ?? budget
        let request = ControlRequest(command: Self.wireName, timeout: seconds, arguments: arguments)
        switch try await ApplicationClient().request(request, isMutation: effect != .none, timeout: seconds + 1) {
        case .success(let value): Envelope.succeed(Self.displayName, value, disposition: effect.disposition)
        case .failure(let failure):
            guard failure.disposition == nil else { throw failure }
            // A failure that refused the command changed nothing. Any other failure of a command with an effect may have taken effect.
            let refused: Set<ControlFailure.Code> = [
                .invalidArgs, .sessionNotFound, .connectionNotFound, .displayNotFound, .controlRequired, .controlHeld, .controlNotFound, .policyDenied,
                .staleScreenshot, .appUnresponsive, .cancelled,
            ]
            throw failure.with(effect == .none || refused.contains(failure.code) ? .notDelivered : .deliveryUncertain)
        }
    }

    /// The deadline for a command that reads stdin before it sends.
    func deadline(_ options: AppOptions, default milliseconds: Int = 10_000) throws -> ContinuousClock.Instant {
        .now + .seconds(try options.seconds(default: milliseconds))
    }
}

/// Every command prints one compact JSON envelope on stdout.
enum Envelope {
    static let version = "1.0"

    static func succeed(_ command: String, _ data: ControlValue, disposition: Disposition? = nil) {
        var fields: [String: ControlValue] = ["version": .string(version), "ok": .bool(true), "command": .string(command), "data": data]
        if let disposition { fields["disposition"] = value(disposition) }
        write(.object(fields))
    }

    /// Prints the failure and returns its exit code.
    static func fail(_ command: String, _ failure: ControlFailure) -> Int32 {
        var details: [String: ControlValue] = if case .object(let fields) = failure.details { fields } else { [:] }
        if let kind = failure.kind { details["kind"] = .string(kind) }
        let suggestion = failure.suggestion.replacing("`remora ", with: "`\(AppIdentity.current.commandName) ")
        let error: [String: ControlValue] = [
            "code": .string(failure.code.rawValue), "message": .string(failure.message), "suggestion": .string(suggestion),
            "disposition": value(failure.disposition ?? .notDelivered), "details": .object(details),
        ]
        write(.object(["version": .string(version), "ok": .bool(false), "command": .string(command), "error": .object(error)]))
        return failure.code.exitCode
    }

    private static func value(_ disposition: Disposition) -> ControlValue {
        .object(["delivery": .string(disposition.delivery.rawValue), "retry": .string(disposition.retry.rawValue)])
    }

    private static func write(_ value: ControlValue) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else {
            FileHandle.standardError.write(Data("Could not encode the command result.\n".utf8))
            Darwin.exit(1)
        }
        FileHandle.standardOutput.write(data + Data([10]))
    }
}

/// Reads piped text. A terminal fails at once, because a command that waits for typed input looks hung to an agent.
func readPipedInput(until deadline: ContinuousClock.Instant) async throws -> Data {
    guard isatty(STDIN_FILENO) == 0 else { throw ControlFailure(.invalidArgs, "Pipe the input on stdin.") }
    return try await StandardInput.read(until: deadline)
}

func readPipedText(until deadline: ContinuousClock.Instant) async throws -> String {
    guard let text = String(data: try await readPipedInput(until: deadline), encoding: .utf8), !text.utf8.contains(0) else {
        throw ControlFailure(.invalidArgs, "Stdin must be UTF-8 text without NUL bytes.")
    }
    return text
}

func readPassword(until deadline: ContinuousClock.Instant) async throws -> String {
    try PasswordInput.decode(try await readPipedInput(until: deadline))
}

/// An --output path, absolute, from the caller's folder, with ~ expanded.
func outputPath(_ path: String) throws -> String {
    guard path != "-" else { throw ControlFailure(.invalidArgs, "--output takes a file path. Remora no longer writes images to stdout.") }
    return URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
}

/// An x,y point as integer pixels.
func point(_ text: String, _ flag: String) throws -> ControlValue {
    let parts = text.split(separator: ",", omittingEmptySubsequences: false)
    guard parts.count == 2, let x = Int(parts[0].trimmingCharacters(in: .whitespaces)), let y = Int(parts[1].trimmingCharacters(in: .whitespaces)) else {
        throw ControlFailure(.invalidArgs, "\(flag) takes x,y integer pixels, such as 120,340.")
    }
    return .array([.number(Double(x)), .number(Double(y))])
}

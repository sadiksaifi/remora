import ArgumentParser
import Foundation
import RemoraControl

// Help pages live in Help.swift. ArgumentParser's own help text is never shown, so arguments carry only their value names.

private func id(_ name: String) -> ArgumentHelp { ArgumentHelp(valueName: name) }

private func optional(_ fields: [(String, String?)]) -> [String: ControlValue] {
    var result: [String: ControlValue] = [:]
    for (key, value) in fields { if let value { result[key] = .string(value) } }
    return result
}

// MARK: connection

struct ConnectionCommand: GroupCommand {
    static let configuration = CommandConfiguration(
        commandName: "connection", abstract: "List, create, update, and remove connections.",
        subcommands: [List.self, Get.self, Create.self, Update.self, Remove.self])

    struct Fields: ParsableArguments {
        @Option var host: String?
        @Option var name: String?
        @Option var kind: String?
        @Option var port: Int?
        @Option var username: String?
        @Option var domain: String?
        @Option var resolution: String?
        @Option var vncMode: String?
        @Flag var passwordStdin = false

        func arguments(until deadline: ContinuousClock.Instant) async throws -> [String: ControlValue] {
            var result = optional([
                ("host", host), ("name", name), ("kind", kind), ("username", username), ("domain", domain), ("resolution", resolution), ("vnc_mode", vncMode),
            ])
            if let port { result["port"] = .number(Double(port)) }
            if passwordStdin { result["password"] = .string(try await readPassword(until: deadline)) }
            return result
        }
    }

    struct List: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "List connections.")
        static let wireName = "connection.list"
        @OptionGroup var options: AppOptions
        @Option var search: String?
        @MainActor func run() async throws { try await send(optional([("search", search)]), options: options, effect: .none) }
    }
    struct Get: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Get a connection.")
        static let wireName = "connection.get"
        @OptionGroup var options: AppOptions
        @Argument(help: id("connection-id")) var connection: String
        @MainActor func run() async throws { try await send(["connection": .string(connection)], options: options, effect: .none) }
    }
    struct Create: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Create a connection.")
        static let wireName = "connection.create"
        @OptionGroup var options: AppOptions
        @OptionGroup var fields: Fields
        @MainActor func run() async throws {
            let deadline = try deadline(options)
            try await send(try await fields.arguments(until: deadline), options: options, effect: .local, deadline: deadline)
        }
    }
    struct Update: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Update a connection.")
        static let wireName = "connection.update"
        @OptionGroup var options: AppOptions
        @Argument(help: id("connection-id")) var connection: String
        @OptionGroup var fields: Fields
        @Flag var clearPassword = false
        @MainActor func run() async throws {
            let deadline = try deadline(options)
            var arguments = try await fields.arguments(until: deadline)
            arguments["connection"] = .string(connection)
            if clearPassword { arguments["clear_password"] = .bool(true) }
            try await send(arguments, options: options, effect: .local, deadline: deadline)
        }
    }
    struct Remove: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Remove a connection and its saved password.")
        static let wireName = "connection.remove"
        @OptionGroup var options: AppOptions
        @Argument(help: id("connection-id")) var connection: String
        @MainActor func run() async throws { try await send(["connection": .string(connection)], options: options, effect: .local) }
    }
}

// MARK: session

struct SessionCommand: GroupCommand {
    static let configuration = CommandConfiguration(
        commandName: "session", abstract: "Start, show, list, and end sessions, and wait for their events.",
        subcommands: [Start.self, Show.self, Status.self, Wait.self, List.self, End.self])

    struct Start: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Connect and wait for the first picture, or reuse the open session.")
        static let wireName = "session.start"
        @OptionGroup var options: AppOptions
        @Argument(help: id("connection-id")) var connection: String
        @Flag var background = false
        @Flag var noWait = false
        @Option var resolution: String?
        @Option var challenge: String?
        @Option var trustCertificate: String?
        @Option var username: String?
        @Option var domain: String?
        @Flag var passwordStdin = false
        @Flag var remember = false
        @MainActor func run() async throws {
            let deadline = try deadline(options, default: 45_000)
            var arguments = optional([
                ("connection", connection), ("resolution", resolution), ("challenge", challenge), ("trust_certificate", trustCertificate),
                ("username", username), ("domain", domain),
            ])
            if background { arguments["background"] = .bool(true) }
            if noWait { arguments["no_wait"] = .bool(true) }
            if remember { arguments["remember"] = .bool(true) }
            if passwordStdin { arguments["password"] = .string(try await readPassword(until: deadline)) }
            try await send(arguments, options: options, effect: .local, defaultTimeout: 45_000, deadline: deadline)
        }
    }
    struct Show: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Select the session's tab and bring Remora to the front.")
        static let wireName = "session.show"
        @OptionGroup var options: AppOptions
        @Argument(help: id("connection-id")) var connection: String
        @MainActor func run() async throws { try await send(["connection": .string(connection)], options: options, effect: .local) }
    }
    struct Status: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Get the session's state, challenge, displays, frame, input features, and control.")
        static let wireName = "session.status"
        @OptionGroup var options: AppOptions
        @Argument(help: id("connection-id")) var connection: String
        @MainActor func run() async throws { try await send(["connection": .string(connection)], options: options, effect: .none) }
    }
    struct Wait: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Wait for a session event.")
        static let wireName = "session.wait"
        @OptionGroup var options: AppOptions
        @Argument(help: id("connection-id")) var connection: String
        @Option var event: String
        @Option var after: String?
        @MainActor func run() async throws {
            try await send(optional([("connection", connection), ("event", event), ("after", after)]), options: options, effect: .none)
        }
    }
    struct List: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "List open sessions.")
        static let wireName = "session.list"
        @OptionGroup var options: AppOptions
        @MainActor func run() async throws { try await send([:], options: options, effect: .none) }
    }
    struct End: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Disconnect and close the tab or window.")
        static let wireName = "session.end"
        @OptionGroup var options: AppOptions
        @Argument(help: id("control-id")) var control: String
        @Flag var keepTab = false
        @MainActor func run() async throws {
            try await send(["control": .string(control), "keep_tab": .bool(keepTab)], options: options, effect: .local)
        }
    }
}

// MARK: control

struct ControlCommand: GroupCommand {
    static let configuration = CommandConfiguration(
        commandName: "control", abstract: "Start, wait for, and stop control of a session.", subcommands: [Start.self, Wait.self, Stop.self])

    struct Start: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Take control of a session and get a control ID.")
        static let wireName = "control.start"
        @OptionGroup var options: AppOptions
        @Argument(help: id("connection-id")) var connection: String
        @Option var client: String
        @MainActor func run() async throws {
            try await send(["connection": .string(connection), "client": .string(client)], options: options, effect: .local)
        }
    }
    struct Wait: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Wait until the person at the Mac gives your control back.")
        static let wireName = "control.wait"
        @OptionGroup var options: AppOptions
        @Argument(help: id("control-id")) var control: String
        @MainActor func run() async throws { try await send(["control": .string(control)], options: options, effect: .none) }
    }
    struct Stop: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Give control back to the person at the Mac.")
        static let wireName = "control.stop"
        @OptionGroup var options: AppOptions
        @Argument(help: id("control-id")) var control: String
        @MainActor func run() async throws { try await send(["control": .string(control)], options: options, effect: .local) }
    }
}

// MARK: screenshot

struct ScreenshotCommand: AsyncParsableCommand, WireCommand {
    static let configuration = CommandConfiguration(commandName: "screenshot", abstract: "Take a screenshot of a remote session.")
    static let wireName = "screenshot"
    @OptionGroup var options: AppOptions
    @Argument(help: id("connection-id")) var connection: String
    @Option var output: String?
    @Option var region: String?
    @Option var maxSize: String?
    @MainActor func run() async throws {
        let arguments = optional([("connection", connection), ("output", try output.map(outputPath)), ("region", region), ("max_size", maxSize)])
        try await send(arguments, options: options, effect: .none)
    }
}

// MARK: mouse

/// The options every mouse and keyboard command shares.
struct ActionOptions: ParsableArguments {
    @Flag var screenshot = false
    @Option var maxSize: String?

    func adding(to arguments: [String: ControlValue]) -> [String: ControlValue] {
        var arguments = arguments
        if screenshot { arguments["screenshot"] = .bool(true) }
        if let maxSize { arguments["max_size"] = .string(maxSize) }
        return arguments
    }
}

struct MouseCommand: GroupCommand {
    static let configuration = CommandConfiguration(
        commandName: "mouse", abstract: "Move, click, scroll, and drag the remote pointer.", subcommands: [Move.self, Click.self, Scroll.self, Drag.self])

    struct Move: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Move the pointer.")
        static let wireName = "mouse.move"
        @OptionGroup var options: AppOptions
        @OptionGroup var action: ActionOptions
        @Argument(help: id("control-id")) var control: String
        @Option var xy: String
        @Option var image: String?
        @MainActor func run() async throws {
            var arguments: [String: ControlValue] = ["control": .string(control), "xy": try point(xy, "--xy")]
            if let image { arguments["image"] = .string(image) }
            try await send(action.adding(to: arguments), options: options, effect: .remote)
        }
    }
    struct Click: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Click at a point.")
        static let wireName = "mouse.click"
        @OptionGroup var options: AppOptions
        @OptionGroup var action: ActionOptions
        @Argument(help: id("control-id")) var control: String
        @Option var xy: String
        @Option var button: String?
        @Option var count: Int?
        @Option var modifiers: [String] = []
        @Option var image: String?
        @MainActor func run() async throws {
            var arguments: [String: ControlValue] = ["control": .string(control), "xy": try point(xy, "--xy")]
            arguments.merge(optional([("button", button), ("image", image)])) { _, new in new }
            if let count { arguments["count"] = .number(Double(count)) }
            if !modifiers.isEmpty { arguments["modifiers"] = .array(modifiers.map(ControlValue.string)) }
            try await send(action.adding(to: arguments), options: options, effect: .remote)
        }
    }
    struct Scroll: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Scroll at a point.")
        static let wireName = "mouse.scroll"
        @OptionGroup var options: AppOptions
        @OptionGroup var action: ActionOptions
        @Argument(help: id("control-id")) var control: String
        @Option var xy: String
        @Option(parsing: .unconditional) var dx: Int?
        @Option(parsing: .unconditional) var dy: Int?
        @Option var modifiers: [String] = []
        @Option var image: String?
        @MainActor func run() async throws {
            var arguments: [String: ControlValue] = ["control": .string(control), "xy": try point(xy, "--xy")]
            if let dx { arguments["dx"] = .number(Double(dx)) }
            if let dy { arguments["dy"] = .number(Double(dy)) }
            if !modifiers.isEmpty { arguments["modifiers"] = .array(modifiers.map(ControlValue.string)) }
            if let image { arguments["image"] = .string(image) }
            try await send(action.adding(to: arguments), options: options, effect: .remote)
        }
    }
    struct Drag: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Drag from one point to another.")
        static let wireName = "mouse.drag"
        @OptionGroup var options: AppOptions
        @OptionGroup var action: ActionOptions
        @Argument(help: id("control-id")) var control: String
        @Option var fromXy: String
        @Option var toXy: String
        @Option var button: String?
        @Option var duration: Int?
        @Option var dropDelay: Int?
        @Option var modifiers: [String] = []
        @Option var image: String?
        @MainActor func run() async throws {
            var arguments: [String: ControlValue] = [
                "control": .string(control), "from": try point(fromXy, "--from-xy"), "to": try point(toXy, "--to-xy"),
            ]
            arguments.merge(optional([("button", button), ("image", image)])) { _, new in new }
            if let duration { arguments["duration_ms"] = .number(Double(duration)) }
            if let dropDelay { arguments["drop_delay_ms"] = .number(Double(dropDelay)) }
            if !modifiers.isEmpty { arguments["modifiers"] = .array(modifiers.map(ControlValue.string)) }
            try await send(action.adding(to: arguments), options: options, effect: .remote, defaultTimeout: 60_000)
        }
    }
}

// MARK: keyboard

struct KeyboardCommand: GroupCommand {
    static let configuration = CommandConfiguration(
        commandName: "keyboard", abstract: "Send text and keys to a remote session.", subcommands: [Text.self, Key.self])

    struct Text: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Type text.")
        static let wireName = "keyboard.text"
        @OptionGroup var options: AppOptions
        @OptionGroup var action: ActionOptions
        @Argument(help: id("control-id")) var control: String
        @Argument(help: id("text")) var text: String?
        @Flag var stdin = false
        @MainActor func run() async throws {
            let deadline = try deadline(options, default: 60_000)
            guard (text == nil) == stdin else { throw ControlFailure(.invalidArgs, "Give the text either as an argument or with --stdin.") }
            let value: String
            if let text { value = text } else { value = try await readPipedText(until: deadline) }
            try await send(
                action.adding(to: ["control": .string(control), "text": .string(value), "secret": .bool(stdin)]), options: options, effect: .remote,
                defaultTimeout: 60_000, deadline: deadline)
        }
    }
    struct Key: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Send a key or combo, such as return or ctrl+s.")
        static let wireName = "keyboard.key"
        @OptionGroup var options: AppOptions
        @OptionGroup var action: ActionOptions
        @Argument(help: id("control-id")) var control: String
        @Argument(help: id("combo")) var combo: String
        @Flag var force = false
        @MainActor func run() async throws {
            try await send(
                action.adding(to: ["control": .string(control), "key": .string(combo), "force": .bool(force)]), options: options, effect: .remote)
        }
    }
}

// MARK: clipboard

struct ClipboardCommand: GroupCommand {
    static let configuration = CommandConfiguration(
        commandName: "clipboard", abstract: "Get, set, and clear the remote clipboard.", subcommands: [Get.self, Set.self, Clear.self])

    struct Get: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Get the remote clipboard text.")
        static let wireName = "clipboard.get"
        @OptionGroup var options: AppOptions
        @Argument(help: id("connection-id")) var connection: String
        @MainActor func run() async throws { try await send(["connection": .string(connection)], options: options, effect: .none) }
    }
    struct Set: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Set the remote clipboard text.")
        static let wireName = "clipboard.set"
        @OptionGroup var options: AppOptions
        @Argument(help: id("control-id")) var control: String
        @Argument(help: id("text")) var text: String?
        @Flag var stdin = false
        @MainActor func run() async throws {
            let deadline = try deadline(options)
            guard (text == nil) == stdin else { throw ControlFailure(.invalidArgs, "Give the text either as an argument or with --stdin.") }
            let value: String
            if let text { value = text } else { value = try await readPipedText(until: deadline) }
            try await send(
                ["control": .string(control), "text": .string(value), "secret": .bool(stdin)], options: options, effect: .remote, deadline: deadline)
        }
    }
    struct Clear: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Clear the remote clipboard.")
        static let wireName = "clipboard.clear"
        @OptionGroup var options: AppOptions
        @Argument(help: id("control-id")) var control: String
        @MainActor func run() async throws { try await send(["control": .string(control)], options: options, effect: .remote) }
    }
}

// MARK: display

struct DisplayCommand: GroupCommand {
    static let configuration = CommandConfiguration(
        commandName: "display", abstract: "List, focus, and resize remote displays.", subcommands: [List.self, Focus.self, Resize.self])

    struct List: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "List the session's displays.")
        static let wireName = "display.list"
        @OptionGroup var options: AppOptions
        @Argument(help: id("connection-id")) var connection: String
        @MainActor func run() async throws { try await send(["connection": .string(connection)], options: options, effect: .none) }
    }
    struct Focus: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Choose the display that screenshots and input use.")
        static let wireName = "display.focus"
        @OptionGroup var options: AppOptions
        @Argument(help: id("control-id")) var control: String
        @Argument(help: id("display-id")) var display: String
        @MainActor func run() async throws {
            guard let number = UInt32(display) else { throw ControlFailure(.invalidArgs, "<display-id> must be an ID from `remora display list`.") }
            try await send(["control": .string(control), "display": .number(Double(number))], options: options, effect: .remote)
        }
    }
    struct Resize: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Change the remote resolution.")
        static let wireName = "display.resize"
        @OptionGroup var options: AppOptions
        @Argument(help: id("control-id")) var control: String
        @Argument(help: id("WxH")) var resolution: String
        @MainActor func run() async throws {
            try await send(["control": .string(control), "resolution": .string(resolution)], options: options, effect: .remote)
        }
    }
}

// MARK: recording

struct RecordingCommand: GroupCommand {
    static let configuration = CommandConfiguration(
        commandName: "recording", abstract: "Start, stop, and check a screen recording of a session.", subcommands: [Start.self, Status.self, Stop.self])

    struct Start: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Start recording.")
        static let wireName = "recording.start"
        @OptionGroup var options: AppOptions
        @Argument(help: id("connection-id")) var connection: String
        @Option var output: String?
        @MainActor func run() async throws {
            try await send(optional([("connection", connection), ("output", try output.map(outputPath))]), options: options, effect: .local)
        }
    }
    struct Status: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Get the recording's state, path, and elapsed time.")
        static let wireName = "recording.status"
        @OptionGroup var options: AppOptions
        @Argument(help: id("connection-id")) var connection: String
        @MainActor func run() async throws { try await send(["connection": .string(connection)], options: options, effect: .none) }
    }
    struct Stop: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Stop recording and finish the file.")
        static let wireName = "recording.stop"
        @OptionGroup var options: AppOptions
        @Argument(help: id("connection-id")) var connection: String
        @MainActor func run() async throws { try await send(["connection": .string(connection)], options: options, effect: .local) }
    }
}

// MARK: settings

struct SettingsCommand: GroupCommand {
    static let configuration = CommandConfiguration(
        commandName: "settings", abstract: "Get, set, and reset Remora settings.", subcommands: [Get.self, Set.self, Reset.self])

    struct Get: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Get one setting, or all of them.")
        static let wireName = "settings.get"
        @OptionGroup var options: AppOptions
        @Argument(help: id("key")) var key: String?
        @MainActor func run() async throws { try await send(optional([("key", key)]), options: options, effect: .none) }
    }
    struct Set: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Set a setting.")
        static let wireName = "settings.set"
        @OptionGroup var options: AppOptions
        @Argument(help: id("key")) var key: String
        @Argument(help: id("value")) var value: String
        @MainActor func run() async throws { try await send(["key": .string(key), "value": .string(value)], options: options, effect: .local) }
    }
    struct Reset: AsyncParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Reset one setting, or all of them.")
        static let wireName = "settings.reset"
        @OptionGroup var options: AppOptions
        @Argument(help: id("key")) var key: String?
        @MainActor func run() async throws { try await send(optional([("key", key)]), options: options, effect: .local) }
    }
}

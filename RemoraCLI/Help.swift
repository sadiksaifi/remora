import ArgumentParser
import Foundation
import RemoraControl

/// Hand-written help pages. Agents learn the CLI from them, so each page says what the parser alone cannot.
/// `HelpCheck` fails the build when a page drifts from the parser.
enum Help {
    /// The topic a help request names, or nil when the arguments are a command.
    /// `remora`, `remora help <topic>`, `<topic> --help`, `<topic> -h` and `<group> help` all ask for help.
    static func topic(in arguments: [String]) -> [String]? {
        if arguments.isEmpty { return [] }
        if arguments[0] == "help" { return Array(arguments.dropFirst()) }
        if arguments.count == 2, arguments[1] == "help", groups.contains(arguments[0]) { return [arguments[0]] }
        // After --, a word such as --help is a value, such as text to type.
        let options = arguments.prefix { $0 != "--" }
        guard options.contains("--help") || options.contains("-h") else { return nil }
        return commandPath(in: options.filter { $0 != "--help" && $0 != "-h" })
    }

    /// The page for a topic: the root, a group, or a group's subcommand, which shares its group's page.
    static func page(for topic: [String]) -> String? {
        let text: String?
        switch topic.count {
        case 0: text = pages[""]
        case 1: text = pages[topic[0]]
        case 2 where subcommands(of: topic[0]).contains(topic[1]): text = pages[topic[0]]
        default: text = nil
        }
        return text.map(named)
    }

    /// The envelope's command for arguments that did not parse: the group and subcommand they name, or "remora".
    static func commandName(in arguments: [String]) -> String {
        let path = commandPath(in: arguments)
        return path.isEmpty ? "remora" : path.joined(separator: " ")
    }

    /// The leading words that name a command, such as ["mouse", "click"].
    static func commandPath(in arguments: [String]) -> [String] {
        guard let group = arguments.first, pages[group] != nil else { return [] }
        if arguments.count > 1, subcommands(of: group).contains(arguments[1]) { return [group, arguments[1]] }
        return [group]
    }

    private static let groups: Set<String> = Set(RemoraCommand.configuration.subcommands.map { $0._commandName })

    static func subcommands(of group: String) -> [String] {
        RemoraCommand.configuration.subcommands.first { $0._commandName == group }?.configuration.subcommands.map { $0._commandName } ?? []
    }

    /// Remora Dev's helper names itself in every usage line and command, so an agent never reaches the production app.
    private static func named(_ text: String) -> String {
        text.replacing("remora ", with: "\(AppIdentity.current.commandName) ")
    }

    /// Words joined with ", " and wrapped at 80 columns with a two-space indent.
    private static func wrapped(_ words: [String]) -> String {
        var lines: [String] = []
        var line = " "
        for (index, word) in words.enumerated() {
            let item = word + (index == words.count - 1 ? "" : ",")
            if line.count + 1 + item.count > 80 {
                lines.append(line)
                line = " "
            }
            line += " " + item
        }
        lines.append(line)
        return lines.joined(separator: "\n")
    }

    /// Every page by topic. "" is the root page.
    static let pages: [String: String] = [
        "": """
        Computer use for remote machines (Windows, macOS, Linux) over RDP or VNC.

        Usage:
          remora <command> [<subcommand>] [arguments] [options]
          remora help [<command> [<subcommand>]]

        Commands:
          connection   List, create, update, and remove connections.
          session      Start, show, list, and end sessions, and wait for their events.
          control      Start, wait for, and stop control of a session.
          screenshot   Take a screenshot of a remote session.
          mouse        Move, click, scroll, and drag the remote pointer.
          keyboard     Send text and keys to a remote session.
          clipboard    Get, set, and clear the remote clipboard.
          display      List, focus, and resize remote displays.
          recording    Start, stop, and check a screen recording of a session.
          settings     Get, set, and reset Remora settings.
          skill        Install and uninstall the Remora skill.
          version      Print the Remora version.

        Every command prints one JSON line. On failure, error.code names the case,
        error.suggestion says what to do next, and error.disposition.retry says whether
        the same command is safe to send again.

        A typical task:
          remora connection list
          remora session start <connection-id> --background
          remora control start <connection-id> --client <name>
          remora screenshot <connection-id>
          remora mouse click <control-id> --xy <x,y> --image <image-id> --screenshot
          remora control stop <control-id>
        """,
        "connection": """
        List, create, update, and remove connections.

        Usage:
          remora connection list    [--search <text>]
          remora connection get     <connection-id>
          remora connection create  --host <host> [--name <name>] [--kind <rdp|vnc>] [--port <port>]
                                    [--username <name>] [--domain <domain>] [--resolution <fit|WxH>]
                                    [--vnc-mode <standard|apple>] [--password-stdin]
          remora connection update  <connection-id> [--host <host>] [--name <name>] [--kind <rdp|vnc>]
                                    [--port <port>] [--username <name>] [--domain <domain>]
                                    [--resolution <fit|WxH>] [--vnc-mode <standard|apple>]
                                    [--password-stdin | --clear-password]
          remora connection remove  <connection-id>

        Subcommands:
          list     List connections.
          get      Get a connection.
          create   Create a connection.
          update   Update a connection.
          remove   Remove a connection and its saved password.

        Arguments:
          <connection-id>              ID from `remora connection list`.

        Options:
          --search <text>              Filter by name, host, or username.
          --host <host>                Hostname or IP address. Required by create.
          --name <name>                Display name. Defaults to the host.
          --kind <rdp|vnc>             Protocol. (default: rdp)
          --port <port>                1 to 65535. (default: 3389 for RDP, 5900 for VNC)
          --username <name>            Account username.
          --domain <domain>            Account domain. RDP only.
          --resolution <fit|WxH>       Remote resolution. WxH is 200 to 8192 pixels per side, with
                                       an even width. VNC starts at the server's size. (default: fit)
          --vnc-mode <standard|apple>  apple uses Apple Screen Sharing's encrypted connection.
                                       Macs only. (default: standard)
          --password-stdin             Read the password from stdin and save it in Keychain.
          --clear-password             Remove the saved password.
          --timeout <ms>               Command deadline. (default: 10000)

        Changes take effect at the next `remora session start`.
        """,
        "session": """
        Start, show, list, and end sessions, and wait for their events.

        Usage:
          remora session start   <connection-id> [--background] [--no-wait] [--resolution <fit|WxH>]
          remora session start   <connection-id> --challenge <challenge-id>
                                 (--trust-certificate <fingerprint> |
                                  [--username <name>] [--domain <domain>] --password-stdin [--remember])
          remora session show    <connection-id>
          remora session status  <connection-id>
          remora session wait    <connection-id> --event <event> [--after <frame>]
          remora session list
          remora session end     <control-id> [--keep-tab]

        Subcommands:
          start    Connect and wait for the first picture, or reuse the open session.
          show     Select the session's tab and bring Remora to the front.
          status   Get the session's state, challenge, displays, frame, input features, and control.
          wait     Wait for a session event.
          list     List open sessions.
          end      Disconnect and close the tab.

        Arguments:
          <connection-id>                    ID from `remora connection list`.
          <control-id>                       ID from `remora control start`.

        Options:
          --background                       Leave Remora's window and selected tab as they are.
          --no-wait                          Return without waiting for the first picture.
          --resolution <fit|WxH>             Remote resolution for this session. VNC starts at the
                                             server's size.
          --challenge <challenge-id>         Answer this certificate or credentials challenge.
          --trust-certificate <fingerprint>  Trust the server certificate with this fingerprint.
          --username <name>                  Username to send.
          --domain <domain>                  Domain to send. RDP only.
          --password-stdin                   Read the password from stdin.
          --remember                         Save the answer for later sessions.
          --event <event>                    connected, disconnected, frame, or recording-finished.
          --after <frame>                    With --event frame, wait for a frame newer than this one.
          --keep-tab                         Disconnect and keep the tab open.
          --timeout <ms>                     Command deadline. (default: 10000; 45000 for start)

        When the server presents a certificate or asks for credentials, `session start`
        fails with a challenge, and `session status` shows it. Ask the user before you
        trust a certificate or send a password. A start or answer that waits fails after a
        wrong password with a new challenge whose reason is "rejected".

        End a session only when your `session start` returned "reused": false. An answer to
        a challenge reports the same "reused" as the start that led to the challenge.
        """,
        "control": """
        Start, wait for, and stop control of a session.

        Usage:
          remora control start  <connection-id> --client <name>
          remora control wait   <control-id>
          remora control stop   <control-id>

        Subcommands:
          start    Take control of a session and get a control ID.
          wait     Wait until the person at the Mac gives your control back.
          stop     Give control back to the person at the Mac.

        Arguments:
          <connection-id>   ID from `remora connection list`.
          <control-id>      ID from `remora control start`.

        Options:
          --client <name>   Your name, shown to the person at the Mac. Required.
          --timeout <ms>    Command deadline. (default: 10000)

        While you hold control, the person at the Mac can only watch. They can step in:
          Take Over pauses you. Commands fail with kind "taken_over". Run
          `remora control wait <control-id>`, then take a new screenshot.
          Stop Agent Control ends your control. Commands fail with kind "stopped". End the
          task and leave the session open.

        Every command with your control ID renews it. Control ends when the session
        disconnects, or 10 minutes after your last command.
        """,
        "screenshot": """
        Take a screenshot of a remote session.

        Usage:
          remora screenshot <connection-id> [--output <path>] [--region <x,y,w,h>] [--max-size <WxH>]

        Arguments:
          <connection-id>      ID from `remora connection list`.

        Options:
          --output <path>      Save to this unused path. By default Remora keeps the last 32
                               screenshots in a private folder.
          --region <x,y,w,h>   Capture part of the display: x and y from the top-left, then width
                               and height, in display pixels.
          --max-size <WxH>     Shrink the image to fit within WxH. Never enlarges.
          --timeout <ms>       Command deadline. (default: 10000)
        """,
        "mouse": """
        Move, click, scroll, and drag the remote pointer.

        Usage:
          remora mouse move    <control-id> --xy <x,y> [--image <image-id>]
                               [--screenshot [--max-size <WxH>]]
          remora mouse click   <control-id> --xy <x,y> [--button <button>] [--count <1-3>]
                               [--modifiers <key>]... [--image <image-id>]
                               [--screenshot [--max-size <WxH>]]
          remora mouse scroll  <control-id> --xy <x,y> [--dx <n>] [--dy <n>] [--modifiers <key>]...
                               [--image <image-id>] [--screenshot [--max-size <WxH>]]
          remora mouse drag    <control-id> --from-xy <x,y> --to-xy <x,y> [--button <button>]
                               [--duration <ms>] [--drop-delay <ms>] [--modifiers <key>]...
                               [--image <image-id>] [--screenshot [--max-size <WxH>]]

        Subcommands:
          move     Move the pointer.
          click    Click at a point.
          scroll   Scroll at a point.
          drag     Drag from one point to another.

        Arguments:
          <control-id>          ID from `remora control start`.

        Options:
          --xy <x,y>            Point in display pixels from the top-left, or in --image pixels.
          --from-xy <x,y>       Drag start.
          --to-xy <x,y>         Drag end.
          --image <image-id>    Read coordinates as pixels in this screenshot.
          --button <button>     left, right, middle, back, or forward. back and forward are RDP
                                only. (default: left)
          --count <1-3>         Number of clicks. (default: 1)
          --modifiers <key>     Hold ctrl, alt, shift, or meta. Repeat for more than one.
          --dx <n>              Horizontal lines. Positive scrolls right. (default: 0)
          --dy <n>              Vertical lines. Positive scrolls up. (default: -3 when --dx is not
                                given)
          --duration <ms>       Drag duration. (default: 300)
          --drop-delay <ms>     Hold over the drag end before releasing. (default: 500)
          --screenshot          Wait for the screen to settle, then return a new screenshot.
          --max-size <WxH>      Shrink the returned screenshot to fit within WxH.
          --timeout <ms>        Command deadline. (default: 10000; 60000 for drag)

        Success means Remora sent the input. Confirm the effect in a screenshot.
        """,
        "keyboard": """
        Send text and keys to a remote session.

        Usage:
          remora keyboard text  <control-id> (<text> | --stdin) [--screenshot [--max-size <WxH>]]
          remora keyboard key   <control-id> <combo> [--force] [--screenshot [--max-size <WxH>]]

        Subcommands:
          text     Type text.
          key      Send a key or combo, such as return or ctrl+s.

        Arguments:
          <control-id>       ID from `remora control start`.
          <text>             Text to type, up to 12000 characters. A newline presses return.
          <combo>            Modifiers, then one key, joined with +.

        Options:
          --stdin            Read the text from stdin. Use it for secrets.
          --force            Send win+l, ctrl+cmd+q, or cmd+shift+q, which lock or log out the
                             remote session. Ask the user first.
          --screenshot       Wait for the screen to settle, then return a new screenshot.
          --max-size <WxH>   Shrink the returned screenshot to fit within WxH.
          --timeout <ms>     Command deadline. (default: 10000; 60000 for text)

        Keys:
        \(wrapped(KeyNames.keys))

        Modifiers:
        \(wrapped(KeyNames.modifiers.map { $0 == "meta" ? "meta (also cmd, win, super)" : $0 }))

        Success means Remora sent the input. Confirm the effect in a screenshot.
        """,
        "clipboard": """
        Get, set, and clear the remote clipboard.

        Usage:
          remora clipboard get    <connection-id>
          remora clipboard set    <control-id> (<text> | --stdin)
          remora clipboard clear  <control-id>

        Subcommands:
          get      Get the remote clipboard text.
          set      Set the remote clipboard text.
          clear    Clear the remote clipboard.

        Arguments:
          <connection-id>   ID from `remora connection list`.
          <control-id>      ID from `remora control start`.
          <text>            Text to set.

        Options:
          --stdin           Read the text from stdin. Use it for secrets.
          --timeout <ms>    Command deadline. (default: 10000)

        After pasting a secret, clear the clipboard.
        """,
        "display": """
        List, focus, and resize remote displays.

        Usage:
          remora display list    <connection-id>
          remora display focus   <control-id> <display-id>
          remora display resize  <control-id> <WxH>

        Subcommands:
          list     List the session's displays.
          focus    Choose the display that screenshots and input use.
          resize   Change the remote resolution.

        Arguments:
          <connection-id>   ID from `remora connection list`.
          <control-id>      ID from `remora control start`.
          <display-id>      ID from `remora display list`.
          <WxH>             200 to 8192 pixels per side, with an even width.

        Options:
          --timeout <ms>    Command deadline. (default: 10000)

        RDP sessions show one display. Focus works on VNC servers that offer several.
        Resizing works only when the remote server allows it. Apple Screen Sharing and
        many VNC servers refuse. A server that keeps or picks another size fails with
        kind "resize_mismatch" and that size in details.desktop.
        """,
        "recording": """
        Start, stop, and check a screen recording of a session.

        Usage:
          remora recording start   <connection-id> [--output <path>]
          remora recording status  <connection-id>
          remora recording stop    <connection-id>

        Subcommands:
          start    Start recording.
          status   Get the recording's state, path, and elapsed time.
          stop     Stop recording and finish the file.

        Arguments:
          <connection-id>   ID from `remora connection list`.

        Options:
          --output <path>   Save to this unused path. Defaults to the save folder setting.
          --timeout <ms>    Command deadline. (default: 10000)
        """,
        "settings": """
        Get, set, and reset Remora settings.

        Usage:
          remora settings get    [<key>]
          remora settings set    <key> <value>
          remora settings reset  [<key>]

        Subcommands:
          get      Get one setting, or all of them.
          set      Set a setting.
          reset    Reset one setting, or all of them.

        Arguments:
          <key>             Setting name, as `remora settings get` shows it.
          <value>           New value, in the form `remora settings get` shows.

        Options:
          --timeout <ms>    Command deadline. (default: 10000)
        """,
        "skill": """
        Install and uninstall the Remora skill.

        Usage:
          remora skill install    [--agent <agents|claude-code> | --dir <path>] [--replace]
          remora skill uninstall  [--agent <agents|claude-code> | --dir <path>]

        Subcommands:
          install     Link the skill into agents' skills folders.
          uninstall   Remove the links to this app's skill.

        Options:
          --agent <agent>   agents is ~/.agents/skills, shared by Codex, Cursor, OpenCode, and
                            other agents. claude-code is ~/.claude/skills. (default: both)
          --dir <path>      Use this skills folder.
          --replace         Replace a link to another app's skill. Ask the user first.
        """,
        "version": """
        Print the Remora version.

        Usage:
          remora version
        """,
    ]
}

/// The build's drift check, run by project.yml on the built helper: `remora __check-help <skill>`.
/// It fails the build when the skill, a help page or a suggestion names a command or flag the parser does not accept,
/// when a command has no description, or when a page leaves out an argument or option its commands take.
enum HelpCheck {
    static func run(skill path: String) -> Int32 {
        var failures: [String] = []
        func fail(_ message: String) { failures.append("\(path): error: \(message)") }

        guard let skill = try? String(contentsOfFile: path, encoding: .utf8) else {
            print("\(path): error: cannot read the skill.")
            return 1
        }
        let sources =
            [("the skill", skill)] + Help.pages.map { ("the \($0.key.isEmpty ? "root" : $0.key) help page", $0.value) }
            + ControlFailure.suggestions.map { ("the \($0.key) suggestion", $0.value) }
        for (source, text) in sources {
            for match in text.matches(of: /`remora ([^`]*)`/) {
                let words = match.1.split(separator: " ").map { $0.hasPrefix("<") && $0.hasSuffix(">") ? "1" : String($0) }
                // A command named without its arguments, such as `remora session start`, only has to exist.
                let path = Help.commandPath(in: words)
                if !path.isEmpty, path.count == words.count { continue }
                do { _ = try RemoraCommand.parseAsRoot(words) } catch {
                    fail("`remora \(match.1)` in \(source) does not parse: \(RemoraCommand.message(for: error))")
                }
            }
        }

        for group in RemoraCommand.configuration.subcommands {
            if group.configuration.abstract.isEmpty { fail("`remora \(group._commandName)` has no description.") }
            for child in group.configuration.subcommands where child.configuration.abstract.isEmpty {
                fail("`remora \(group._commandName) \(child._commandName)` has no description.")
            }
        }

        // ArgumentParser's own description of the parser names every option and positional each command takes.
        guard let tree = dumpHelp() else {
            fail("cannot read the parser description from --experimental-dump-help.")
            return report(failures)
        }
        for group in tree.subcommands ?? [] where group.commandName != "help" {
            guard let page = Help.pages[group.commandName] else {
                fail("`remora \(group.commandName)` has no help page.")
                continue
            }
            let leaves = group.subcommands.flatMap { $0.isEmpty ? nil : $0 } ?? [group]
            var flags: Set<String> = []
            for leaf in leaves {
                for argument in leaf.arguments ?? [] where argument.shouldDisplay {
                    if argument.kind == "positional" {
                        if !page.contains("<\(argument.valueName ?? "")>") {
                            fail("The \(group.commandName) help page does not show <\(argument.valueName ?? "")>.")
                        }
                    } else if let name = argument.names?.first(where: { $0.kind == "long" })?.name, name != "help" {
                        flags.insert("--\(name)")
                        if !page.contains("--\(name)") { fail("The \(group.commandName) help page does not show --\(name).") }
                    }
                }
            }
            // A backticked command may name another group's flags. The first check parses it.
            for match in page.replacing(/`[^`]*`/, with: "").matches(of: /--[a-z][a-z-]*/) where !flags.contains(String(match.0)) {
                fail("The \(group.commandName) help page names \(match.0), which no \(group.commandName) command takes.")
            }
        }
        return report(failures)
    }

    private static func report(_ failures: [String]) -> Int32 {
        for failure in failures { print(failure) }
        return failures.isEmpty ? 0 : 1
    }

    private struct Command: Decodable {
        var commandName: String
        var subcommands: [Command]?
        var arguments: [Argument]?
    }

    private struct Argument: Decodable {
        struct Name: Decodable {
            var kind: String
            var name: String
        }
        var kind: String
        var names: [Name]?
        var valueName: String?
        var shouldDisplay: Bool
    }

    private static func dumpHelp() -> Command? {
        struct Tool: Decodable { var command: Command }
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--experimental-dump-help"]
        let pipe = Pipe()
        process.standardOutput = pipe
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return try? JSONDecoder().decode(Tool.self, from: data).command
    }
}

import ArgumentParser
import Foundation
import RemoraControl

struct SkillCommand: GroupCommand {
    static let configuration = CommandConfiguration(
        commandName: "skill", abstract: "Install and uninstall the Remora skill.", subcommands: [Install.self, Uninstall.self])

    /// Claude Code reads only its own skills folder. Every other agent reads the shared Agent Skills folder.
    enum Agent: String, ExpressibleByArgument {
        case agents
        case claudeCode = "claude-code"

        var folder: AgentSkill.Folder { self == .claudeCode ? .claudeCode : .agents }
    }

    struct Install: ParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Link the skill into agents' skills folders.")
        static let wireName = "skill.install"
        @OptionGroup var targets: Targets
        @Flag var replace = false
        func run() throws { try targets.apply(.install(replace: replace), command: Self.displayName) }
    }

    struct Uninstall: ParsableCommand, WireCommand {
        static let configuration = CommandConfiguration(abstract: "Remove the links to this app's skill.")
        static let wireName = "skill.uninstall"
        @OptionGroup var targets: Targets
        func run() throws { try targets.apply(.uninstall, command: Self.displayName) }
    }

    struct Targets: ParsableArguments {
        @Option var agent: Agent?
        @Option var dir: String?

        func validate() throws {
            if agent != nil, dir != nil { throw ValidationError("Choose --agent or --dir, not both.") }
        }

        enum Change {
            case install(replace: Bool)
            case uninstall
        }

        /// Changes each link and reports its state. Another app's link is replaced only with `replace`, and a file or folder that isn't
        /// a link is never touched.
        func apply(_ change: Change, command: String) throws {
            let links: [(folder: String, link: CommandLineTool)]
            if let dir {
                links = [("dir", AgentSkill().link(in: URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)))]
            } else {
                links = (agent.map { [$0.folder] } ?? AgentSkill.Folder.allCases).map {
                    ($0 == .claudeCode ? Agent.claudeCode.rawValue : Agent.agents.rawValue, AgentSkill().link(in: $0))
                }
            }
            func report() -> ControlValue {
                .array(
                    links.map {
                        .object(["folder": .string($0.folder), "path": .string($0.link.link.path), "state": .string(Self.state($0.link.state))])
                    })
            }
            let before = links.map(\.link.state)
            /// A failure after one link changed leaves that change in place.
            func partial() -> Disposition { links.map(\.link.state) == before ? .notDelivered : .deliveredUnverified }
            for (_, link) in links {
                do {
                    switch (change, link.state) {
                    case (_, .conflict), (.install(replace: false), .otherLink), (.uninstall, .otherLink), (.uninstall, .notInstalled): break
                    case (.install(let replace), _): try link.install(replacingOtherLink: replace)
                    case (.uninstall, _): try link.uninstall()
                    }
                } catch {
                    throw ControlFailure(
                        .actionFailed, kind: "link_failed", error.localizedDescription,
                        suggestion: (error as? CommandLineTool.Failure)?.recoverySuggestion, details: .object(["links": report()]),
                        disposition: partial())
                }
            }
            if case .install = change {
                let blocked = links.filter { [.otherLink, .conflict].contains($0.link.state) }
                if !blocked.isEmpty {
                    throw ControlFailure(
                        .actionFailed, kind: blocked.contains { $0.link.state == .otherLink } ? "other_link" : "conflict",
                        "Another skill is at \(blocked.map(\.link.displayPath).joined(separator: ", ")). \(AppIdentity.current.name) left it unchanged.",
                        details: .object(["links": report()]), disposition: partial())
                }
            }
            Envelope.succeed(command, .object(["links": report()]), disposition: .deliveredVerified)
        }

        private static func state(_ state: CommandLineTool.State) -> String {
            switch state {
            case .notInstalled: "not_installed"
            case .installed: "installed"
            case .otherCopy: "other_copy"
            case .broken: "broken"
            case .otherLink: "other_link"
            case .conflict: "conflict"
            }
        }
    }
}

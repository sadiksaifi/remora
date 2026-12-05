import Foundation

/// What the menu bar icon shows about agent control across every session. It is tinted while an agent holds
/// any session's input, and names the agent for `SessionNotices.duration` when that agent takes control.
/// A person in control leaves it plain. Resume after Take Over tints it without the name, because the same
/// holder gets its control back.
/// The caller passes the time in and wakes at `deadline` to call `advance(to:)`.
public struct AgentControlBadge: Sendable {
    public struct Session: Sendable, Equatable {
        public let id: UUID
        public let control: SessionControl.State
        /// The control ID of the client that holds control, or nil while nobody does.
        public let owner: UUID?
        public let agent: String
        public init(id: UUID, control: SessionControl.State, owner: UUID?, agent: String) {
            self.id = id
            self.control = control
            self.owner = owner
            self.agent = agent
        }

        var hasAgentInControl: Bool { control == .active && owner != nil }
    }

    public private(set) var isTinted = false
    private var owners: [UUID: UUID] = [:]
    private var announcement: (session: UUID, owner: UUID, agent: String, until: ContinuousClock.Instant)?

    public init() {}

    /// The agent the badge names, or nil while it shows only the icon.
    public var announcedAgent: String? { announcement?.agent }
    /// When the name goes away, or nil while no name shows.
    public var deadline: ContinuousClock.Instant? { announcement?.until }

    /// Names the agent that took control since the last call, or the last of them when several did.
    /// The name goes away early once that agent no longer controls its session.
    public mutating func update(_ sessions: [Session], at now: ContinuousClock.Instant) {
        for session in sessions where session.hasAgentInControl {
            guard let owner = session.owner, owners[session.id] != owner else { continue }
            announcement = (session.id, owner, session.agent, now + SessionNotices.duration)
        }
        owners = Dictionary(sessions.compactMap { session in session.owner.map { (session.id, $0) } }, uniquingKeysWith: { $1 })
        isTinted = sessions.contains { $0.control == .active }
        if let announcement, !sessions.contains(where: { $0.id == announcement.session && $0.owner == announcement.owner && $0.hasAgentInControl }) {
            self.announcement = nil
        }
    }

    /// Takes the name away once its time has passed.
    public mutating func advance(to now: ContinuousClock.Instant) {
        guard let announcement, now >= announcement.until else { return }
        self.announcement = nil
    }
}

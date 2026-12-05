import Foundation

/// What the menu bar icon shows about agent control across every session. It is tinted while an agent holds
/// any session's input, and names the agent for `SessionNotices.duration` when that agent takes control.
/// A person in control leaves it plain. Resume after Take Over tints it without the name, because the person
/// handed control back.
/// The caller passes the time in and wakes at `deadline` to call `advance(to:)`.
public struct AgentControlBadge: Sendable {
    public struct Session: Sendable, Equatable {
        public let id: UUID
        public let control: SessionControl.State
        public let agent: String
        public init(id: UUID, control: SessionControl.State, agent: String) {
            self.id = id
            self.control = control
            self.agent = agent
        }
    }

    public private(set) var isTinted = false
    private var sessions: [UUID: Session] = [:]
    private var announcement: (agent: String, until: ContinuousClock.Instant)?

    public init() {}

    /// The agent the badge names, or nil while it shows only the icon.
    public var announcedAgent: String? { announcement?.agent }
    /// When the name goes away, or nil while no name shows.
    public var deadline: ContinuousClock.Instant? { announcement?.until }

    /// Names the agent that took control since the last call, or the last of them when several did.
    public mutating func update(_ sessions: [Session], at now: ContinuousClock.Instant) {
        for session in sessions where session.control == .active {
            let previous = self.sessions[session.id]
            let tookControl =
                switch previous?.control {
                case nil, .idle: true
                case .active: previous?.agent != session.agent
                case .paused, .stopped: false
                }
            if tookControl { announcement = (session.agent, now + SessionNotices.duration) }
        }
        self.sessions = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        isTinted = sessions.contains { $0.control == .active }
        if !isTinted { announcement = nil }
    }

    /// Takes the name away once its time has passed.
    public mutating func advance(to now: ContinuousClock.Instant) {
        guard let announcement, now >= announcement.until else { return }
        self.announcement = nil
    }
}

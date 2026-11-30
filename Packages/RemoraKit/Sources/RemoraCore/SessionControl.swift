import Foundation

/// Per-session input ownership. One command-line client at a time holds control through a control ID.
/// The person at the Mac can take over or stop it, and only their Resume ends that hold.
/// Handover keeps human forwarding closed until the adapter confirms that canceled agent input has released its held state.
public struct SessionControl: Sendable {
    /// idle: nobody holds control. active: a client holds control. paused: the person took over. stopped: the person stopped agent control.
    public enum State: String, Sendable { case idle, active, paused, stopped }
    public enum EndReason: String, Sendable { case released, stopped, expired, disconnected }
    public enum Refusal: Error, Equatable {
        case userActive, agentStopped, observationRequired, inputBusy, held, unknown
        case ended(EndReason)
    }
    public enum HumanInput: Sendable { case click, key, scroll }
    /// Take Over and Stop come from the person. Release comes from the holder, and expiry from the lease.
    public enum Handover: Sendable { case takeOver, stop, release, expire }
    public enum Source: String, Sendable { case app, cli }
    public enum Event: String, Sendable {
        case started, resumed, stopped, released, expired, disconnected
        case takenOver = "taken_over"
    }
    public struct Owner: Sendable, Equatable {
        public let id: UUID
        public let client: String
        public let since: Date
        public fileprivate(set) var expiresAt: Date
    }
    public struct Change: Sendable, Equatable {
        public let event: Event
        public let source: Source
        public let at: Date
        public init(event: Event, source: Source, at: Date) {
            self.event = event
            self.source = source
            self.at = at
        }
    }
    public struct Counts: Sendable, Equatable {
        public var clicks: Int
        public var keys: Int
        public var scrolls: Int
        public init(clicks: Int = 0, keys: Int = 0, scrolls: Int = 0) {
            self.clicks = clicks
            self.keys = keys
            self.scrolls = scrolls
        }
    }
    public struct Summary: Sendable, Equatable {
        public let counts: Counts
        public let screenChanged: Bool
    }

    /// Control ends this long after the holder's last command.
    public static let lease: TimeInterval = 600

    public private(set) var state: State = .idle
    public private(set) var owner: Owner?
    public private(set) var lastChange: Change?
    public private(set) var observationRequired = false
    public private(set) var counts = Counts()
    public private(set) var lastResume: Summary?
    public private(set) var resumeRevision = 0
    private var handover: State?
    private var pauseFrame: Int?
    /// Recently ended control IDs, so a stale ID reports why it ended.
    private var ended: [(id: UUID, reason: EndReason)] = []

    public init() {}
    public var isTransferring: Bool { handover != nil }
    public var allowsHumanInput: Bool { state != .active && handover == nil }
    public var needsFrames: Bool { state == .active || state == .paused }
    public var canTakeOver: Bool { state == .active && handover == nil }
    public var canResume: Bool { (state == .paused || state == .stopped) && handover == nil }
    public var canStop: Bool { needsFrames && handover == nil }

    /// Gives control to `client` and returns its control ID. Refuses while anyone holds control or a handover runs.
    public mutating func grant(client: String, now: Date) throws -> Owner {
        if handover != nil { throw Refusal.inputBusy }
        switch state {
        case .paused: throw Refusal.userActive
        case .stopped: throw Refusal.agentStopped
        case .active: throw Refusal.held
        case .idle: break
        }
        let owner = Owner(id: UUID(), client: client, since: now, expiresAt: now.addingTimeInterval(Self.lease))
        self.owner = owner
        state = .active
        observationRequired = false
        lastChange = Change(event: .started, source: .cli, at: now)
        return owner
    }

    /// Throws why `id` cannot change the session now, such as its clipboard or displays.
    public func checkChange(_ id: UUID) throws {
        if let refusal = refusal(for: id) { throw refusal }
        if handover == .paused || state == .paused { throw Refusal.userActive }
        if handover != nil { throw Refusal.inputBusy }
    }

    /// Throws why `id` cannot send input now. After Resume, input waits for a new screenshot.
    public func checkInput(_ id: UUID) throws {
        try checkChange(id)
        if observationRequired { throw Refusal.observationRequired }
    }

    /// Why `id` no longer holds control, or nil while it does.
    public func refusal(for id: UUID) -> Refusal? {
        guard owner?.id != id else { return nil }
        return ended.last(where: { $0.id == id }).map { .ended($0.reason) } ?? .unknown
    }

    /// Extends the holder's lease, also while the person holds control, so a caller that waits keeps it.
    public mutating func renew(_ id: UUID, now: Date) {
        guard owner?.id == id else { return }
        owner?.expiresAt = now.addingTimeInterval(Self.lease)
    }

    /// Whether the holder's lease ran out. A lease that runs out during a take over ends the holder and leaves the person's hold.
    public func isExpired(at now: Date) -> Bool {
        guard let owner, handover == nil else { return false }
        return now >= owner.expiresAt
    }

    /// Starts a handover and returns whether held input must drain before `completeHandover()`.
    /// Release and expiry during a take over end the holder at once and leave the person's hold.
    @discardableResult
    public mutating func beginHandover(_ kind: Handover, frame: Int, now: Date) -> Bool {
        guard handover == nil else { return false }
        switch kind {
        case .takeOver:
            guard state == .active else { return false }
            handover = .paused
            lastChange = Change(event: .takenOver, source: .app, at: now)
        case .stop:
            guard canStop else { return false }
            handover = .stopped
            endOwner(.stopped)
            lastChange = Change(event: .stopped, source: .app, at: now)
        case .release, .expire:
            guard owner != nil else { return false }
            let reason: EndReason = kind == .release ? .released : .expired
            endOwner(reason)
            lastChange = Change(event: kind == .release ? .released : .expired, source: kind == .release ? .cli : .app, at: now)
            guard state == .active else { return false }
            handover = .idle
        }
        if state == .active {
            counts = Counts()
            pauseFrame = frame
        }
        return true
    }

    public mutating func completeHandover() {
        guard let handover else { return }
        state = handover
        self.handover = nil
    }

    /// The person's Resume. Control returns to a holder that is still alive, otherwise nobody holds it.
    public mutating func resume(frame: Int, now: Date) -> Summary? {
        guard canResume else { return nil }
        let summary = Summary(counts: counts, screenChanged: frame != pauseFrame)
        lastResume = summary
        resumeRevision += 1
        lastChange = Change(event: .resumed, source: .app, at: now)
        // Resume keeps the holder's expiry, so a holder that went quiet during the take over gets no more time.
        if state == .paused, let owner, now < owner.expiresAt {
            state = .active
            observationRequired = true
        } else {
            if owner != nil { endOwner(.expired) }
            state = .idle
        }
        return summary
    }

    public mutating func record(_ input: HumanInput) {
        guard state == .paused || state == .stopped, allowsHumanInput else { return }
        switch input {
        case .click: counts.clicks += 1
        case .key: counts.keys += 1
        case .scroll: counts.scrolls += 1
        }
    }

    /// The session disconnected or connected again. A pending handover settles, the holder's control ends,
    /// and the person's take over or stop survives, so only Resume ends it.
    public mutating func ended(now: Date) {
        if let handover { state = handover } else if state == .active { state = .idle }
        handover = nil
        if owner != nil {
            endOwner(.disconnected)
            lastChange = Change(event: .disconnected, source: .app, at: now)
        }
    }

    public mutating func observed() {
        if state != .paused && !isTransferring { observationRequired = false }
    }

    public mutating func invalidateObservation() {
        pauseFrame = nil
        if needsFrames { observationRequired = true }
    }

    private mutating func endOwner(_ reason: EndReason) {
        guard let owner else { return }
        ended.append((owner.id, reason))
        if ended.count > 32 { ended.removeFirst() }
        self.owner = nil
    }
}

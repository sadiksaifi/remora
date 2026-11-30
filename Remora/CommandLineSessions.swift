import AppKit
import RemoraControl
import RemoraCore

extension CommandLineController {
    func sessionInfo(_ session: SessionViewController) -> ControlValue {
        let state: String
        var reason: ControlValue = .null
        switch session.state {
        case .connecting: state = "connecting"
        case .awaitingCredentials: state = "awaiting_credentials"
        case .awaitingTrust: state = "awaiting_trust"
        case .connected: state = "connected"
        case .reconnecting: state = "reconnecting"
        case .disconnected(let failure):
            state = "disconnected"
            reason = failure.map { .string($0.description) } ?? .null
        }
        let capabilities = session.isConnected ? session.inputBackend?.inputCapabilities : nil
        return .object([
            "connection_id": .string(session.connection.id.uuidString), "name": .string(session.displayedConnection.name),
            "kind": .string(session.attemptConnection.kind.rawValue), "host": .string(session.attemptConnection.host),
            "port": .number(Double(session.attemptConnection.port)), "state": .string(state), "reason": reason,
            "challenge": challengeInfo(session) ?? .null,
            "desktop": (session.desktopSize ?? session.frameSize).map(size) ?? .null,
            "frame": hasFrame(session) ? .string(frameToken(session)) : .null,
            "displays": displayList(session), "resize_supported": .bool(session.supportsDynamicResize),
            "input": capabilities.map {
                .object([
                    "unicode": .bool($0.contains(.unicode)), "extended_buttons": .bool($0.contains(.extendedButtons)),
                    "horizontal_wheel": .bool($0.contains(.horizontalWheel)),
                ])
            } ?? .null,
            "recording": recordingInfo(session), "started_by": .string(session.startedBy), "control": controlInfo(session.control),
        ])
    }

    func controlInfo(_ control: SessionControl) -> ControlValue {
        let state =
            switch control.state {
            case .idle: "free"
            case .active: "cli"
            case .paused: "taken_over"
            case .stopped: "stopped"
            }
        return .object([
            "state": .string(state), "transferring": .bool(control.isTransferring),
            "client": control.owner.map { .string($0.client) } ?? .null,
            "since": control.owner.map { .string($0.since.ISO8601Format()) } ?? .null,
            "expires_at": control.owner.map { .string($0.expiresAt.ISO8601Format()) } ?? .null,
            "last_change": control.lastChange.map {
                .object(["event": .string($0.event.rawValue), "source": .string($0.source.rawValue), "at": .string($0.at.ISO8601Format())])
            } ?? .null,
            "resume": control.lastResume.map {
                .object([
                    "user_clicks": .number(Double($0.counts.clicks)), "user_keys": .number(Double($0.counts.keys)),
                    "user_scrolls": .number(Double($0.counts.scrolls)), "screen_changed": .bool($0.screenChanged),
                ])
            } ?? .null,
        ])
    }

    func size(_ size: DesktopSize) -> ControlValue { .object(["width": .number(Double(size.width)), "height": .number(Double(size.height))]) }

    /// An opaque frame cursor. It names the attempt, so a cursor from before a reconnect is never compared with the new stream.
    func frameToken(_ session: SessionViewController) -> String { "\(session.attemptID.uuidString):\(session.frameRevision)" }

    func hasFrame(_ session: SessionViewController) -> Bool { session.frameSize != nil && session.frameRevision > 0 && displayIsReady(session) }

    func displayIsReady(_ session: SessionViewController) -> Bool {
        guard let state = session.inputBackend?.displays else { return true }
        return state.displays.isEmpty || state.isReady
    }

    func requireDisplayReady(_ session: SessionViewController) throws {
        guard displayIsReady(session) else {
            throw ControlFailure(.sessionNotReady, kind: "display_not_ready", "The selected display has no complete picture yet.", disposition: .notDelivered)
        }
    }

    /// The session's displays in the order the app shows them. A session with one framebuffer, such as RDP, reports it as display 0.
    private func displayList(_ session: SessionViewController) -> ControlValue {
        func entry(id: UInt32, number: Int, x: Int, y: Int, size: DesktopSize, selected: Bool, pending: Bool) -> ControlValue {
            .object([
                "id": .number(Double(id)), "number": .number(Double(number)),
                "bounds": .object([
                    "x": .number(Double(x)), "y": .number(Double(y)), "width": .number(Double(size.width)), "height": .number(Double(size.height)),
                ]),
                "selected": .bool(selected), "pending": .bool(pending),
            ])
        }
        let state = session.inputBackend?.displays ?? SessionDisplays()
        if state.ordered.isEmpty, let size = session.desktopSize {
            return .array([entry(id: 0, number: 1, x: 0, y: 0, size: size, selected: true, pending: false)])
        }
        return .array(
            state.ordered.enumerated().map { index, display in
                entry(
                    id: display.id, number: index + 1, x: display.x, y: display.y, size: display.size, selected: state.selectedID == display.id,
                    pending: state.pendingID == display.id)
            })
    }

    func challengeInfo(_ session: SessionViewController) -> ControlValue? {
        guard let prompt = session.pendingPrompt else { return nil }
        var fields: [String: ControlValue] = ["challenge_id": .string(prompt.id.uuidString)]
        switch prompt {
        case .credentials(_, let challenge):
            fields["kind"] = .string("credentials_required")
            fields["username"] = .string(session.credentialDraft?.username ?? challenge.username)
            fields["domain"] = .string(session.credentialDraft?.domain ?? challenge.domain)
            fields["fields"] = .array(
                (challenge.fields == .password
                    ? ["password"] : session.attemptConnection.kind == .rdp ? ["username", "domain", "password"] : ["username", "password"]).map(
                        ControlValue.string))
            fields["reason"] = .string(challenge.reason == .missing ? "missing" : "rejected")
        case .certificate(_, let challenge):
            fields["kind"] = .string("certificate_untrusted")
            fields["host"] = .string(challenge.host)
            fields["port"] = .number(Double(challenge.port))
            fields["subject"] = .string(challenge.subject)
            fields["issuer"] = .string(challenge.issuer)
            fields["fingerprint"] = .string(challenge.fingerprint)
            switch challenge.status {
            case .new:
                fields["changed"] = .bool(false)
                fields["previous_fingerprint"] = .null
            case .changed(let previous):
                fields["changed"] = .bool(true)
                fields["previous_fingerprint"] = .string(previous)
            }
        }
        return .object(fields)
    }

    /// Throws the pending challenge, if any, with what an answer needs.
    func requireNoChallenge(_ session: SessionViewController) throws {
        guard let info = challengeInfo(session), case .object(let fields) = info, case .string(let kind) = fields["kind"] else { return }
        throw ControlFailure(
            .sessionNotReady, kind: kind,
            kind == "certificate_untrusted"
                ? "The server presented a certificate that Remora does not trust yet." : "The server asks for credentials.",
            details: info, disposition: .notDelivered)
    }

    func requireConnected(_ session: SessionViewController) throws {
        try requireNoChallenge(session)
        guard session.isConnected else {
            throw ControlFailure(.sessionNotReady, kind: "not_connected", "The session is not connected.", disposition: .notDelivered)
        }
    }

    /// Fails unless the attempt that a command started on is still the tab's attempt.
    func requireSameAttempt(_ session: SessionViewController, _ id: UUID) throws {
        guard sessions.session(for: session.connection.id) === session else { throw ControlFailure(.sessionNotFound, "The session was closed.") }
        guard session.attemptID == id else { throw ControlFailure(.sessionNotReady, kind: "replaced", "The session connected again during the command.") }
    }

    /// Only command waiters poll. An idle app has no timer or frame demand from this adapter.
    func waitFor(
        _ session: SessionViewController, id: UUID, until deadline: TimeInterval,
        disconnected: Bool = false, predicate: () throws -> Bool
    ) async throws {
        while true {
            try requireSameAttempt(session, id)
            if try predicate() { return }
            // A wait for the end of the session, or of its recording, outlives a challenge, which the disconnect cancels.
            if !disconnected { try requireNoChallenge(session) }
            if !disconnected, case .disconnected(let reason) = session.state {
                throw ControlFailure(.actionFailed, kind: "connection_failed", reason?.description ?? "The session disconnected.")
            }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw ControlFailure(.timeout, "The session did not reach the requested state before the deadline.")
            }
            do { try await Task.sleep(for: .seconds(min(0.025, max(0, deadline - ProcessInfo.processInfo.systemUptime)))) } catch {
                throw ControlFailure.interrupted
            }
        }
    }

    /// Keeps demand through a repaint burst, but uses the newest frame when the budget ends.
    /// With `after`, only a frame newer than that revision counts.
    func waitForSettledFrame(_ session: SessionViewController, id: UUID, until deadline: TimeInterval, after: Int? = nil) async throws {
        var firstFrameAt: TimeInterval?
        do {
            try await waitFor(session, id: id, until: deadline) {
                guard session.state == .connected, session.hasFreshFrame, displayIsReady(session),
                    session.frameRevision > after ?? 0, let arrival = session.lastFrameArrival
                else { return false }
                let now = ProcessInfo.processInfo.systemUptime
                if firstFrameAt == nil { firstFrameAt = now }
                return now >= min(arrival + 0.25, firstFrameAt! + 2, deadline)
            }
        } catch let failure as ControlFailure where failure.code == .timeout {
            throw ControlFailure(.timeout, kind: "frame_timeout", "No new desktop frame arrived before the deadline.")
        }
    }

    /// A Windows server draws black frames while it attaches a new session, so the first start to wait
    /// on an attempt gives a black frame three seconds to give way to the desktop. A desktop that really is
    /// black costs that wait once.
    private func waitForDesktop(_ session: SessionViewController, id: UUID, until deadline: TimeInterval) async throws {
        try await waitForSettledFrame(session, id: id, until: deadline)
        guard !session.desktopSeen else { return }
        let patience = min(deadline, ProcessInfo.processInfo.systemUptime + 3)
        var wasBlank = false
        while ProcessInfo.processInfo.systemUptime < patience {
            let checked = session.frameRevision
            guard await session.showsBlankFrame() else { break }
            wasBlank = true
            do {
                try await waitFor(session, id: id, until: patience) { session.frameRevision != checked }
            } catch let failure as ControlFailure where failure.code == .timeout {
                break
            }
        }
        // The check suspends, so the session may have ended or been replaced meanwhile. Only a desktop that
        // replaced black frames is still painting.
        if wasBlank {
            try await waitForSettledFrame(session, id: id, until: deadline)
        } else {
            try await waitFor(session, id: id, until: 0) { session.state == .connected }
        }
        session.desktopSeen = true
    }

    func handleSession(_ request: ControlRequest) async throws -> ControlValue {
        let timeout = request.timeout ?? (request.command == "session.start" ? 45 : 10)
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        switch request.command {
        case "session.list":
            try request.validateArguments([])
            return .object(["sessions": .array(sessions.tabs.compactMap { sessions.session(for: $0.id).map(sessionInfo) })])
        case "session.start":
            try request.validateArguments([
                "connection", "background", "no_wait", "resolution", "challenge", "trust_certificate", "username", "domain", "password", "remember",
            ])
            return try await start(request, deadline: deadline)
        case "session.status", "session.show", "display.list":
            try request.validateArguments(["connection"])
            let session = try resolveSession(request)
            if request.command == "session.show" {
                sessions.select(session.connection.id)
                show()
            }
            if request.command == "display.list" {
                return .object(["connection_id": .string(session.connection.id.uuidString), "displays": displayList(session)])
            }
            return .object(["session": sessionInfo(session)])
        case "session.wait":
            try request.validateArguments(["connection", "event", "after"])
            let session = try resolveSession(request)
            return try await wait(session, request, deadline: deadline)
        case "control.start":
            try request.validateArguments(["connection", "client"])
            let client = try request.string("client", required: true)!.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (1...64).contains(client.count), !client.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                throw ControlFailure(.invalidArgs, "--client must be 1 to 64 characters without control characters.")
            }
            let session = try resolveSession(request)
            let owner = try await session.grantControl(client: client)
            return .object([
                "control_id": .string(owner.id.uuidString), "connection_id": .string(session.connection.id.uuidString), "client": .string(owner.client),
                "since": .string(owner.since.ISO8601Format()), "expires_at": .string(owner.expiresAt.ISO8601Format()),
            ])
        case "control.wait":
            try request.validateArguments(["control"])
            let (session, control) = try resolveControl(request, for: .hold)
            return try await waitForResume(session, control: control, deadline: deadline)
        case "control.stop":
            try request.validateArguments(["control"])
            let (session, _) = try resolveControl(request, for: .hold)
            try await session.handoverAgentControl(.release)
            return .object(["connection_id": .string(session.connection.id.uuidString), "control": controlInfo(session.control)])
        case "session.end":
            try request.validateArguments(["control", "keep_tab"])
            let (session, _) = try resolveControl(request, for: .change)
            let keepTab = try request.flag("keep_tab")
            let id = session.attemptID
            // Nobody can take control from the disconnect until the tab closes or the recording finishes.
            session.isEnding = true
            defer { session.isEnding = false }
            session.disconnectSession()
            do {
                try await waitFor(session, id: id, until: deadline, disconnected: true) { !session.state.isLive }
                if case .failure(let failure) = await session.stopRecording() {
                    throw ControlFailure(.actionFailed, kind: "capture_failed", failure.localizedDescription)
                }
            } catch let failure as ControlFailure {
                throw failure.disposition == nil ? failure.with(.deliveredUnverified) : failure
            }
            // A reconnect from the app during the close is a new session the caller never saw, so its tab stays.
            let closes = !keepTab && session.attemptID == id && !session.state.isLive && sessions.session(for: session.connection.id) === session
            if closes { sessions.close(session.connection.id) }
            return .object(["connection_id": .string(session.connection.id.uuidString), "tab_closed": .bool(closes)])
        case "display.focus":
            try request.validateArguments(["control", "display"])
            let (session, control) = try resolveControl(request, for: .change)
            return try await focus(session, control: control, request, deadline: deadline)
        case "display.resize":
            try request.validateArguments(["control", "resolution"])
            let (session, control) = try resolveControl(request, for: .change)
            return try await resize(session, control: control, request, deadline: deadline)
        default:
            throw ControlFailure(.invalidArgs, kind: "unknown_command", "Unknown command '\(request.command)'.")
        }
    }

    private func start(_ request: ControlRequest, deadline: TimeInterval) async throws -> ControlValue {
        do { try sessions.reloadConnections(allowLastGood: true) } catch let issue as ConfigurationFailure {
            throw configurationFailure(issue)
        }
        let connectionID = try request.id("connection", notFound: ControlFailure(.connectionNotFound, "No connection has this ID."))
        guard let connection = connectionStore.connections.first(where: { $0.id == connectionID }) else {
            throw ControlFailure(.connectionNotFound, "No connection has this ID.")
        }
        let reused: Bool
        var acted: Bool
        let session: SessionViewController
        if let challenge = try request.string("challenge") {
            for flag in ["background", "no_wait"] where try request.flag(flag) {
                throw ControlFailure(.invalidArgs, "--\(flag.replacing("_", with: "-")) does not apply when answering a challenge.")
            }
            guard request.arguments["resolution"] == nil else { throw ControlFailure(.invalidArgs, "--resolution does not apply when answering a challenge.") }
            session = try resolveSession(request)
            try answer(session, challenge: challenge, request)
            // The answer continues an attempt, so it reports whether a `session start` opened that attempt, as the first call did.
            reused = !session.attemptStartedByCommandLine
            acted = true
        } else {
            for flag in ["trust_certificate", "username", "domain", "password", "remember"] where request.arguments[flag] != nil {
                throw ControlFailure(.invalidArgs, "--\(flag.replacing("_", with: "-")) needs --challenge.")
            }
            let background = try request.flag("background")
            let resolution = try request.string("resolution").map { try parseResolution($0) }
            if let existing = sessions.session(for: connection.id), existing.state.isLive, let resolution,
                resolution != (existing.attemptResolution ?? existing.attemptConnection.resolution)
            {
                throw ControlFailure(
                    .actionFailed, kind: "session_exists", "The open session uses a different resolution.", disposition: .notDelivered)
            }
            // Starting an ended session again is input in all but name, so the person's take over or stop binds it too.
            if let existing = sessions.session(for: connection.id), !existing.state.isLive { try existing.checkUserHold() }
            reused = !(try sessions.open(connection, select: !background, commandLine: true, resolution: resolution))
            session = sessions.session(for: connection.id)!
            if !reused { session.attemptStartedByCommandLine = true }
            acted = !reused
            if !background { show() }
            if try request.flag("no_wait") { return .object(["session": sessionInfo(session), "reused": .bool(reused)]) }
        }
        var retried = false
        while true {
            let id = session.attemptID
            do {
                session.addFrameDemand()
                defer { session.removeFrameDemand() }
                try await waitForDesktop(session, id: id, until: deadline)
                return .object(["session": sessionInfo(session), "reused": .bool(reused)])
            } catch let failure as ControlFailure {
                // A VNC server closes the connection after a rejected password, where RDP asks again within its retry budget.
                // A new attempt holds the rejected password back, so the server asks again and the caller gets a challenge with
                // reason "rejected". Only a call that started the attempt or answered its challenge retries, and only once.
                if !retried, acted, session.attemptConnection.kind == .vnc, failure.kind == "connection_failed",
                    case .disconnected(.authenticationFailed?) = session.state, session.attemptID == id, !session.isEnding,
                    session.remembersRejection, sessions.session(for: session.connection.id) === session,
                    (try? session.checkUserHold()) != nil
                {
                    retried = true
                    let startedByCommandLine = session.attemptStartedByCommandLine
                    // start() keeps the attempt's resolution, which reconnect() would reset.
                    session.start()
                    session.attemptStartedByCommandLine = startedByCommandLine
                    continue
                }
                // A failure after an answer or a new attempt, such as the next challenge, follows a change the server already saw.
                throw (acted ? failure.with(.deliveredUnverified) : failure).adding([
                    "connection_id": .string(session.connection.id.uuidString), "reused": .bool(reused),
                ])
            }
        }
    }

    /// Answers the pending challenge only when it is still the one the caller saw.
    private func answer(_ session: SessionViewController, challenge text: String, _ request: ControlRequest) throws {
        let changed = ControlFailure(.sessionNotReady, kind: "challenge_changed", "The challenge was answered or replaced.", disposition: .notDelivered)
        guard let id = UUID(uuidString: text), let prompt = session.pendingPrompt, prompt.id == id else { throw changed }
        // Answering moves the session forward, so the person's take over or stop binds it like input.
        try session.checkUserHold()
        switch prompt {
        case .certificate(_, let challenge):
            guard let fingerprint = try request.string("trust_certificate") else {
                throw ControlFailure(.invalidArgs, "This challenge is a certificate. Answer it with --trust-certificate.")
            }
            for flag in ["username", "domain", "password", "remember"] where request.arguments[flag] != nil {
                throw ControlFailure(.invalidArgs, "A certificate challenge takes only --trust-certificate.")
            }
            func normalized(_ text: String) -> String { text.lowercased().filter(\.isHexDigit) }
            guard normalized(fingerprint) == normalized(challenge.fingerprint) else {
                throw ControlFailure(.invalidArgs, kind: "fingerprint_mismatch", "The fingerprint does not match the certificate the server presented.")
            }
            try session.respondToPrompt(id, credentials: nil, trust: true)
        case .credentials(_, let challenge):
            guard request.arguments["trust_certificate"] == nil else {
                throw ControlFailure(.invalidArgs, "This challenge asks for credentials. Answer it with --password-stdin.")
            }
            guard let password = try request.string("password") else {
                throw ControlFailure(.invalidArgs, "A credentials challenge needs --password-stdin.")
            }
            let domain = try request.string("domain")
            if domain != nil, session.attemptConnection.kind != .rdp { throw ControlFailure(.invalidArgs, "--domain applies only to RDP.") }
            let answer = try SessionCredentials(
                username: request.string("username") ?? session.credentialDraft?.username ?? challenge.username,
                domain: domain ?? session.credentialDraft?.domain ?? challenge.domain, password: password)
            try session.respondToPrompt(id, credentials: answer, remember: request.flag("remember"))
        }
    }

    private func wait(_ session: SessionViewController, _ request: ControlRequest, deadline: TimeInterval) async throws -> ControlValue {
        let event = try request.string("event", required: true)!
        guard request.arguments["after"] == nil || event == "frame" else { throw ControlFailure(.invalidArgs, "--after applies only to --event frame.") }
        let id = session.attemptID
        switch event {
        case "connected":
            session.addFrameDemand()
            defer { session.removeFrameDemand() }
            try await waitFor(session, id: id, until: deadline) { session.state == .connected && session.hasFreshFrame && displayIsReady(session) }
        case "disconnected":
            do {
                try await waitFor(session, id: id, until: deadline, disconnected: true) { !session.state.isLive }
            } catch let failure as ControlFailure where failure.code == .sessionNotFound {
                return .object(["session": .null])
            }
        case "frame":
            var after = 0
            if let token = try request.string("after") {
                let parts = token.split(separator: ":")
                guard parts.count == 2, let attempt = UUID(uuidString: String(parts[0])), let revision = Int(parts[1]), revision >= 0 else {
                    throw ControlFailure(.invalidArgs, "--after takes a frame value from `remora session status` or `remora screenshot`.")
                }
                guard attempt == id else {
                    throw ControlFailure(.sessionNotReady, kind: "replaced", "The session connected again since that frame.")
                }
                after = revision
            }
            session.addFrameDemand()
            defer { session.removeFrameDemand() }
            do {
                try await waitFor(session, id: id, until: deadline) {
                    session.state == .connected && session.frameRevision > after && displayIsReady(session)
                }
            } catch let failure as ControlFailure where failure.code == .timeout {
                throw ControlFailure(.timeout, kind: "frame_timeout", "No new desktop frame arrived before the deadline.")
            }
        case "recording-finished":
            return try await waitForRecording(session, deadline: deadline)
        default:
            throw ControlFailure(.invalidArgs, "--event must be connected, disconnected, frame, or recording-finished.")
        }
        return .object(["session": sessionInfo(session)])
    }

    /// Waits until `control` may act again. It succeeds at once while nobody holds the session from it,
    /// and fails with the reason when its control ends, including across a reconnect.
    private func waitForResume(_ session: SessionViewController, control: UUID, deadline: TimeInterval) async throws -> ControlValue {
        while true {
            guard sessions.session(for: session.connection.id) === session else {
                throw ControlFailure(.sessionNotFound, kind: "session_ended", "The session's tab closed while waiting.")
            }
            // Waiting renews the lease, so a caller that waits out a long take over keeps its control.
            try session.checkControl(control, for: .hold)
            if session.control.state == .active, !session.control.isTransferring {
                return .object(["connection_id": .string(session.connection.id.uuidString), "control": controlInfo(session.control)])
            }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw ControlFailure(.timeout, kind: "not_resumed", "The person at the Mac has not given control back yet.")
            }
            do { try await Task.sleep(for: .seconds(min(0.025, max(0, deadline - ProcessInfo.processInfo.systemUptime)))) } catch {
                throw ControlFailure.interrupted
            }
        }
    }

    private func focus(_ session: SessionViewController, control: UUID, _ request: ControlRequest, deadline: TimeInterval) async throws -> ControlValue {
        try requireConnected(session)
        guard let backend = session.inputBackend else {
            throw ControlFailure(.sessionNotReady, kind: "not_connected", "The session is not connected.", disposition: .notDelivered)
        }
        guard case .number(let number) = request.arguments["display"], number.isFinite, number.rounded() == number, number >= 0,
            number <= Double(UInt32.max)
        else { throw ControlFailure(.invalidArgs, "<display-id> must be an ID from `remora display list`.") }
        let display = UInt32(number)
        let id = session.attemptID
        session.addFrameDemand()
        defer { session.removeFrameDemand() }
        switch session.selectDisplay(display) {
        case .success: break
        case .failure(.unsupported):
            throw ControlFailure(
                .actionNotSupported, "This session has one display. Focus works on VNC servers that offer several.", disposition: .notDelivered)
        case .failure(.unavailable): throw ControlFailure(.displayNotFound, "The display is no longer available.", disposition: .notDelivered)
        case .failure(.busy):
            throw ControlFailure(.sessionNotReady, kind: "display_not_ready", "Another display switch is in progress.", disposition: .notDelivered)
        case .failure(.timedOut): throw ControlFailure(.timeout, kind: "frame_timeout", "The display switch timed out.", disposition: .deliveryUncertain)
        }
        do {
            try await waitFor(session, id: id, until: deadline) {
                try session.checkControl(control, for: .hold)
                let state = backend.displays
                guard state.displays.contains(where: { $0.id == display }) else {
                    throw ControlFailure(.displayNotFound, "The display was disconnected during the switch.")
                }
                if state.isReady, state.selectedID == display { return session.hasFreshFrame }
                guard state.pendingID != nil else {
                    throw ControlFailure(.sessionNotReady, kind: "display_not_ready", "The display did not become ready.")
                }
                return false
            }
        } catch let failure as ControlFailure {
            throw failure.with(.deliveredUnverified)
        }
        return .object(["connection_id": .string(session.connection.id.uuidString), "displays": displayList(session)])
    }

    private func resize(_ session: SessionViewController, control: UUID, _ request: ControlRequest, deadline: TimeInterval) async throws -> ControlValue {
        try requireConnected(session)
        let resolution = try ControlResolution(request.string("resolution", required: true)!, allowFit: false)
        let width = resolution.width!
        let height = resolution.height!
        if session.connection.kind == .vnc, session.attemptConnection.vncMode == .apple {
            throw ControlFailure(.actionNotSupported, "Apple Screen Sharing does not resize the remote desktop.", disposition: .notDelivered)
        }
        let id = session.attemptID
        let before = session.desktopSize
        let reports = session.desktopSizeReports
        var differing: (report: Int, since: TimeInterval)?
        let requested = DesktopSize(width: width, height: height)
        func mismatch(_ current: DesktopSize) -> ControlFailure {
            ControlFailure(
                .actionFailed, kind: "resize_mismatch",
                current == before
                    ? "The server kept the desktop at \(current.width)x\(current.height)."
                    : "The server changed the desktop to \(current.width)x\(current.height) instead.",
                details: .object(["desktop": size(current)]),
                // A server that keeps the current size changed nothing.
                disposition: current == before ? .notDelivered : .deliveredUnverified)
        }
        // resize(_:) checks support and size before it sends anything, so its refusals change nothing.
        do { try session.resize(.fixed(width: width, height: height)) } catch let failure as ControlFailure {
            throw failure.disposition == nil ? failure.with(.notDelivered) : failure
        }
        guard session.desktopSize != .init(width: width, height: height) else {
            return .object(["connection_id": .string(session.connection.id.uuidString), "desktop": size(.init(width: width, height: height))])
        }
        session.addFrameDemand()
        defer { session.removeFrameDemand() }
        do {
            try await waitFor(session, id: id, until: deadline) {
                try session.checkControl(control, for: .hold)
                if session.connection.kind == .vnc {
                    // A refusal turns off resizing for the session, and the desktop keeps its size.
                    if session.isConnected, !session.supportsDynamicResize {
                        throw ControlFailure(.actionNotSupported, "The VNC server refused to resize the desktop.", disposition: .notDelivered)
                    }
                    // A TigerVNC scraping server that lacks the mode reports the nearest one it has, without answering the
                    // request itself. That size can be the current one, so no frame would ever settle the wait. wayvnc
                    // forwards the request and reports the old layout before the new one, so a size settles the request only
                    // after it stands for two seconds.
                    if session.desktopSizeReports > reports, let reported = session.reportedDesktopSize, reported != requested {
                        let now = ProcessInfo.processInfo.systemUptime
                        if differing?.report != session.desktopSizeReports {
                            differing = (session.desktopSizeReports, now)
                        } else if let since = differing?.since, now - since >= 2 {
                            throw mismatch(reported)
                        }
                    }
                }
                guard session.hasFreshFrame, let current = session.desktopSize, current != before else { return false }
                guard current == requested else { throw mismatch(current) }
                return true
            }
        } catch let failure as ControlFailure {
            throw failure.disposition == nil ? failure.with(.deliveredUnverified) : failure
        }
        return .object(["connection_id": .string(session.connection.id.uuidString), "desktop": size(.init(width: width, height: height))])
    }
}

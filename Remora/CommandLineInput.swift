import Foundation
import RemoraControl
import RemoraCore

extension CommandLineController {
    func handleInput(_ request: ControlRequest) async throws -> ControlValue {
        let common: Set<String> = ["control", "screenshot", "max_size"]
        let allowed: Set<String>
        switch request.command {
        case "mouse.move": allowed = common.union(["xy", "image"])
        case "mouse.click": allowed = common.union(["xy", "image", "button", "count", "modifiers"])
        case "mouse.scroll": allowed = common.union(["xy", "image", "dx", "dy", "modifiers"])
        case "mouse.drag": allowed = common.union(["from", "to", "image", "button", "duration_ms", "drop_delay_ms", "modifiers"])
        case "keyboard.text": allowed = common.union(["text", "secret"])
        case "keyboard.key": allowed = common.union(["key", "force"])
        default: throw ControlFailure(.invalidArgs, kind: "unknown_command", "Unknown command '\(request.command)'.")
        }
        try request.validateArguments(allowed)
        let start = ProcessInfo.processInfo.systemUptime
        let timeout = request.timeout ?? 10
        let (session, control) = try resolveControl(request, for: .input)
        try requireConnected(session)
        guard let backend = session.inputBackend, let size = session.desktopSize else {
            throw ControlFailure(.sessionNotReady, kind: "not_connected", "The session is not connected.", disposition: .notDelivered)
        }
        let id = session.attemptID
        try requireDisplayReady(session)
        guard session.activeAgentInput == nil else {
            throw ControlFailure(.timeout, kind: "lease_not_acquired", "Another input command is running on this session.", disposition: .notDelivered)
        }
        let receipt: ScreenshotReceipt?
        if let image = try request.string("image") {
            guard let uuid = UUID(uuidString: image), let found = screenshotReceipts.first(where: { $0.id == uuid }),
                found.session == id, found.geometry.desktop == size, found.geometryRevision == session.inputGeometryRevision
            else {
                throw ControlFailure(
                    .staleScreenshot, kind: "image_expired", "The screenshot no longer matches the remote desktop.", disposition: .notDelivered)
            }
            receipt = found
        } else {
            receipt = nil
        }
        let wantsScreenshot = try request.flag("screenshot")
        let maxSize = try request.string("max_size")
        guard maxSize == nil || wantsScreenshot else { throw ControlFailure(.invalidArgs, "--max-size needs --screenshot.") }
        // A bad --max-size fails before any input is sent.
        _ = try maxSize.map(Self.maxSize)
        let geometryRevision = session.inputGeometryRevision
        let plan = try InputPlan(request, size: size, geometry: receipt?.geometry, capabilities: backend.inputCapabilities)
        guard let input = backend.beginAgentInput() else {
            throw ControlFailure(.sessionNotReady, kind: "not_connected", "The session is not connected.", disposition: .notDelivered)
        }
        session.activeAgentInput = input
        session.agentInputCancellation = nil
        session.inputOverlays.setAgentCursorBusy(true)
        var finished = false
        // The slot frees before any --screenshot capture, so a take over or stop never waits for a frame.
        var released = false
        func release() {
            guard !released else { return }
            released = true
            session.activeAgentInput = nil
            session.agentInputCancellation = nil
            session.inputOverlays.setAgentCursorBusy(false)
        }
        defer { release() }
        let budget = min(60, timeout)
        let deadline = ContinuousClock.now.advanced(by: .seconds(budget))
        var submitted = 0
        var inFlight = false
        // The baseline is the last frame before the first event reaches the wire, so a repaint during the waits before it never counts.
        var frameBefore = session.frameRevision
        func check() throws {
            if let failure = session.agentInputCancellation { throw failure }
            guard !Task.isCancelled else { throw ControlFailure.interrupted }
            try requireSameAttempt(session, id)
            guard session.isConnected else { throw ControlFailure(.sessionNotReady, kind: "not_connected", "The session disconnected during input.") }
            try requireDisplayReady(session)
            guard session.inputGeometryRevision == geometryRevision else {
                throw ControlFailure(.staleScreenshot, kind: "display_changed", "The desktop geometry changed during input. Take a new screenshot.")
            }
            guard ContinuousClock.now < deadline else { throw ControlFailure(.timeout, "The input command timed out.") }
        }
        var skipCursorWaits = false
        var cursorTarget: CGPoint?
        var remainingDelay = plan.duration
        func wait(_ seconds: Double, while shouldWait: () -> Bool = { true }) async throws {
            let until = min(deadline, ContinuousClock.now.advanced(by: .seconds(seconds)))
            while ContinuousClock.now < until {
                try check()
                guard shouldWait() else { return }
                try await Task.sleep(until: min(until, ContinuousClock.now.advanced(by: .milliseconds(10))), clock: .continuous)
            }
        }
        func cursorWait(_ seconds: Double) async throws {
            guard seconds > 0 else { return }
            // Reserve the existing input delays too, so cursor time cannot consume their budget.
            if ContinuousClock.now.advanced(by: .seconds(seconds + remainingDelay / 1000 + 1)) > deadline {
                skipCursorWaits = true
            }
            try await wait(
                seconds,
                while: {
                    guard !skipCursorWaits, session.isAgentCursorPresented else {
                        if let cursorTarget { session.inputOverlays.moveAgentCursor(to: cursorTarget, animated: false) }
                        session.inputOverlays.releaseAgentCursor()
                        return false
                    }
                    return true
                })
        }
        if request.command == "keyboard.text", try request.flag("secret"), let text = try request.string("text") { session.rememberSecret(text) }
        do {
            // Windows drops input that arrives before its paused display updates resume. The redraw confirms the resume.
            // After three seconds, or half the time the input itself leaves spare, the input goes anyway:
            // it may be what wakes a display that sends no frames.
            try await wait(max(0, min(3, (budget - plan.duration / 1000) / 2))) { session.awaitsRedraw }
            for step in plan.steps {
                try check()
                switch step {
                case .event(let event):
                    if submitted == 0 { frameBefore = session.frameRevision }
                    inFlight = true
                    try await input.send(event, deadline: deadline)
                    inFlight = false
                    submitted += 1
                case .delay(let milliseconds):
                    try await wait(milliseconds / 1000)
                    remainingDelay -= milliseconds
                case .cursorMove(let point):
                    cursorTarget = CGPoint(x: Int(point.x), y: Int(point.y))
                    let animated = session.isAgentCursorPresented && !skipCursorWaits
                    let delay = session.inputOverlays.moveAgentCursor(to: cursorTarget!, animated: animated)
                    try await cursorWait(delay)
                case .cursorFollow(let point):
                    session.inputOverlays.followAgentCursor(to: CGPoint(x: Int(point.x), y: Int(point.y)))
                case .cursorPress(let depth):
                    session.inputOverlays.pressAgentCursor(depth: depth, animated: session.isAgentCursorPresented && !skipCursorWaits)
                case .cursorRelease:
                    session.inputOverlays.releaseAgentCursor()
                case .cursorWait(let seconds):
                    try await cursorWait(seconds)
                }
            }
            try check()
            finished = true
            guard await input.finish() else {
                throw ControlFailure(.actionFailed, kind: "backend_failed", "The remote input release failed. The transport was closed.")
            }
            try check()
        } catch {
            if !finished {
                input.cancel()
                await input.finish()
            }
            let failure: ControlFailure
            if let cancelled = session.agentInputCancellation {
                failure = cancelled
            } else if let known = error as? ControlFailure {
                failure = known
            } else if Task.isCancelled || error is CancellationError {
                failure = .interrupted
            } else if let backendFailure = error as? AgentInputFailure {
                switch backendFailure {
                case .timedOut: failure = ControlFailure(.timeout, "The input command timed out.")
                case .sessionEnded: failure = ControlFailure(.sessionNotFound, kind: "session_ended", "The session ended during input.")
                case .cancelled: failure = .interrupted
                case .submissionFailed: failure = ControlFailure(.actionFailed, kind: "backend_failed", "The remote input submission failed.")
                }
            } else {
                failure = ControlFailure(.actionFailed, kind: "backend_failed", "The remote input submission failed.")
            }
            // An event whose receipt never came back may or may not have reached the remote.
            let disposition: Disposition = inFlight ? .deliveryUncertain : submitted > 0 ? .deliveredUnverified : .notDelivered
            throw failure.with(disposition).adding(["submitted_events": .number(Double(submitted))])
        }
        release()
        var result: [String: ControlValue] = ["submitted_events": .number(Double(submitted))]
        if wantsScreenshot {
            do {
                try session.checkControl(control, for: .hold)
                result["after_action"] = try await screenshot(
                    session, output: nil, region: nil, maxSize: maxSize, deadline: start + timeout, after: frameBefore, geometry: geometryRevision)
            } catch let failure as ControlFailure {
                result["after_action"] = .object(["error": .object(["code": .string(failure.code.rawValue), "message": .string(failure.message)])])
            } catch let failure as CaptureFailure {
                let failure = Self.failure(failure)
                result["after_action"] = .object(["error": .object(["code": .string(failure.code.rawValue), "message": .string(failure.message)])])
            } catch {
                // The input was delivered, so a failed file write belongs to the screenshot, not the command.
                result["after_action"] = .object([
                    "error": .object(["code": .string(ControlFailure.Code.actionFailed.rawValue), "message": .string(error.localizedDescription)])
                ])
            }
        }
        return .object(result)
    }
}

/// Validates the entire request, including negotiated capabilities and blocked combos, before admission.
/// Only send() adds work to the C queue.
private struct InputPlan {
    enum Step {
        case event(AgentInputEvent)
        case delay(Double)
        case cursorMove(RemotePoint)
        case cursorFollow(RemotePoint)
        case cursorPress(Double)
        case cursorRelease
        case cursorWait(Double)
    }
    var steps: [Step] = []
    private(set) var duration = 0.0
    private let size: DesktopSize
    private let geometry: ScreenshotGeometry?
    private let capabilities: AgentInputCapabilities

    init(_ request: ControlRequest, size: DesktopSize, geometry: ScreenshotGeometry?, capabilities: AgentInputCapabilities) throws {
        self.size = size
        self.geometry = geometry
        self.capabilities = capabilities
        switch request.command {
        case "mouse.move":
            let target = try point(request, "xy")
            steps.append(.cursorMove(target))
            event(.pointer(target, []))
        case "mouse.click", "mouse.drag":
            let drag = request.command == "mouse.drag"
            let start = try point(request, drag ? "from" : "xy")
            let end = drag ? try point(request, "to") : start
            let button = try button(request)
            let count = drag ? 1 : try request.integer("count", in: 1...3, default: 1)!
            let milliseconds = drag ? Double(try request.integer("duration_ms", in: 0...10_000, default: 300)!) : 0
            let dropDelay = drag ? Double(try request.integer("drop_delay_ms", in: 0...5_000, default: 500)!) : 0
            let modifiers = try modifiers(request)
            for key in modifiers { event(.key(key, down: true)) }
            steps.append(.cursorMove(start))
            steps.append(.cursorWait(0.05))
            for index in 0..<count {
                steps.append(.cursorPress(drag ? CursorTuning.dragDepth : CursorTuning.clickDepth))
                steps.append(.cursorWait(CursorTuning.pressHold))
                event(.pointer(start, []))
                event(.pointer(start, button))
                if drag {
                    let samples = max(1, Int(ceil(milliseconds / 16)))
                    for sample in 1...samples {
                        delay(milliseconds / Double(samples))
                        let fraction = Double(sample) / Double(samples)
                        let x = Double(start.x) + (Double(end.x) - Double(start.x)) * fraction
                        let y = Double(start.y) + (Double(end.y) - Double(start.y)) * fraction
                        let point = RemotePoint(x: UInt16(x.rounded()), y: UInt16(y.rounded()))
                        event(.pointer(point, button))
                        steps.append(.cursorFollow(point))
                    }
                    // Many drop targets accept only a pointer that rests over them.
                    delay(dropDelay)
                } else {
                    delay(20)
                }
                event(.pointer(end, []))
                steps.append(.cursorRelease)
                if index + 1 < count { delay(80) }
            }
            for key in modifiers.reversed() { event(.key(key, down: false)) }
        case "mouse.scroll":
            let at = try point(request, "xy")
            let dx = try request.integer("dx", in: -100...100)
            let dy = try request.integer("dy", in: -100...100) ?? (dx == nil ? -3 : 0)
            if (dx ?? 0) != 0, !capabilities.contains(.horizontalWheel) {
                throw ControlFailure(.actionNotSupported, "The server did not negotiate a horizontal wheel.", disposition: .notDelivered)
            }
            guard (dx ?? 0) != 0 || dy != 0 else { throw ControlFailure(.invalidArgs, "Scroll at least one line.") }
            let modifiers = try modifiers(request)
            steps.append(.cursorMove(at))
            for key in modifiers { event(.key(key, down: true)) }
            event(.pointer(at, []))
            // Positive --dy scrolls up and positive --dx scrolls right, as the wheel's own signs do.
            event(.wheel(.init(vertical: Int32(dy * 120), horizontal: Int32((dx ?? 0) * 120))))
            for key in modifiers.reversed() { event(.key(key, down: false)) }
        case "keyboard.text":
            let text = try request.string("text", required: true)!
            let secret = try request.flag("secret")
            let count = text.reduce(0) { $0 + ($1 == "\r\n" ? 1 : $1.unicodeScalars.count) }
            guard count <= 12_000 else { throw ControlFailure(.invalidArgs, "Text is limited to 12000 characters.") }
            let enter = try Self.chord("Enter")[0]
            for character in text {
                switch character {
                case "\n", "\r", "\r\n":
                    event(.key(enter, down: true, secret: secret))
                    event(.key(enter, down: false, secret: secret))
                    delay(5)
                default:
                    guard capabilities.contains(.unicode) else {
                        throw ControlFailure(.actionNotSupported, "The server did not negotiate Unicode keyboard input.", disposition: .notDelivered)
                    }
                    for scalar in character.unicodeScalars {
                        event(.unicode(scalar, secret: secret))
                        delay(5)
                    }
                }
            }
        case "keyboard.key":
            let chord = try Self.chord(request.string("key", required: true)!)
            if PhysicalKey.locksOrLogsOut(chord), try !request.flag("force") {
                throw ControlFailure(
                    .policyDenied, kind: "blocked_combo", "This combo locks or logs out the remote session.", disposition: .notDelivered)
            }
            for key in chord {
                if key.isPause { event(.pause) } else { event(.key(key, down: true)) }
            }
            delay(20)
            for key in chord.reversed() where !key.isPause { event(.key(key, down: false)) }
        default: throw ControlFailure(.invalidArgs, kind: "unknown_command", "Unknown command '\(request.command)'.")
        }
    }

    private mutating func event(_ event: AgentInputEvent) {
        steps.append(.event(event))
    }
    private mutating func delay(_ ms: Double) {
        steps.append(.delay(ms))
        duration += ms
    }

    private func point(_ request: ControlRequest, _ field: String) throws -> RemotePoint {
        guard case .array(let pair) = request.arguments[field], pair.count == 2, case .number(let x) = pair[0], case .number(let y) = pair[1] else {
            throw ControlFailure(.invalidArgs, "A point takes x,y integer pixels.")
        }
        let bounds = geometry?.encoded ?? size
        guard x.isFinite, y.isFinite, x.rounded() == x, y.rounded() == y, x >= 0, y >= 0, x < Double(bounds.width), y < Double(bounds.height) else {
            throw ControlFailure(
                .invalidArgs, "x,y must be integer pixels inside the \(geometry == nil ? "display" : "screenshot"), which is \(bounds.width)x\(bounds.height).")
        }
        let mapped = try geometry?.remotePoint(x: Int(x), y: Int(y)) ?? (x: Int(x), y: Int(y))
        guard let rx = UInt16(exactly: mapped.x), let ry = UInt16(exactly: mapped.y) else {
            throw ControlFailure(.invalidArgs, "Coordinates exceed the remote pointer range.")
        }
        return RemotePoint(x: rx, y: ry)
    }

    private func button(_ request: ControlRequest) throws -> PointerButtons {
        let value: PointerButtons
        switch try request.string("button") ?? "left" {
        case "left": value = .left
        case "right": value = .right
        case "middle": value = .middle
        case "back": value = .back
        case "forward": value = .forward
        default: throw ControlFailure(.invalidArgs, "--button must be left, right, middle, back, or forward.")
        }
        if !value.intersection([.back, .forward]).isEmpty, !capabilities.contains(.extendedButtons) {
            throw ControlFailure(.actionNotSupported, "This session has no back or forward button. They work over RDP.", disposition: .notDelivered)
        }
        return value
    }

    private static func chord(_ text: String, modifiersOnly: Bool = false) throws -> [PhysicalKey] {
        do { return try PhysicalKey.chord(text, modifiersOnly: modifiersOnly) } catch {
            throw ControlFailure(.invalidArgs, kind: "unknown_key", error.localizedDescription)
        }
    }

    private func modifiers(_ request: ControlRequest) throws -> [PhysicalKey] {
        guard let value = request.arguments["modifiers"] else { return [] }
        guard case .array(let names) = value else { throw ControlFailure(.invalidArgs, "modifiers must be an array.") }
        let text = try names.map { name -> String in
            guard case .string(let text) = name, !text.contains("+") else { throw ControlFailure(.invalidArgs, "Give one modifier per --modifiers.") }
            return text
        }
        return text.isEmpty ? [] : try Self.chord(text.joined(separator: "+"), modifiersOnly: true)
    }
}

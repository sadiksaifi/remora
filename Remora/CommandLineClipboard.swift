import Foundation
import RemoraControl
import RemoraCore

extension CommandLineController {
    func handleClipboard(_ request: ControlRequest) async throws -> ControlValue {
        let session: SessionViewController
        var control: UUID?
        let text: String?
        switch request.command {
        case "clipboard.get":
            try request.validateArguments(["connection"])
            session = try resolveSession(request)
            text = nil
        case "clipboard.set", "clipboard.clear":
            try request.validateArguments(request.command == "clipboard.set" ? ["control", "text", "secret"] : ["control"])
            let resolved = try resolveControl(request, for: .change)
            (session, control) = (resolved.0, resolved.1)
            text = request.command == "clipboard.clear" ? "" : try request.string("text", required: true)
        default: throw ControlFailure(.invalidArgs, kind: "unknown_command", "Unknown command '\(request.command)'.")
        }
        let id = session.attemptID
        let deadline = ContinuousClock.now.advanced(by: .seconds(request.timeout ?? 10))
        while true {
            try requireSameAttempt(session, id)
            try requireConnected(session)
            if let control { try session.checkControl(control, for: .change) }
            if let text, session.remoteClipboard.status != .notReady {
                // Each secret stays masked until eight newer ones replace it, so no read returns it while it may still be offered or copied back.
                if try request.flag("secret"), !text.isEmpty { session.secretClipboardTexts = Array((session.secretClipboardTexts + [text]).suffix(8)) }
                let before = session.remoteClipboard.status
                // An empty offer clears an RDP or VNC clipboard, and Apple Screen Sharing clears the Mac's pasteboard.
                try session.offerClipboardText(text)
                try await waitForOffer(session, text: text, before: before, attempt: id, until: deadline)
                return .object(["offered": .bool(true)])
            }
            switch session.remoteClipboard.status {
            case .received(let flavors), .offered(let flavors):
                guard text == nil else { break }
                guard let value = RemoteClipboard.plainText(in: flavors) else {
                    throw ControlFailure(.actionNotSupported, "The remote clipboard does not offer text.")
                }
                let received = if case .received = session.remoteClipboard.status { true } else { false }
                // Secret text stays out of every envelope, including a later read of the offer or a copy the remote sends back.
                let secret = session.secretClipboardTexts.contains(value)
                return .object(["text": secret ? .null : .string(value), "source": .string(received ? "received" : "offered")])
            case .unavailable: throw ControlFailure(.actionNotSupported, "The remote clipboard does not offer text.")
            case .failed: throw ControlFailure(.actionFailed, kind: "backend_failed", "The remote clipboard transfer failed.")
            case .notReady, .unknown, .pending: break
            }
            guard ContinuousClock.now < deadline else {
                if session.remoteClipboard.status == .notReady {
                    throw ControlFailure(.actionNotSupported, "The remote clipboard channel is not ready.", disposition: .notDelivered)
                }
                throw ControlFailure(.timeout, "The remote clipboard did not offer text before the deadline.")
            }
            do { try await Task.sleep(until: min(deadline, ContinuousClock.now.advanced(by: .milliseconds(25))), clock: .continuous) } catch {
                throw ControlFailure.interrupted
            }
        }
    }

    /// Waits until the backend reports that it sent the offer. A peer that cannot encode the text fails instead.
    private func waitForOffer(
        _ session: SessionViewController, text: String, before: RemoteClipboard.Status, attempt: UUID, until deadline: ContinuousClock.Instant
    ) async throws {
        do {
            while true {
                switch session.remoteClipboard.status {
                // The remote sees the requested text only once the offer holds it. An empty offer can carry no text flavor at all.
                case .offered(let flavors) where (RemoteClipboard.plainText(in: flavors) ?? "") == text: return
                case .failed where before != .failed:
                    throw ControlFailure(
                        .actionFailed, kind: "backend_failed", "The remote clipboard could not take this text.", disposition: .notDelivered)
                default: break
                }
                try requireSameAttempt(session, attempt)
                try requireConnected(session)
                guard ContinuousClock.now < deadline else {
                    throw ControlFailure(.timeout, "The session did not confirm the clipboard offer before the deadline.")
                }
                do { try await Task.sleep(until: min(deadline, ContinuousClock.now.advanced(by: .milliseconds(25))), clock: .continuous) } catch {
                    throw ControlFailure.interrupted
                }
            }
        } catch let failure as ControlFailure where failure.disposition == nil {
            throw failure.with(.deliveryUncertain)
        }
    }
}

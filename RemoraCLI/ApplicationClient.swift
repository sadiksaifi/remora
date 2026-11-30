import AppKit
import RemoraControl

/// Launch Services owns app identity and startup. Only the readiness handshake is retried.
@MainActor
struct ApplicationClient {
    private var running: Bool {
        NSWorkspace.shared.runningApplications.contains { !$0.isTerminated && $0.bundleIdentifier == AppIdentity.current.bundleIdentifier }
    }

    /// Sends the command with what is left of `deadline` after the app is ready. The deadline covers app launch too.
    func request(command: String, arguments: [String: ControlValue], isMutation: Bool, deadline: ContinuousClock.Instant) async throws
        -> ControlResponse
    {
        let client = ControlClient(endpoint: try ControlEndpoint())
        try await prepare(client, until: deadline)
        let seconds = ContinuousClock.now.duration(to: deadline) / .seconds(1)
        guard seconds > 0 else {
            throw ControlFailure(.timeout, "The deadline passed before \(AppIdentity.current.name) was ready.", disposition: .notDelivered)
        }
        let request = ControlRequest(command: command, timeout: seconds, arguments: arguments)
        return try await client.request(request, timeout: seconds, isMutation: isMutation, replyGrace: 1)
    }

    /// Opens the app when it is not running and waits for its control listener. An app that speaks another protocol version fails here,
    /// before any command reaches it.
    private func prepare(_ client: ControlClient, until commandDeadline: ContinuousClock.Instant) async throws {
        let wasRunning = running
        do {
            try await handshake(client, timeout: min(1, max(0, ContinuousClock.now.duration(to: commandDeadline) / .seconds(1))))
            return
        } catch let failure as ControlFailure where failure.code == .cancelled || failure.kind == "version_mismatch" {
            throw failure
        } catch {}
        if !wasRunning { try openApplication() }
        let deadline = min(commandDeadline, ContinuousClock.now.advanced(by: .seconds(10)))
        var delay = 0.025
        while ContinuousClock.now < deadline {
            do {
                try await handshake(client, timeout: min(0.5, max(0, ContinuousClock.now.duration(to: deadline) / .seconds(1))))
                return
            } catch let failure as ControlFailure where failure.code == .cancelled || failure.kind == "version_mismatch" { throw failure } catch {}
            do {
                try await Task.sleep(until: min(deadline, ContinuousClock.now.advanced(by: .seconds(delay))), clock: .continuous)
            } catch { throw ControlFailure.interrupted }
            delay = min(delay * 2, 0.25)
        }
        if deadline == commandDeadline {
            throw ControlFailure(.timeout, "The deadline passed before \(AppIdentity.current.name) was ready.", disposition: .notDelivered)
        }
        throw ControlFailure(
            .appUnresponsive, "\(AppIdentity.current.name) did not start its control listener within 10 seconds.", disposition: .notDelivered)
    }

    private func handshake(_ client: ControlClient, timeout: Double) async throws {
        let mismatch = ControlFailure(
            .appUnresponsive, kind: "version_mismatch", "The running \(AppIdentity.current.name) comes from another build than this command.",
            disposition: .notDelivered)
        let response: ControlResponse
        do {
            response = try await client.request(ControlRequest(command: ControlProtocol.readyCommand), timeout: timeout, isMutation: false)
        } catch let failure as ControlFailure where failure.kind == "bad_reply" {
            // An app from an earlier build answers in a format this helper cannot read.
            throw mismatch
        }
        switch response {
        case .success(.object(let fields)) where fields["protocol"] == .number(Double(ControlProtocol.version)): return
        case .success, .failure: throw mismatch
        }
    }

    private func openApplication() throws {
        // The build gives the helper its app's bundle identifier plus .cli, so a helper outside its own app never launches another.
        guard Bundle.main.bundleIdentifier == AppIdentity.current.bundleIdentifier + ".cli" else {
            throw ControlFailure(.appUnresponsive, "The helper could not find its containing Remora app.", disposition: .notDelivered)
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.promptsUserIfNeeded = false
        configuration.allowsRunningApplicationSubstitution = false
        configuration.arguments = ["--cli-background"]
        // A second simultaneous CLI launch must not send a window-opening reopen event.
        configuration.appleEvent = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEOpenApplication), targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        NSWorkspace.shared.openApplication(at: AppIdentity.current.app, configuration: configuration, completionHandler: nil)
    }
}

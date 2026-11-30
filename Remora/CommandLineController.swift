import AppKit
import RemoraControl
import RemoraCore

/// Maps wire commands from the `remora` helper to app operations.
@MainActor
final class CommandLineController {
    let mainWindow: MainWindowController
    let sessions: SessionTabs
    let show: () -> Void
    private var server: ControlServer?
    let connectionStore: ConnectionStore
    let credentialStore: CredentialStore
    var screenshotReceipts: [ScreenshotReceipt] = []

    init(
        mainWindow: MainWindowController, sessions: SessionTabs,
        connectionStore: ConnectionStore, credentialStore: CredentialStore, show: @escaping () -> Void
    ) {
        self.connectionStore = connectionStore
        self.credentialStore = credentialStore
        self.mainWindow = mainWindow
        self.sessions = sessions
        self.show = show
    }

    func start() async throws {
        let server = ControlServer(endpoint: try ControlEndpoint()) { [weak self] request in
            guard let self else { return ControlReply(.failure(ControlFailure(.appUnresponsive, "Remora is stopping."))) }
            return ControlReply(await self.handle(request))
        }
        try await server.start()
        self.server = server
    }

    func stop() async { await server?.stop() }

    private func handle(_ request: ControlRequest) async -> ControlResponse {
        do {
            if Task.isCancelled { throw ControlFailure.interrupted }
            let group = request.command.split(separator: ".").first.map(String.init) ?? ""
            let value: ControlValue
            switch group {
            case "app" where request.command == ControlProtocol.readyCommand:
                value = .object(["protocol": .number(Double(ControlProtocol.version))])
            case "connection": value = try handleConnection(request)
            case "session", "control", "display": value = try await handleSession(request)
            case "mouse", "keyboard": value = try await handleInput(request)
            case "screenshot", "recording": value = try await handleScreen(request)
            case "clipboard": value = try await handleClipboard(request)
            case "settings": value = try handleSettings(request)
            default: throw ControlFailure(.invalidArgs, kind: "unknown_command", "Unknown command '\(request.command)'.")
            }
            return .success(value)
        } catch let failure as ControlFailure {
            return .failure(failure)
        } catch is CancellationError {
            return .failure(.interrupted)
        } catch {
            return .failure(ControlFailure(.internal, error.localizedDescription))
        }
    }

    /// The open session for a connection ID.
    func resolveSession(_ request: ControlRequest) throws -> SessionViewController {
        let id = try request.id("connection", notFound: ControlFailure(.connectionNotFound, "No connection has this ID."))
        guard let session = sessions.session(for: id) else {
            guard connectionStore.connections.contains(where: { $0.id == id }) else {
                throw ControlFailure(.connectionNotFound, "No connection has this ID.")
            }
            throw ControlFailure(.sessionNotFound, "This connection has no open session.")
        }
        return session
    }

    /// The session that a control ID controls. It renews the control's lease, and with `input`,
    /// checks that the holder may send input now.
    func resolveControl(_ request: ControlRequest, input: Bool = true) throws -> (SessionViewController, UUID) {
        let notFound = ControlFailure(.controlNotFound, kind: "unknown", "No session has this control ID.", disposition: .notDelivered)
        let id = try request.id("control", notFound: notFound)
        let open = sessions.tabs.compactMap { sessions.session(for: $0.id) }
        if let session = open.first(where: { $0.control.owner?.id == id || $0.control.refusal(for: id) != .unknown }) {
            try session.checkControl(id, input: input)
            return (session, id)
        }
        // An agent that passes its connection ID needs control first.
        if open.contains(where: { $0.connection.id == id }) || connectionStore.connections.contains(where: { $0.id == id }) {
            throw ControlFailure(.controlRequired, "This is a connection ID. Commands that change the remote take a control ID.", disposition: .notDelivered)
        }
        throw notFound
    }
}

import AppKit
import Observation
import RemoraControl
import RemoraCore
import os

/// The open session tabs, at most one per connection, and which page each window shows: one of its tabs or,
/// in the main window, the connections list (home). A tab opens in the main window and can move to a window
/// of its own. Views observe it; each window shows its selected page.
@MainActor @Observable
final class SessionTabs {
    typealias Window = TabWindows.Window

    struct Tab: Identifiable, Equatable {
        /// The connection ID.
        let id: UUID
        var title: String
        var state: SessionState
        /// A credentials or certificate request waits until the tab shows.
        var needsAttention = false
        /// The tab's desktop has the keyboard of the active key window.
        var isKeyboardCaptured = false
        var control = SessionControl.State.idle
        /// The client that holds or last held control.
        var agentName = ""
        /// The control ID of the client that holds control, so a new grant under the same name counts as new.
        var controlOwner: UUID?
        /// The shown remote display's name, or nil while the remote reports at most one display.
        var display: String?
    }

    /// Called when a connected session's last-connected date could not be saved.
    @ObservationIgnored var onStoreFailure: ((any Error) -> Void)?
    /// The tabs of every window, in the order they opened.
    private(set) var tabs: [Tab] = []
    private var windows = TabWindows()
    /// Called synchronously after a window's selection changes, so the window shows the page before a session
    /// starts. A window other than the main one that shows nil has no tabs left.
    @ObservationIgnored var onSelectionChange: ((_ window: Window, _ selection: UUID?) -> Void)?
    /// Called after a request to show a tab or the connections list, so their window comes forward.
    @ObservationIgnored var onShow: ((Window) -> Void)?
    @ObservationIgnored private var sessions: [UUID: SessionViewController] = [:]
    @ObservationIgnored private var closingCaptures: [UUID: SessionCapture] = [:]
    @ObservationIgnored private let connectionStore: ConnectionStore
    @ObservationIgnored private let credentialStore: CredentialStore

    init(connectionStore: ConnectionStore, credentialStore: CredentialStore) {
        self.connectionStore = connectionStore
        self.credentialStore = credentialStore
        // Agent commands post on every input, so the tab changes only when its control state, holder or agent does.
        NotificationCenter.default.addObserver(forName: SessionViewController.controlDidChange, object: nil, queue: nil) {
            [weak self] notification in
            let session = notification.object as? SessionViewController
            MainActor.assumeIsolated {
                guard let self, let session, let tab = self.tabs.first(where: { $0.id == session.connection.id }),
                    tab.control != session.control.state || tab.agentName != session.agentName
                        || tab.controlOwner != session.control.owner?.id
                else { return }
                self.update(tab.id) {
                    $0.control = session.control.state
                    $0.agentName = session.agentName
                    $0.controlOwner = session.control.owner?.id
                }
            }
        }
    }

    /// The session state of each open tab, keyed by connection ID. A connection without a tab has no entry.
    var states: [UUID: SessionState] {
        Dictionary(uniqueKeysWithValues: tabs.map { ($0.id, $0.state) })
    }

    var liveCount: Int {
        tabs.count { $0.state.isLive }
    }

    /// The window's tabs in the order of its tab strip.
    func tabs(in window: Window) -> [Tab] {
        windows.tabs(in: window).compactMap { id in tabs.first { $0.id == id } }
    }

    /// The tab the window shows, or nil while the main window shows the connections list.
    func selection(in window: Window) -> UUID? {
        windows.selection(in: window)
    }

    func selectedSession(in window: Window) -> SessionViewController? {
        selection(in: window).flatMap { sessions[$0] }
    }

    func window(of id: UUID) -> Window? {
        windows.window(of: id)
    }

    func session(for id: UUID) -> SessionViewController? {
        sessions[id]
    }

    func reloadConnections(allowLastGood: Bool = false) throws {
        let before = Dictionary(uniqueKeysWithValues: connectionStore.connections.map { ($0.id, $0) })
        do {
            try connectionStore.reload()
        } catch let issue as ConfigurationFailure {
            if allowLastGood, connectionStore.hasLoaded { return }
            throw issue
        }
        for connection in connectionStore.connections where before[connection.id] != connection {
            update(connection)
        }
    }

    /// Opens or reuses a tab. Background callers leave selection unchanged. Ended tabs reconnect in place.
    /// The command line passes `commandLine`. Returns true when it started a new session attempt.
    @discardableResult
    func open(_ connection: Connection, select shouldSelect: Bool = true, commandLine: Bool = false, resolution: ConnectionResolution? = nil) throws -> Bool {
        let id = connection.id
        if let existing = sessions[id] {
            if existing.state.isLive, !connection.hasSameAccount(as: existing.attemptConnection) {
                throw ControlFailure(
                    .actionFailed, kind: "session_exists", "This profile has an active session for a different account.",
                    suggestion: "End the existing session before connecting to the edited profile.", disposition: .notDelivered)
            }
            if shouldSelect { select(id) }
            guard !existing.state.isLive else { return false }
            existing.update(connection)
            // The command line starting someone else's ended tab again keeps who opened it and its resolution.
            if commandLine, resolution == nil {
                existing.reconnect()
            } else {
                existing.configureCommandLine(commandLine, resolution: resolution)
                existing.start()
            }
            return true
        }
        let session = SessionViewController(
            connection: connection,
            loadSavedPassword: { [connectionStore, credentialStore] in try connectionStore.password(for: $0, using: credentialStore) },
            onStateChange: { [weak self] state in
                guard let self else { return }
                let title = sessions[id]?.displayedConnection.name
                update(id) {
                    $0.state = state
                    if let title { $0.title = title }
                }
                guard state == .connected,
                    let attempt = sessions[id]?.attemptConnection,
                    connectionStore.connections.contains(where: { $0.hasSameAccount(as: attempt) })
                else { return }
                do { try connectionStore.sessionChanged(to: state, id: id) } catch {
                    Logger(subsystem: "com.peblon.remora", category: "Session").error(
                        "Could not save the last-connected date: \(String(describing: error), privacy: .public)")
                    onStoreFailure?(error)
                }
            },
            onAttentionChange: { [weak self] attention in self?.update(id) { $0.needsAttention = attention } },
            onKeyboardCaptureChange: { [weak self] captured in self?.update(id) { $0.isKeyboardCaptured = captured } },
            onClose: { [weak self] in self?.close(id) },
            onRememberCredentials: { [weak self] attempt, credentials in
                guard let self else { throw ControlFailure(.appUnresponsive, "Remora is stopping.") }
                try reloadConnections()
                guard
                    let current = connectionStore.connections.first(where: { $0.id == id })
                else {
                    throw ControlFailure(.connectionNotFound, "The saved connection was deleted.")
                }
                guard attempt.hasSameAccount(as: current) else {
                    throw ControlFailure(
                        .actionFailed, kind: "store_failed", "The saved account changed during this attempt.",
                        suggestion: "Start the session again to use the current saved profile.")
                }
                let updated = try ConnectionPatch(username: credentials.username, domain: credentials.domain).applying(to: current)
                do { try connectionStore.update(updated, replacingPassword: true) } catch {
                    throw ControlFailure(.actionFailed, kind: "store_failed", "Could not save account metadata.")
                }
                self.update(updated)
                do {
                    try connectionStore.setPassword(credentials.password, for: updated, using: credentialStore)
                } catch {
                    throw ControlFailure(
                        .actionFailed, kind: "credential_failed", "Account metadata was saved, but the password operation failed.",
                        details: .object(["record_saved": .bool(true)]))
                }
            }
        )
        sessions[id] = session
        tabs.append(Tab(id: id, title: connection.name, state: session.state))
        windows.open(id)
        if shouldSelect { select(id) }
        session.onDisplayChange = { [weak self] display in self?.update(id) { $0.display = display } }
        session.configureCommandLine(commandLine, resolution: resolution)
        session.start()
        return true
    }

    /// Renames the connection's tab after an edit. Its session uses the saved settings from the next
    /// connection attempt on.
    func update(_ connection: Connection) {
        guard let session = sessions[connection.id] else { return }
        session.update(connection)
        update(connection.id) { $0.title = session.displayedConnection.name }
    }

    /// Shows the tab in its window, or the connections list in the main window for nil, and brings that window forward.
    func select(_ id: UUID?) {
        guard let window = id.map({ windows.window(of: $0) }) ?? .main else { return }
        arrange { $0.select(id) }
        onShow?(window)
    }

    /// Shows the window's tab at the zero-based index.
    func select(index: Int, in window: Window) {
        let tabs = windows.tabs(in: window)
        guard tabs.indices.contains(index) else { return }
        arrange { $0.select(tabs[index]) }
    }

    /// Moves to the window's next or previous tab, wrapping around. From the connections list it moves to the first or last tab.
    func selectAdjacent(forward: Bool, in window: Window) {
        arrange { $0.selectAdjacent(forward: forward, in: window) }
    }

    /// Moves the tab to a window, shows it there and brings that window forward. The tab takes the place at
    /// `index` among the window's other tabs, or the place after the last of them. A shown tab gives way in the
    /// window it leaves as a closed tab does.
    func move(_ id: UUID, to window: Window, at index: Int? = nil) {
        guard windows.window(of: id) != nil else { return }
        arrange { $0.move(id, to: window, at: index) }
        onShow?(window)
    }

    /// Returns the window's tabs to the end of the main window, which keeps what it shows.
    func merge(_ window: Window) {
        arrange { $0.merge(window) }
    }

    /// Disconnects the session without asking and removes its tab. A shown tab gives way to its right
    /// neighbor, then its left neighbor, then the connections list.
    func close(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        arrange { $0.close(id) }
        if let session = sessions.removeValue(forKey: id) {
            let capture = session.capture
            let token = UUID()
            closingCaptures[token] = capture
            session.close()
            Task { [self] in
                await capture.stopRecording()
                closingCaptures[token] = nil
            }
        }
        tabs.remove(at: index)
    }

    /// Ends the connection's session the way Session > Disconnect does. The tab stays open.
    func disconnect(_ id: UUID) {
        sessions[id]?.disconnectSession()
    }

    /// True while any open tab records or finishes a recording.
    var isRecording: Bool {
        sessions.values.contains { $0.capture.recordingState.isWriting }
    }

    var unfinishedCaptureURLs: [URL] {
        (sessions.values.map(\.capture) + Array(closingCaptures.values)).compactMap(\.recordingURL)
    }

    /// Disconnects sessions and finishes recordings, including those from closed tabs.
    @discardableResult
    func prepareToQuit() async -> [CaptureFailure] {
        let captures = (sessions.values.map(\.capture) + Array(closingCaptures.values)).filter { $0.recordingState.isWriting }
        for session in sessions.values { session.disconnect() }
        return await withTaskGroup(of: CaptureFailure?.self) { group in
            for capture in captures {
                group.addTask {
                    _ = await capture.stopRecording()
                    if case .failed(let failure) = await capture.recordingState { return failure }
                    return nil
                }
            }
            var failures: [CaptureFailure] = []
            for await failure in group { if let failure { failures.append(failure) } }
            return failures
        }
    }

    /// Changes which window holds or shows which tab, then tells each window that shows another page.
    private func arrange(_ change: (inout TabWindows) -> Void) {
        let before = windows.selections
        change(&windows)
        let after = windows.selections
        for window in Set(before.keys).union(after.keys) where before[window] != after[window] {
            onSelectionChange?(window, after[window])
        }
    }

    private func update(_ id: UUID, _ change: (inout Tab) -> Void) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        change(&tabs[index])
    }
}

extension SessionState {
    /// True until the session ends. A live session can be disconnected; an ended one reconnects.
    var isLive: Bool {
        if case .disconnected = self { false } else { true }
    }

    /// The status dot color in the connections list and the tab strip.
    var statusColor: NSColor {
        switch self {
        case .connected: .systemGreen
        case .connecting, .awaitingCredentials, .awaitingTrust, .reconnecting: .systemOrange
        case .disconnected: .systemGray
        }
    }

    /// A failure reads differently from an ordinary ending, like its icon does.
    var statusTitle: String {
        switch self {
        case .connecting: "Connecting…"
        case .awaitingCredentials: "Waiting for Credentials"
        case .awaitingTrust: "Waiting for Approval"
        case .connected: "Connected"
        case .reconnecting: "Reconnecting…"
        case .disconnected(let reason): reason?.isFailure == true ? "Connection Failed" : "Disconnected"
        }
    }
}

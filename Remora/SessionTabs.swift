import AppKit
import Observation
import RemoraControl
import RemoraCore
import os

/// The open session tabs, at most one per connection, and which page the main window shows: the connections
/// list (home) or one of its tabs. A tab opens in the main window unless it is asked for a window of its own,
/// and it can move between the two. Views observe it; the main window shows the selected page.
@MainActor @Observable
final class SessionTabs {
    /// Where a connection opens.
    enum Placement {
        case tab, window
    }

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
    /// Every tab in the order they opened, with or without a window of its own.
    private(set) var tabs: [Tab] = []
    private var windows = TabWindows()
    /// Called synchronously after the main window's selection changes, so the window shows the page before a
    /// session starts.
    @ObservationIgnored var onSelectionChange: ((UUID?) -> Void)?
    /// Called synchronously when a tab gets a window of its own, so the window shows the session before it
    /// starts. A tab dragged out comes with the screen point it was dropped at.
    @ObservationIgnored var onDetach: ((UUID, CGPoint?) -> Void)?
    /// Called when a tab with a window of its own closes or returns to the main window, so its window closes.
    @ObservationIgnored var onWindowEnd: ((UUID) -> Void)?
    /// Called after a request to show a page, so its window comes forward: a tab's own window, or the main
    /// window for nil.
    @ObservationIgnored var onShow: ((UUID?) -> Void)?
    /// Whether the tab may change windows now. A sheet on a window holds the move back, so the sheet never loses
    /// its window or ends up over another tab.
    @ObservationIgnored var canMove: (UUID) -> Bool = { _ in true }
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

    /// The main window's tabs in the order of its tab strip.
    var stripTabs: [Tab] {
        windows.tabs.compactMap { id in tabs.first { $0.id == id } }
    }

    /// The tab the main window shows, or nil while it shows the connections list.
    var selection: UUID? { windows.selection }

    /// True for a tab that has a window of its own.
    func isDetached(_ id: UUID) -> Bool {
        windows.detached.contains(id)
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
    /// A tab that is shown goes where `placement` says. Without one, an open tab stays where it is and a new
    /// one is a tab.
    /// The command line passes `commandLine`. Returns true when it started a new session attempt.
    @discardableResult
    func open(
        _ connection: Connection, select shouldSelect: Bool = true, in placement: Placement? = nil, commandLine: Bool = false,
        resolution: ConnectionResolution? = nil
    ) throws -> Bool {
        let show = { [self] (id: UUID) in
            switch placement {
            case .window: detach(id)
            case .tab where isDetached(id): attach(id)
            default: select(id)
            }
        }
        let id = connection.id
        if let existing = sessions[id] {
            // A placement only moves a live session, which keeps the account it connected with.
            if existing.state.isLive, placement == nil, !connection.hasSameAccount(as: existing.attemptConnection) {
                throw ControlFailure(
                    .actionFailed, kind: "session_exists", "This profile has an active session for a different account.",
                    suggestion: "End the existing session before connecting to the edited profile.", disposition: .notDelivered)
            }
            if shouldSelect { show(id) }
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
        if shouldSelect { show(id) }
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

    /// Shows the tab, or the connections list for nil, and brings its window forward: the tab's own window, or
    /// the main window.
    func select(_ id: UUID?) {
        guard id.map({ sessions[$0] != nil }) ?? true else { return }
        arrange { $0.select(id) }
        onShow?(id.flatMap { isDetached($0) ? $0 : nil })
    }

    /// Shows the main window's tab at the zero-based index.
    func select(index: Int) {
        guard windows.tabs.indices.contains(index) else { return }
        arrange { $0.select($0.tabs[index]) }
    }

    /// Moves to the main window's next or previous tab, wrapping around. From the connections list it moves to the first or last tab.
    func selectAdjacent(forward: Bool) {
        arrange { $0.selectAdjacent(forward: forward) }
    }

    /// Gives the tab a window of its own and brings it forward. A shown tab gives way in the main window as a
    /// closed tab does. A tab dragged out comes with the screen point it was dropped at. A tab that may not
    /// move now stays, and its window comes forward.
    func detach(_ id: UUID, at point: CGPoint? = nil) {
        guard sessions[id] != nil else { return }
        if !isDetached(id), canMove(id) {
            arrange { $0.detach(id) }
            onDetach?(id, point)
        }
        onShow?(isDetached(id) ? id : nil)
    }

    /// Puts the tab in the main window, shows it there and brings the main window forward. The tab takes the
    /// place at `index` among the window's other tabs, or the place after the last of them. A tab with a window
    /// of its own returns from it, and one of the main window's tabs changes place. A tab that may not move now
    /// stays, and its window comes forward.
    func attach(_ id: UUID, at index: Int? = nil) {
        guard sessions[id] != nil else { return }
        if canMove(id) { arrange { $0.attach(id, at: index) } }
        onShow?(isDetached(id) ? id : nil)
    }

    /// Undoes a drag: the tab returns to its place in the main window, which shows what it showed before and
    /// comes forward.
    func restore(_ id: UUID, at index: Int, showing shown: UUID?) {
        guard sessions[id] != nil, canMove(id) else { return }
        arrange {
            $0.attach(id, at: index)
            $0.select(shown)
        }
        onShow?(nil)
    }

    /// Returns every tab that has a window of its own to the main window, in the order they opened, and brings
    /// the main window forward. It shows `front`, the tab whose window was in front, or else what it showed.
    func mergeAllWindows(showing front: UUID?) {
        let detached = tabs.map(\.id).filter(isDetached)
        guard !detached.isEmpty else { return }
        let shown = front ?? selection
        arrange {
            for id in detached { $0.attach(id) }
            $0.select(shown)
        }
        onShow?(nil)
    }

    /// Disconnects the session without asking and removes its tab, with its window if it has one. A tab the
    /// main window shows gives way to its right neighbor, then its left neighbor, then the connections list.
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

    /// Changes where the tabs are or what the main window shows, then tells the windows.
    private func arrange(_ change: (inout TabWindows) -> Void) {
        let before = windows
        change(&windows)
        if windows.selection != before.selection { onSelectionChange?(windows.selection) }
        for id in before.detached.subtracting(windows.detached) { onWindowEnd?(id) }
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

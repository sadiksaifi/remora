import AppKit
import Observation
import RemoraControl
import RemoraCore
import SwiftUI

/// The list of saved connections and every action on them: connect, disconnect, add, edit, duplicate, delete.
@MainActor
final class ConnectionsViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate,
    NSMenuDelegate, NSMenuItemValidation
{
    private let connectionStore: ConnectionStore
    private let credentialStore: CredentialStore
    private let sessionTabs: SessionTabs
    private let tableView = ConnectionsTableView()
    private var emptyStateView: NSHostingView<EmptyStateView>!
    private var editorController: NSViewController?
    private var lastSavedEditorAccount: Connection?
    /// The visible connections: filtered by `searchText` and sorted by name.
    private var rows: [Connection] = []

    var searchText = "" {
        didSet { reloadRows() }
    }

    init(connectionStore: ConnectionStore, credentialStore: CredentialStore, sessionTabs: SessionTabs) {
        self.connectionStore = connectionStore
        self.credentialStore = credentialStore
        self.sessionTabs = sessionTabs
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("Use init(connectionStore:credentialStore:sessionTabs:)")
    }

    override func loadView() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("connection"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .inset
        tableView.rowHeight = 52
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.allowsMultipleSelection = true
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(openClickedRow(_:))
        tableView.onReturn = { [weak self] in self?.connect(nil) }
        tableView.menu = contextMenu()
        tableView.setAccessibilityLabel("Connections")
        tableView.setAccessibilityIdentifier("connectionsTable")

        let scrollView = NSScrollView()
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        emptyStateView = NSHostingView(
            rootView: EmptyStateView(kind: .noConnections) { [weak self] in
                self?.newConnection(nil)
            })
        emptyStateView.sizingOptions = []
        emptyStateView.translatesAutoresizingMaskIntoConstraints = false

        let view = NSView()
        view.addSubview(scrollView)
        view.addSubview(emptyStateView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            emptyStateView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            emptyStateView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            emptyStateView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            emptyStateView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
        ])
        self.view = view
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        observeConnections()
        observeSessions()
        // A session can connect while the command line runs Remora without a window. The failure is logged then.
        sessionTabs.onStoreFailure = { [weak self] error in
            guard let self, let window = hostWindow, window.isVisible else { return }
            showAlert("Couldn’t Save Connection", error: error, on: window)
        }
    }

    var initialFirstResponder: NSView {
        tableView
    }

    /// Re-renders relative "last connected" dates, which go stale while the window sits open.
    func refreshDates() {
        reconfigureRows()
    }

    private func reconfigureRows() {
        guard tableView.numberOfRows > 0 else { return }
        tableView.reloadData(
            forRowIndexes: IndexSet(integersIn: 0..<tableView.numberOfRows),
            columnIndexes: [0]
        )
    }

    // MARK: Actions

    @objc func newConnection(_ sender: Any?) {
        presentEditor(
            title: "New Connection", for: Connection(name: "", host: "", username: ""), password: "", isBlank: true)
    }

    /// Opens each target in a tab, or shows its tab or window.
    @objc func connect(_ sender: Any?) {
        open(connectTargets(for: sender))
    }

    /// Opens each target in a tab of the main window. A target that has a window returns to the tabs.
    @objc func openInNewTab(_ sender: Any?) {
        open(connectTargets(for: sender, in: .tab), in: .tab)
    }

    /// Opens each target in a window of its own. A target that has a tab gets a window for it.
    @objc func openInNewWindow(_ sender: Any?) {
        open(connectTargets(for: sender, in: .window), in: .window)
    }

    /// From the context menu, opening applies to rows without a live session. A placement also applies to a
    /// live session that is in the other place.
    private func connectTargets(for sender: Any?, in placement: SessionTabs.Placement? = nil) -> [Connection] {
        let targets = targetRows(for: sender).map { rows[$0] }
        guard isContextMenuItem(sender) else { return targets }
        return targets.filter { target in
            !hasLiveSession(target) || placement.map { ($0 == .window) != sessionTabs.isDetached(target.id) } ?? false
        }
    }

    /// Shows each target's tab or window. A session that ended stays ended. Showing a tab clears the search and
    /// with it the rows, so the targets are read first.
    @objc func showSessionTab(_ sender: Any?) {
        for id in targetRows(for: sender).map({ rows[$0].id }) { sessionTabs.select(id) }
    }

    @objc func disconnect(_ sender: Any?) {
        for connection in targetRows(for: sender).map({ rows[$0] }) where hasLiveSession(connection) {
            sessionTabs.disconnect(connection.id)
        }
    }

    @objc func editConnection(_ sender: Any?) {
        guard let connection = singleTarget(for: sender),
            let password = storedPassword(for: connection)
        else { return }
        presentEditor(title: "Edit Connection", for: connection, password: password)
    }

    @objc func duplicateConnection(_ sender: Any?) {
        guard let connection = singleTarget(for: sender),
            let password = storedPassword(for: connection)
        else { return }
        var copy = connection
        copy.id = UUID()
        copy.name += " copy"
        copy.lastConnected = nil
        presentEditor(title: "Duplicate Connection", for: copy, password: password)
    }

    @objc func delete(_ sender: Any?) {
        let targets = targetRows(for: sender).map { rows[$0] }
        guard let window = hostWindow, let first = targets.first else { return }
        let alert = NSAlert()
        if targets.count == 1 {
            alert.messageText = "Delete “\(first.name)”?"
            alert.informativeText = "This also removes its saved password. You can’t undo this action."
        } else {
            alert.messageText = "Delete \(targets.count) Connections?"
            alert.informativeText = "This also removes their saved passwords. You can’t undo this action."
        }
        let deleteButton = alert.addButton(withTitle: "Delete")
        deleteButton.hasDestructiveAction = true
        deleteButton.setAccessibilityIdentifier("deleteConfirm")
        alert.addButton(withTitle: "Cancel").setAccessibilityIdentifier("deleteCancel")
        alert.window.setAccessibilityIdentifier("deleteConfirmation")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.deleteConnections(confirmed: targets)
        }
    }

    /// Connects the double-clicked row, or shows its tab.
    @objc private func openClickedRow(_ sender: Any?) {
        let row = tableView.clickedRow
        guard row >= 0, row < rows.count else { return }
        open([rows[row]])
    }

    /// The action button reads Disconnect for a live session and Connect otherwise.
    @objc private func actionButtonClicked(_ sender: NSButton) {
        let row = tableView.row(for: sender)
        guard row >= 0, row < rows.count else { return }
        if hasLiveSession(rows[row]) {
            sessionTabs.disconnect(rows[row].id)
        } else {
            open([rows[row]])
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(connect(_:)):
            !connectTargets(for: menuItem).isEmpty
        case #selector(openInNewTab(_:)):
            !connectTargets(for: menuItem, in: .tab).isEmpty
        case #selector(openInNewWindow(_:)):
            !connectTargets(for: menuItem, in: .window).isEmpty
        case #selector(showSessionTab(_:)):
            targetRows(for: menuItem).contains { hasSessionTab(rows[$0]) }
        case #selector(disconnect(_:)):
            targetRows(for: menuItem).contains { hasLiveSession(rows[$0]) }
        case #selector(delete(_:)):
            !targetRows(for: menuItem).isEmpty
        case #selector(editConnection(_:)), #selector(duplicateConnection(_:)):
            targetRows(for: menuItem).count == 1
        default:
            true
        }
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell =
            tableView.makeView(withIdentifier: ConnectionCellView.identifier, owner: self)
            as? ConnectionCellView ?? makeCell()
        let id = rows[row].id
        cell.configure(
            with: rows[row], tab: sessionTabs.tabs.first { $0.id == id },
            isRecording: sessionTabs.session(for: id)?.capture.recordingState.isWriting == true,
            showsAction: row == self.tableView.actionRow
        )
        return cell
    }

    /// Several selected rows show no action button.
    func tableViewSelectionDidChange(_ notification: Notification) {
        tableView.updateHover()
    }

    func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
        rows[row].name
    }

    private func makeCell() -> ConnectionCellView {
        let cell = ConnectionCellView()
        cell.actionButton.target = self
        cell.actionButton.action = #selector(actionButtonClicked(_:))
        return cell
    }

    private func contextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(withTitle: "Open in New Tab", action: #selector(openInNewTab(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Open in New Window", action: #selector(openInNewWindow(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Show Session", action: #selector(showSessionTab(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Disconnect", action: #selector(disconnect(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Edit…", action: #selector(editConnection(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Duplicate", action: #selector(duplicateConnection(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Delete", action: #selector(delete(_:)), keyEquivalent: "")
        for item in menu.items {
            item.target = self
        }
        return menu
    }

    /// Shows only the session actions that apply to at least one target row.
    func menuNeedsUpdate(_ menu: NSMenu) {
        for item in menu.items {
            switch item.action {
            case #selector(openInNewTab(_:)), #selector(openInNewWindow(_:)), #selector(showSessionTab(_:)), #selector(disconnect(_:)):
                item.isHidden = !validateMenuItem(item)
            default:
                break
            }
        }
    }

    /// Context menu actions apply to the clicked row, or to the whole selection when the clicked
    /// row is part of it. Every other sender acts on the selection.
    private func targetRows(for sender: Any?) -> IndexSet {
        let selection = tableView.selectedRowIndexes
        guard let item = sender as? NSMenuItem, item.menu === tableView.menu else { return selection }
        let clicked = tableView.clickedRow
        guard clicked >= 0 else { return [] }
        return selection.contains(clicked) ? selection : [clicked]
    }

    private func isContextMenuItem(_ sender: Any?) -> Bool {
        (sender as? NSMenuItem)?.menu === tableView.menu
    }

    private func hasSessionTab(_ connection: Connection) -> Bool {
        sessionTabs.states[connection.id] != nil
    }

    private func hasLiveSession(_ connection: Connection) -> Bool {
        sessionTabs.states[connection.id]?.isLive ?? false
    }

    /// The main window, also while a session tab shows instead of this list.
    private var hostWindow: NSWindow? {
        parent?.view.window ?? view.window
    }

    /// Sheets attach to the window's content, which stays in the window on every page.
    private var presenter: NSViewController {
        parent ?? self
    }

    private func singleTarget(for sender: Any?) -> Connection? {
        let targets = targetRows(for: sender)
        guard targets.count == 1, let row = targets.first else { return nil }
        return rows[row]
    }

    // MARK: Store

    private func observeConnections() {
        withObservationTracking {
            _ = connectionStore.connections
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.reloadRows()
                self?.observeConnections()
            }
        }
        reloadRows()
    }

    private func observeSessions() {
        withObservationTracking {
            // A row shows its session's one status, which a recording is part of.
            for tab in sessionTabs.tabs { _ = sessionTabs.session(for: tab.id)?.capture.recordingState }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.reconfigureRows()
                self?.observeSessions()
            }
        }
    }

    private func reloadRows() {
        let selectedIDs = Set(tableView.selectedRowIndexes.compactMap { $0 < rows.count ? rows[$0].id : nil })
        let query = searchText.trimmingCharacters(in: .whitespaces)
        rows = connectionStore.connections
            .filter { $0.matches(query) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        tableView.reloadData()
        tableView.selectRowIndexes(
            IndexSet(rows.indices.filter { selectedIDs.contains(rows[$0].id) }),
            byExtendingSelection: false
        )
        tableView.updateHover()

        if connectionStore.connections.isEmpty {
            emptyStateView.rootView.kind = .noConnections
            emptyStateView.setAccessibilityIdentifier("noConnections")
        } else if rows.isEmpty {
            emptyStateView.rootView.kind = .noResults(query)
            emptyStateView.setAccessibilityIdentifier("noSearchResults")
        }
        emptyStateView.isHidden = !rows.isEmpty
        // Stripes fill the empty area below the rows, but would run through the empty state's text.
        tableView.usesAlternatingRowBackgroundColors = !rows.isEmpty
    }

    private func select(id: UUID) {
        reloadRows()
        guard let row = rows.firstIndex(where: { $0.id == id }) else { return }
        tableView.selectRowIndexes([row], byExtendingSelection: false)
        tableView.scrollRowToVisible(row)
        view.window?.makeFirstResponder(tableView)
    }

    /// Opens or shows each connection's tab or window.
    func open(_ connections: [Connection], in placement: SessionTabs.Placement? = nil) {
        for connection in connections {
            do { try sessionTabs.open(connection, in: placement) } catch {
                showAlert("Couldn’t Connect", error: error, on: hostWindow)
                return
            }
        }
    }

    private func storedPassword(for connection: Connection) -> String? {
        do {
            return try connectionStore.password(for: connection, using: credentialStore) ?? ""
        } catch {
            showAlert("Couldn’t Read Password", error: error, on: hostWindow)
            return nil
        }
    }

    /// Saves the connection, then its password. Safe to retry after a partial failure.
    /// Returns the saved connection, or nil after showing why it was not saved.
    @discardableResult
    private func save(_ draft: Connection, password: String, original: Connection, originalPassword: String, isNew: Bool) -> Connection? {
        var connection = draft
        do {
            try sessionTabs.reloadConnections()
            if let current = connectionStore.connections.first(where: { $0.id == connection.id }) {
                let replacingPassword = password != originalPassword
                if replacingPassword, !(lastSavedEditorAccount ?? original).hasSameAccount(as: current) {
                    throw ControlFailure(
                        .actionFailed, kind: "store_failed", "The saved account changed while this editor was open. Reopen it before changing its password.")
                }
                connection = try ConnectionPatch(from: original, to: draft).applying(to: current)
                try connectionStore.update(connection, replacingPassword: replacingPassword)
            } else {
                guard isNew else { throw ControlFailure(.connectionNotFound, "The saved connection was deleted.") }
                try connectionStore.add(connection)
            }
            lastSavedEditorAccount = connection
            sessionTabs.update(connection)
            if password != originalPassword || isNew {
                try connectionStore.setPassword(password, for: connection, using: credentialStore)
            }
        } catch {
            showAlert("Couldn’t Save Connection", error: error, on: editorController?.view.window ?? hostWindow)
            return nil
        }
        dismissEditor()
        select(id: connection.id)
        return connection
    }

    private func deleteConnections(confirmed: [Connection]) {
        do {
            try sessionTabs.reloadConnections()
            let current = Dictionary(uniqueKeysWithValues: connectionStore.connections.map { ($0.id, $0) })
            let remaining = confirmed.filter { current[$0.id] != nil }
            guard remaining.allSatisfy({ profile in current[profile.id].map { profile.hasSameAccount(as: $0) } == true }) else {
                throw ControlFailure(
                    .actionFailed, kind: "store_failed",
                    "A saved account changed while the confirmation was open. Review the current connections before deleting.")
            }
            let ids = Set(remaining.map(\.id))
            try connectionStore.delete(ids: ids)
            for id in ids {
                try credentialStore.removePassword(for: id)
            }
        } catch {
            showAlert("Couldn’t Delete Connection", error: error, on: hostWindow)
        }
    }

    // MARK: Presentation

    /// Only a new connection identifies its VNC server. A duplicate keeps the mode it copied.
    /// - Parameter isBlank: A connection made from nothing. Its sheet detects a Mac and offers Connect.
    private func presentEditor(title: String, for connection: Connection, password: String, isBlank: Bool = false) {
        guard editorController == nil else { return }
        lastSavedEditorAccount = nil
        let isNew = !connectionStore.connections.contains { $0.id == connection.id }
        let editor = ConnectionEditor(
            title: title,
            connection: connection,
            password: password,
            identifyVNCServer: isBlank
                ? { @Sendable host, port in await VNCServerProbe.mode(host: host, port: port) } : nil,
            onCancel: { [weak self] in self?.dismissEditor() },
            onSave: { [weak self] draft, editedPassword in
                self?.save(draft, password: editedPassword, original: connection, originalPassword: password, isNew: isNew)
            },
            onConnect: isBlank
                ? { [weak self] draft, editedPassword in
                    guard let self, let saved = save(draft, password: editedPassword, original: connection, originalPassword: password, isNew: isNew)
                    else { return }
                    open([saved])
                } : nil
        )
        let controller = NSHostingController(rootView: editor)
        controller.sizingOptions = .preferredContentSize
        editorController = controller
        presenter.presentAsSheet(controller)
    }

    private func dismissEditor() {
        guard let editorController else { return }
        presenter.dismiss(editorController)
        self.editorController = nil
    }

    private func showAlert(_ title: String, error: any Error, on window: NSWindow?) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        if let window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

}

extension Connection {
    /// True when the name, host, or username contains the query. An empty query matches everything.
    func matches(_ query: String) -> Bool {
        query.isEmpty
            || name.localizedStandardContains(query)
            || host.localizedStandardContains(query)
            || username.localizedStandardContains(query)
    }
}

/// Shown in place of the list when there is nothing to list.
struct EmptyStateView: View {
    enum Kind: Equatable {
        case noConnections
        case noResults(String)
    }

    var kind: Kind
    let addConnection: () -> Void

    var body: some View {
        switch kind {
        case .noConnections:
            ContentUnavailableView {
                Label("No Connections", systemImage: "desktopcomputer")
            } description: {
                Text("Add a computer to connect to it.")
            } actions: {
                Button("New Connection", action: addConnection)
                    .accessibilityIdentifier("newConnection")
            }
        case .noResults(let query):
            ContentUnavailableView.search(text: query)
        }
    }
}

import AppKit
import RemoraCore
import SwiftUI

/// A window that shows sessions. The main window shows the connections list or one session, and each of its
/// sessions is a tab in the toolbar. A tab that leaves it gets a window that shows only that session, with the
/// connection's name for a title and no tabs. Closing that window closes the session.
/// Native window tabbing is off, so window managers see one window for the tabs of the main window.
/// The main window's toolbar leads with the button that shows the connections list and the tabs. The trailing
/// end of every toolbar holds the shown page's controls: search on the connections list, agent control and
/// capture on a session, then More.
@MainActor
final class TabWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSSearchFieldDelegate,
    NSMenuItemValidation, NSMenuDelegate, NSDraggingSource
{
    private static let tabsItem = NSToolbarItem.Identifier("tabs")
    private static let connectionsItem = NSToolbarItem.Identifier("connections")
    private static let agentItem = NSToolbarItem.Identifier("agent")
    private static let captureItem = NSToolbarItem.Identifier("capture")
    private static let searchItem = NSToolbarItem.Identifier("search")
    private static let moreItem = NSToolbarItem.Identifier("more")
    /// Below this window width the capture group leaves the toolbar and the agent button keeps only its icon.
    /// The capture commands stay in the More menu.
    private static let compactWidth: CGFloat = 640
    /// Whether the toolbar last showed its compact set of controls.
    private var shownCompact = false
    /// Narrower than the search field's minimum, so the toolbar shows the collapsed search button.
    private static let collapsedSearchWidth: CGFloat = 30
    private static let expandedSearchWidth: CGFloat = 240
    /// A filter that is not being edited keeps this width in a compact toolbar, beside the tabs.
    private static let compactFilterWidth: CGFloat = 96
    /// The pasteboard type of a dragged tab. Its string is the tab's connection ID.
    private static let tabType = NSPasteboard.PasteboardType("com.peblon.remora.tab")
    /// How far the pointer moves with a tab pressed before the tab drags.
    private static let dragDistance: CGFloat = 4
    /// How far past the toolbar the pointer goes before a dragged tab becomes a window.
    private static let tearDistance: CGFloat = 12

    private let sessionTabs: SessionTabs
    /// The tab this window belongs to, or nil in the main window.
    let detachedTab: UUID?
    /// Nil in a tab's own window.
    private let connectionsViewController: ConnectionsViewController?
    /// Holds the shown page: the connections list or one session tab.
    private let pageViewController = NSViewController()
    private var currentPage: NSViewController?
    private let tabsToolbarItem = NSToolbarItem(itemIdentifier: TabWindowController.tabsItem)
    private let tabStrip: NSHostingView<SessionTabStrip>
    private let tabStripLayout = SessionTabStripLayout()
    private let tabStripWidth: NSLayoutConstraint
    private let connectionsToolbarItem = NSToolbarItem(itemIdentifier: TabWindowController.connectionsItem)
    private let connectionsButton = NSButton()
    private let agentToolbarItem = NSToolbarItem(itemIdentifier: TabWindowController.agentItem)
    private let agentButton = NSHostingView(rootView: AgentControlButton())
    private let captureToolbarItem = NSToolbarItem(itemIdentifier: TabWindowController.captureItem)
    /// Capture Keyboard, Take Screenshot, and Start or Stop Recording, in that order.
    private let captureControl = NSSegmentedControl()
    private let searchToolbarItem = NSSearchToolbarItem(itemIdentifier: TabWindowController.searchItem)
    private let searchWidth: NSLayoutConstraint
    private let moreToolbarItem = NSMenuToolbarItem(itemIdentifier: TabWindowController.moreItem)
    private var callout: NSPopover?
    /// The control state the toolbar last showed, which tells an agent's change from a change of tab.
    private var shownControl: (tab: UUID, state: SessionControl.State, agent: String)?
    private var shownCapture: CaptureControls?
    /// Window > a separator and tab 1 through 9 of the main window, hidden past the last tab and while a tab's
    /// own window is in front.
    static let tabMenuItems: [NSMenuItem] =
        [.separator()]
        + (1...9).map { number in
            let item = NSMenuItem(title: "Tab \(number)", action: #selector(showTab(_:)), keyEquivalent: "\(number)")
            item.keyEquivalentModifierMask = [.control, .option, .command]
            item.tag = number - 1
            item.isHidden = true
            return item
        }
    private var eventMonitor: Any?
    /// The tab under a pressed mouse button and where the press began, until the press ends or drags the tab.
    private var pressedTab: (id: UUID, location: NSPoint)?
    /// The tab being dragged with its session, its place in the strip and the tab the window showed when the
    /// drag began, and its picture while it is in the strip.
    private var draggedTab: (id: UUID, session: SessionViewController, index: Int, shown: UUID?, image: NSImage)?

    /// The main window.
    convenience init(connectionStore: ConnectionStore, credentialStore: CredentialStore, sessionTabs: SessionTabs) {
        let connections = ConnectionsViewController(connectionStore: connectionStore, credentialStore: credentialStore, sessionTabs: sessionTabs)
        self.init(sessionTabs: sessionTabs, detachedTab: nil, connectionsViewController: connections)
    }

    /// A tab's own window. `place` gives it its size and its place on screen before the session moves in, so a
    /// session that fits its window asks the remote computer for one size and not several.
    convenience init(sessionTabs: SessionTabs, tab: UUID, place: (TabWindowController) -> Void) {
        self.init(sessionTabs: sessionTabs, detachedTab: tab, connectionsViewController: nil)
        place(self)
        showPage(tab)
    }

    private init(sessionTabs: SessionTabs, detachedTab: UUID?, connectionsViewController: ConnectionsViewController?) {
        self.sessionTabs = sessionTabs
        self.detachedTab = detachedTab
        self.connectionsViewController = connectionsViewController
        currentPage = connectionsViewController
        tabStrip = NSHostingView(rootView: SessionTabStrip(tabs: sessionTabs, layout: tabStripLayout))
        tabStripWidth = tabStrip.widthAnchor.constraint(
            lessThanOrEqualToConstant: SessionTabStrip.idealTabWidth
        )
        searchWidth = searchToolbarItem.searchField.widthAnchor.constraint(equalToConstant: Self.collapsedSearchWidth)
        let size = NSSize(width: 960, height: 640)
        pageViewController.view = NSView(frame: NSRect(origin: .zero, size: size))
        // No full-size content view: with the content under the toolbar, AppKit shows the toolbar
        // background only while the pointer is in the title bar. Below it, the background always shows.
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Connections"
        window.isReleasedWhenClosed = false
        // Sessions are tabs inside the main window. Native tabs are separate windows, so window
        // managers such as AeroSpace, yabai and Rectangle would see one window per session.
        window.tabbingMode = .disallowed
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.contentViewController = pageViewController
        window.setContentSize(size)
        super.init(window: window)
        shouldCascadeWindows = false
        window.delegate = self
        if let connectionsViewController {
            pageViewController.addChild(connectionsViewController)
            embed(connectionsViewController.view)
        }

        configureToolbarItems()
        // Toolbars with one identifier share their items.
        let toolbar = NSToolbar(identifier: detachedTab == nil ? "Main" : "Session")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.allowsDisplayModeCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        // 480 x 320 with the 52 pt toolbar. The toolbar adds its height to a frame minimum when it attaches.
        window.contentMinSize = NSSize(width: 480, height: 268)
        // Place the window only once the toolbar has its height. A frame restored earlier grows
        // when the toolbar attaches, and Zoom then treats the pre-toolbar frame as the user's size.
        if let connectionsViewController {
            window.center()
            window.setFrameAutosaveName("Connections")
            window.initialFirstResponder = connectionsViewController.initialFirstResponder
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown, .leftMouseDragged, .leftMouseUp]) {
                [weak self] event in
                let consumed = MainActor.assumeIsolated { self?.consume(event) ?? false }
                return consumed ? nil : event
            }
        }
        // A hand-over in progress is not part of a tab's state, so the agent button follows the session itself.
        NotificationCenter.default.addObserver(
            self, selector: #selector(controlDidChange(_:)), name: SessionViewController.controlDidChange, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowOcclusionDidChange(_:)), name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        observeTabs()
        observeRecording()
        updateChrome()
    }

    required init?(coder: NSCoder) {
        fatalError("Use init(connectionStore:credentialStore:sessionTabs:)")
    }

    /// The tabs of this window's strip. A tab's own window has none.
    private var tabs: [SessionTabs.Tab] { detachedTab == nil ? sessionTabs.stripTabs : [] }
    /// The shown tab, or nil while the connections list shows.
    private var selection: UUID? { detachedTab ?? sessionTabs.selection }
    private var shownTab: SessionTabs.Tab? { sessionTabs.tabs.first { $0.id == selection } }
    private var selectedSession: SessionViewController? { selection.flatMap { sessionTabs.session(for: $0) } }

    isolated deinit {
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
    }

    /// Handles the secondary clicks that the toolbar would otherwise take, and starts the drag of a tab.
    /// Returns true for an event it consumed.
    private func consume(_ event: NSEvent) -> Bool {
        switch event.type {
        case .rightMouseDown:
            return showTabMenu(for: event)
        case .leftMouseDown where event.modifierFlags.contains(.control):
            return showTabMenu(for: event)
        case .leftMouseDown:
            pressedTab = tab(at: event).map { ($0, event.locationInWindow) }
        case .leftMouseDragged:
            guard let pressedTab, event.window === tabStrip.window, canChangeTabs else { break }
            let location = event.locationInWindow
            guard hypot(location.x - pressedTab.location.x, location.y - pressedTab.location.y) >= Self.dragDistance else { break }
            self.pressedTab = nil
            beginDrag(of: pressedTab.id, with: event)
            return true
        default:
            pressedTab = nil
        }
        return false
    }

    /// The tab of the strip under a mouse event.
    private func tab(at event: NSEvent) -> UUID? {
        guard event.window != nil, event.window === tabStrip.window, !tabStrip.isHiddenOrHasHiddenAncestor else { return nil }
        let point = tabStrip.convert(event.locationInWindow, from: nil)
        return tabStrip.bounds.contains(point) ? tabStripLayout.tab(at: point, among: tabs.map(\.id)) : nil
    }

    // MARK: Pages

    private func embed(_ view: NSView) {
        // A session's view leaves its old window before it takes this window's size, so it measures the size
        // against this window's screen.
        view.removeFromSuperview()
        view.frame = pageViewController.view.bounds
        view.autoresizingMask = [.width, .height]
        pageViewController.view.addSubview(view)
    }

    /// Swaps the shown page. A hidden session's desktop leaves the window, which stops its rendering,
    /// keyboard capture, and pressed keys and buttons.
    func showPage(_ selection: UUID?) {
        let page: NSViewController? = selection.flatMap { sessionTabs.session(for: $0) } ?? connectionsViewController
        guard page !== currentPage else { return }
        // An open More menu was built for the page that is leaving.
        moreToolbarItem.menu.cancelTrackingWithoutAnimation()
        resetSearch()
        // A tab that moved to or from its own window took its view along.
        if let view = currentPage?.view, view.superview === pageViewController.view { view.removeFromSuperview() }
        currentPage = page
        if let page {
            if page.parent !== pageViewController {
                page.removeFromParent()
                pageViewController.addChild(page)
            }
            embed(page.view)
        }
        window?.contentView?.layoutSubtreeIfNeeded()
        updateChrome()
        if let session = page as? SessionViewController {
            session.didShow()
        } else if let connectionsViewController {
            window?.makeFirstResponder(connectionsViewController.initialFirstResponder)
        }
    }

    /// Tab changes wait while a sheet is open, so a sheet never belongs to a hidden tab.
    var canChangeTabs: Bool {
        window?.attachedSheet == nil
    }

    func select(_ id: UUID?) {
        guard canChangeTabs else { return }
        sessionTabs.select(id)
    }

    private func close(_ id: UUID) {
        guard canChangeTabs else { return }
        sessionTabs.close(id)
    }

    private func observeTabs() {
        withObservationTracking {
            _ = (tabs, shownTab)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.updateChrome()
                self?.observeTabs()
            }
        }
    }

    /// The record button follows the shown session's recording, which also starts and stops from the command line.
    private func observeRecording() {
        withObservationTracking {
            _ = selectedSession?.capture.recordingState
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.updateCaptureControls()
                self?.observeRecording()
            }
        }
    }

    private var isCompact: Bool {
        guard let window else { return false }
        return window.frame.width < Self.compactWidth
    }

    /// Shows the controls of the shown page. The tab strip and the Connections button show only while tabs are
    /// open, and without tabs the window title takes their place. The window title always names the shown page
    /// for the Window menu and accessibility.
    private func updateChrome() {
        guard let window else { return }
        let tabs = self.tabs
        let session = selectedSession
        shownCompact = isCompact
        searchWidth.constant = searchFieldWidth
        // A compact toolbar has no room for the tabs or the title beside the search field while it has the keyboard.
        let searchTakesToolbar = isCompact && session == nil && searchWidth.constant == Self.expandedSearchWidth
        tabsToolbarItem.isHidden = tabs.isEmpty || searchTakesToolbar
        connectionsToolbarItem.isHidden = tabs.isEmpty || searchTakesToolbar
        // A lone shown tab is its pill alone, without the track.
        tabStrip.rootView.showsTrack = tabs.count != 1 || session == nil
        connectionsButton.state = session == nil ? .on : .off
        searchToolbarItem.isHidden = session != nil
        captureToolbarItem.isHidden = session == nil || isCompact
        updateAgentControl()
        reportToolbarReveal()
        window.titleVisibility = tabs.isEmpty && !searchTakesToolbar ? .visible : .hidden
        window.title = shownTab.map { tab in tab.display.map { "\(tab.title) – \($0)" } ?? tab.title } ?? "Connections"
        if window.isMainWindow { updateTabMenuItems() }
        // In a compact toolbar the tabs beside the shown one keep only their icon.
        let restingAsIcons = isCompact && session != nil
        tabStrip.rootView.isCompact = restingAsIcons
        tabStripWidth.constant = SessionTabStrip.idealWidth(forTabCount: tabs.count, restingAsIcons: restingAsIcons)
        updateCaptureControls()
    }

    /// The Window menu lists the main window's tabs while its commands act on them.
    private func updateTabMenuItems() {
        let tabs = self.tabs
        for item in Self.tabMenuItems {
            if item.isSeparatorItem {
                item.isHidden = tabs.isEmpty
            } else {
                item.isHidden = !tabs.indices.contains(item.tag)
                if tabs.indices.contains(item.tag) { item.title = tabs[item.tag].title }
            }
        }
    }

    // MARK: Full screen toolbar

    /// Full screen moves the toolbar into a window of its own, which is on screen only while the pointer
    /// at the top edge reveals it.
    @objc private func windowOcclusionDidChange(_ notification: Notification) {
        guard let toolbarWindow, toolbarWindow !== window, notification.object as? NSWindow === toolbarWindow else { return }
        reportToolbarReveal()
    }

    /// The window that holds the toolbar: this window, or in full screen a window of its own. A tab's own
    /// window has no tab strip, so there the capture control tells which.
    private var toolbarWindow: NSWindow? { tabStrip.window ?? captureControl.window }

    /// Tells the shown session whether the revealed toolbar covers the top of the remote screen.
    private func reportToolbarReveal() {
        // A closing window no longer holds its session, which may show in another window by now.
        (currentPage as? SessionViewController)?.toolbarRevealed(toolbarWindow !== window && toolbarWindow?.occlusionState.contains(.visible) == true)
    }

    // MARK: Agent control

    @objc private func controlDidChange(_ notification: Notification) {
        guard let session = notification.object as? SessionViewController, session === selectedSession else { return }
        updateAgentControl()
    }

    /// The agent button exists only once a program has controlled the shown session.
    /// A change on the shown tab, as opposed to a change of tab, shows the callout that explains it.
    private func updateAgentControl() {
        let session = selectedSession
        let control = session?.control
        let state = control?.state ?? .idle
        let button = AgentControlButton(
            state: state,
            isTransferring: control?.isTransferring == true,
            agent: session?.agentName ?? "",
            isEnabled: control?.canTakeOver == true || (control?.canResume == true && session?.isConnected == true),
            showsTitle: !isCompact,
            action: { [weak session] in session?.toggleAgentControl() }
        )
        agentToolbarItem.style = button.isProminent ? .prominent : .plain
        agentToolbarItem.backgroundTintColor = button.isProminent ? .systemBlue : nil
        agentButton.rootView = button
        agentToolbarItem.isHidden = state == .idle
        let previous = shownControl
        shownControl = session.map { ($0.connection.id, state, $0.agentName) }
        guard let session, let previous, previous.tab == session.connection.id else { return closeCallout() }
        guard previous.state != state || (state == .active && previous.agent != session.agentName) else { return }
        switch (previous.state, state) {
        // A second program that takes the input is news as well.
        case (.idle, .active), (.active, .active): showCallout(.inControl, agent: session.agentName)
        case (.active, .stopped), (.paused, .stopped): showCallout(.stopped, agent: session.agentName)
        default: closeCallout()
        }
    }

    /// A stock popover under the agent button, closed again after four seconds. Full screen hides the toolbar
    /// and shows the same news in a capsule over the remote screen instead.
    private func showCallout(_ kind: AgentControlCallout.Kind, agent: String) {
        closeCallout()
        guard let window, window.isVisible, !window.styleMask.contains(.fullScreen) else { return }
        // The button may have joined the toolbar in this pass.
        window.layoutIfNeeded()
        guard agentButton.window === window else { return }
        let content = NSHostingController(rootView: AgentControlCallout(kind: kind, agent: agent))
        content.sizingOptions = .preferredContentSize
        let popover = NSPopover()
        popover.behavior = .applicationDefined
        popover.contentViewController = content
        popover.show(relativeTo: agentButton.bounds, of: agentButton, preferredEdge: .maxY)
        callout = popover
        Task { @MainActor [weak self, weak popover] in
            try? await Task.sleep(for: SessionNotices.duration)
            guard let self, let popover, callout === popover else { return }
            closeCallout()
        }
    }

    private func closeCallout() {
        callout?.close()
        callout = nil
    }

    // MARK: Actions

    @objc func newConnection(_ sender: Any?) {
        connectionsViewController?.newConnection(sender)
    }

    /// Search belongs to the connections list, so Find shows the list first.
    @objc func startSearch(_ sender: Any?) {
        guard let connectionsViewController else { return }
        select(nil)
        guard currentPage === connectionsViewController else { return }
        // A session hides the search item. The toolbar puts the field back in the window in its next layout.
        window?.layoutIfNeeded()
        searchToolbarItem.beginSearchInteraction()
        updateSearchWidth()
    }

    @objc func showHome(_ sender: Any?) {
        select(nil)
        // The button toggled itself on the click. It shows the page, not the click.
        connectionsButton.state = selection == nil ? .on : .off
    }

    @objc func showPreviousTab(_ sender: Any?) {
        guard canChangeTabs else { return }
        sessionTabs.selectAdjacent(forward: false)
    }

    @objc func showNextTab(_ sender: Any?) {
        guard canChangeTabs else { return }
        sessionTabs.selectAdjacent(forward: true)
    }

    @objc func showTab(_ sender: NSMenuItem) {
        guard canChangeTabs else { return }
        sessionTabs.select(index: sender.tag)
    }

    /// Gives the shown tab, or the tab whose menu the item is in, a window of its own.
    @objc func moveTabToNewWindow(_ sender: Any?) {
        guard let id = (sender as? NSMenuItem)?.representedObject as? UUID ?? selection, canMoveToNewWindow(id) else { return }
        sessionTabs.detach(id)
    }

    private func canMoveToNewWindow(_ id: UUID) -> Bool {
        canChangeTabs && tabs.contains { $0.id == id }
    }

    @objc func closeTab(_ sender: Any?) {
        guard let id = (sender as? NSMenuItem)?.representedObject as? UUID ?? selection else { return }
        close(id)
    }

    /// Take Over, which validation retitles Resume while the tab is paused or stopped.
    @objc func toggleAgentControl(_ sender: Any?) { targetSession(sender)?.toggleAgentControl() }
    @objc func stopAgentControl(_ sender: Any?) {
        guard let session = targetSession(sender) else { return }
        Task { do { try await session.handoverAgentControl(.stop) } catch { NSApp.presentError(error) } }
    }
    @objc func stopAllAgentControl(_ sender: Any?) {
        let targets = sessionTabs.tabs.compactMap { sessionTabs.session(for: $0.id) }
        Task {
            for session in targets {
                do { try await session.handoverAgentControl(.stop) } catch { NSApp.presentError(error) }
            }
        }
    }

    @objc func disconnectSession(_ sender: Any?) { targetSession(sender)?.disconnectSession() }
    @objc func reconnectSession(_ sender: Any?) { selectedSession?.reconnect() }
    @objc func sendCtrlAltDelete(_ sender: Any?) { selectedSession?.sendCtrlAltDelete() }
    @objc func releaseKeyboardCapture(_ sender: Any?) { selectedSession?.releaseKeyboardCapture() }
    @objc func takeScreenshot(_ sender: Any?) { targetSession(sender)?.captureScreenshot(copyToClipboard: false) }
    @objc func copyScreenshot(_ sender: Any?) { targetSession(sender)?.captureScreenshot(copyToClipboard: true) }
    /// A menu item does what its title said when its menu opened, or nothing: the command-line tool may have
    /// started or stopped the recording since.
    @objc func toggleRecording(_ sender: Any?) {
        guard let session = targetSession(sender) else { return }
        if let item = sender as? NSMenuItem, item.tag != recordingCommand(for: session).rawValue { return }
        session.toggleRecording()
    }
    /// A tab's menu stops a recording and never starts one. A recording that has ended ignores the request.
    @objc private func stopRecording(_ sender: Any?) {
        guard let session = targetSession(sender) else { return }
        Task { await session.stopRecording() }
    }
    @objc func zoomDesktopToFit(_ sender: Any?) { targetSession(sender)?.setActualSize(false) }
    @objc func showDesktopActualSize(_ sender: Any?) { targetSession(sender)?.setActualSize(true) }
    @objc func showNextDisplay(_ sender: Any?) { selectedSession?.selectAdjacentDisplay(forward: true) }
    @objc func showPreviousDisplay(_ sender: Any?) { selectedSession?.selectAdjacentDisplay(forward: false) }

    /// True while the shown session's desktop receives the keys. The session reports each change, which
    /// covers a window that is no longer the key window and an agent that holds the input.
    private var hasKeyboard: Bool {
        shownTab?.isKeyboardCaptured == true
    }

    /// Gives the shown session's desktop the keyboard, or takes it back.
    @objc func toggleKeyboardCapture(_ sender: Any?) {
        guard let session = selectedSession else { return }
        if hasKeyboard { session.releaseKeyboardCapture() } else { session.focusDesktop() }
    }

    /// A global setting, so every session shows the same state.
    @objc func toggleShowKeyPresses(_ sender: Any?) {
        do { try AppSettings.update { $0.showKeyPresses = !($0.showKeyPresses ?? false) } } catch {
            NSApplication.shared.presentError(error)
        }
    }

    @objc private func chooseDisplay(_ sender: NSMenuItem) {
        guard let display = sender.representedObject as? UInt32, let session = selectedSession else { return }
        let displays = session.displays
        guard displays.pendingID != nil || displays.selectedID != display else { return }
        if case .failure = session.selectDisplay(display) { NSSound.beep() }
    }

    /// The Display section of the More menu, or nothing while the remote reports at most one display.
    private func displayItems(for session: SessionViewController) -> [NSMenuItem] {
        let displays = session.displays
        guard displays.displays.count > 1 else { return [] }
        let shown = displays.pendingID ?? displays.selectedID
        return [.sectionHeader(title: "Display")]
            + displays.ordered.map { display in
                let item = NSMenuItem(title: displays.name(of: display.id) ?? "", action: #selector(chooseDisplay(_:)), keyEquivalent: "")
                item.subtitle = "\(display.size.width) × \(display.size.height)" + (display.isMain ? " · Main" : "")
                item.target = self
                item.representedObject = display.id
                item.state = display.id == shown ? .on : .off
                return item
            }
    }

    /// Zoom to Fit and Actual Size, for the View menu and the More menu. Validation sets their checkmarks.
    static func makeZoomItems() -> [NSMenuItem] {
        [
            NSMenuItem(title: "Zoom to Fit", action: #selector(zoomDesktopToFit(_:)), keyEquivalent: ""),
            NSMenuItem(title: "Actual Size", action: #selector(showDesktopActualSize(_:)), keyEquivalent: ""),
        ]
    }

    /// Capture Keyboard and Show Key Presses, for the Session menu and the More menu. Validation sets their checkmarks.
    static func makeKeyboardItems() -> [NSMenuItem] {
        [
            NSMenuItem(title: "Capture Keyboard", action: #selector(toggleKeyboardCapture(_:)), keyEquivalent: ""),
            NSMenuItem(title: "Show Key Presses", action: #selector(toggleShowKeyPresses(_:)), keyEquivalent: ""),
        ]
    }

    /// Take Screenshot, Copy Screenshot, and Start Recording, for the Session menu and the More menu.
    /// Copy Screenshot is a visible item, because an alternate would only show while holding all four modifiers.
    /// Validation retitles the recording item while a recording runs or finishes.
    static func makeCaptureItems() -> [NSMenuItem] {
        let chord: NSEvent.ModifierFlags = [.control, .option, .command]
        let take = NSMenuItem(title: "Take Screenshot", action: #selector(takeScreenshot(_:)), keyEquivalent: "s")
        take.keyEquivalentModifierMask = chord
        let copy = NSMenuItem(title: "Copy Screenshot", action: #selector(copyScreenshot(_:)), keyEquivalent: "s")
        copy.keyEquivalentModifierMask = chord.union(.shift)
        let record = NSMenuItem(title: "Start Recording", action: #selector(toggleRecording(_:)), keyEquivalent: "r")
        record.keyEquivalentModifierMask = chord
        return [take, copy, record]
    }

    var canStopAnyAgent: Bool {
        sessionTabs.tabs.contains { sessionTabs.session(for: $0.id)?.control.canStop == true }
    }

    /// Take Over or Resume and Stop Agent Control for one tab, leaving out the items that don't apply.
    /// For the tab's menu and the menu bar item's menu.
    func agentControlItems(for id: UUID) -> [NSMenuItem] {
        guard let control = sessionTabs.session(for: id)?.control else { return [] }
        var items: [NSMenuItem] = []
        func add(_ title: String, _ action: Selector, _ applies: Bool) {
            guard applies else { return }
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = id
            items.append(item)
        }
        add(
            control.canResume ? "Resume" : "Take Over", #selector(toggleAgentControl(_:)),
            control.canTakeOver || (control.canResume && sessionTabs.session(for: id)?.isConnected == true))
        add("Stop Agent Control", #selector(stopAgentControl(_:)), control.canStop)
        return items
    }

    /// An item from a tab's own menu names its tab. Other items act on the shown tab.
    private func targetSession(_ sender: Any?) -> SessionViewController? {
        if let id = (sender as? NSMenuItem)?.representedObject as? UUID { return sessionTabs.session(for: id) }
        return selectedSession
    }

    // MARK: Validation

    /// Its raw value is the tag of a validated recording menu item. An item that was never validated has tag 0.
    private enum RecordingCommand: Int {
        case start = 1
        case stop, finishing
    }

    private func recordingCommand(for session: SessionViewController?) -> RecordingCommand {
        switch session?.capture.recordingState {
        case .recording: .stop
        case .finishing: .finishing
        default: .start
        }
    }

    private func canCapture(_ session: SessionViewController?) -> Bool {
        session?.isConnected == true && session?.displayIsReady == true
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let session = targetSession(menuItem)
        switch menuItem.action {
        case #selector(showHome(_:)):
            return canChangeTabs
        case #selector(startSearch(_:)):
            return connectionsViewController != nil && (currentPage === connectionsViewController || canChangeTabs)
        case #selector(showPreviousTab(_:)), #selector(showNextTab(_:)):
            return !tabs.isEmpty && canChangeTabs
        case #selector(showTab(_:)):
            let tabs = self.tabs
            menuItem.state =
                tabs.indices.contains(menuItem.tag) && tabs[menuItem.tag].id == selection
                ? .on : .off
            return tabs.indices.contains(menuItem.tag) && canChangeTabs
        case #selector(closeTab(_:)):
            // The Session menu's item names what closes: the shown tab, or a tab's own window.
            if menuItem.representedObject == nil { menuItem.title = detachedTab == nil ? "Close Tab" : "Close Window" }
            return session != nil && canChangeTabs
        case #selector(moveTabToNewWindow(_:)):
            return ((menuItem.representedObject as? UUID) ?? selection).map(canMoveToNewWindow) ?? false
        case #selector(toggleKeyboardCapture(_:)):
            menuItem.state = hasKeyboard ? .on : .off
            return session?.isConnected == true
        case #selector(chooseDisplay(_:)), #selector(showNextDisplay(_:)), #selector(showPreviousDisplay(_:)):
            return selectedSession?.canChooseDisplay == true
        case #selector(zoomDesktopToFit(_:)), #selector(showDesktopActualSize(_:)):
            let actualSize = session?.showsActualSize == true
            menuItem.state = (menuItem.action == #selector(showDesktopActualSize(_:))) == actualSize ? .on : .off
            return session?.canChooseZoom == true
        case #selector(toggleShowKeyPresses(_:)):
            menuItem.state = AppSettings.showKeyPresses ? .on : .off
            return true
        case #selector(toggleAgentControl(_:)):
            let resumable = session?.control.canResume == true
            menuItem.title = resumable ? "Resume" : "Take Over"
            return resumable ? session?.isConnected == true : session?.control.canTakeOver == true
        case #selector(stopAgentControl(_:)): return session?.control.canStop == true
        case #selector(stopAllAgentControl(_:)): return canStopAnyAgent
        case #selector(disconnectSession(_:)):
            return session?.canDisconnect ?? false
        case #selector(reconnectSession(_:)):
            return session?.canReconnect ?? false
        case #selector(sendCtrlAltDelete(_:)):
            return session?.isConnected == true && session?.control.allowsHumanInput == true
        case #selector(releaseKeyboardCapture(_:)):
            return hasKeyboard
        case #selector(takeScreenshot(_:)), #selector(copyScreenshot(_:)):
            return canCapture(session)
        case #selector(stopRecording(_:)):
            return recordingCommand(for: session) == .stop
        case #selector(toggleRecording(_:)):
            let command = recordingCommand(for: session)
            menuItem.tag = command.rawValue
            switch command {
            case .stop:
                menuItem.title = "Stop Recording"
                return true
            case .finishing:
                menuItem.title = "Finishing Recording\u{2026}"
                return false
            case .start:
                menuItem.title = "Start Recording"
                return canCapture(session)
            }
        default:
            return true
        }
    }

    private struct CaptureControls: Equatable {
        var hasKeyboard: Bool
        var isConnected: Bool
        var canCapture: Bool
        var recording: RecordingCommand
    }

    /// The capture group follows the same rules as the menu items with the same actions. A click selects its
    /// segment, so `afterClick` puts back what the session says: only Capture Keyboard stays selected, while
    /// the desktop has the keyboard. Otherwise the control changes only when the session does.
    private func updateCaptureControls(afterClick: Bool = false) {
        let session = selectedSession
        let controls = CaptureControls(
            hasKeyboard: hasKeyboard, isConnected: session?.isConnected == true, canCapture: canCapture(session),
            recording: recordingCommand(for: session))
        guard afterClick || controls != shownCapture else { return }
        captureControl.setSelected(controls.hasKeyboard, forSegment: 0)
        captureControl.setSelected(false, forSegment: 1)
        captureControl.setSelected(false, forSegment: 2)
        captureControl.setEnabled(controls.isConnected, forSegment: 0)
        captureControl.setEnabled(controls.canCapture, forSegment: 1)
        let command = controls.recording
        if command != shownCapture?.recording {
            let title =
                switch command {
                case .start: "Start Recording"
                case .stop: "Stop Recording"
                case .finishing: "Finishing Recording"
                }
            captureControl.setToolTip(title, forSegment: 2)
            captureControl.setImage(
                command == .stop
                    ? NSImage(systemSymbolName: "stop.circle", accessibilityDescription: title)?
                        .withSymbolConfiguration(.init(paletteColors: [.systemRed]))
                    : NSImage(systemSymbolName: "record.circle", accessibilityDescription: title),
                forSegment: 2)
        }
        captureControl.setEnabled(command == .stop || (command == .start && controls.canCapture), forSegment: 2)
        shownCapture = controls
    }

    /// The clicked segment is the one whose selection no longer matches the session.
    @objc private func captureControlClicked(_ sender: NSSegmentedControl) {
        let session = selectedSession
        if sender.isSelected(forSegment: 1) {
            session?.captureScreenshot(copyToClipboard: false)
        } else if sender.isSelected(forSegment: 2) {
            session?.toggleRecording()
        } else if sender.isSelected(forSegment: 0) != hasKeyboard {
            toggleKeyboardCapture(sender)
        }
        updateCaptureControls(afterClick: true)
    }

    // MARK: Menus

    /// The More menu is built each time it opens, for the shown page. New Connection always leads it.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        // The toolbar takes the first item of this menu for the button's title and leaves it out of the open menu.
        defer { menu.insertItem(NSMenuItem(), at: 0) }
        if connectionsViewController != nil {
            menu.addItem(withTitle: "New Connection…", action: #selector(newConnection(_:)), keyEquivalent: "n").target = self
        }
        guard let session = selectedSession else {
            let connections = [
                NSMenuItem(title: "Open", action: #selector(ConnectionsViewController.connect(_:)), keyEquivalent: "o"),
                NSMenuItem(title: "Open in New Tab", action: #selector(ConnectionsViewController.openInNewTab(_:)), keyEquivalent: ""),
                NSMenuItem(title: "Open in New Window", action: #selector(ConnectionsViewController.openInNewWindow(_:)), keyEquivalent: ""),
                NSMenuItem(title: "Edit Connection…", action: #selector(ConnectionsViewController.editConnection(_:)), keyEquivalent: ""),
                NSMenuItem(title: "Duplicate", action: #selector(ConnectionsViewController.duplicateConnection(_:)), keyEquivalent: "d"),
                NSMenuItem(
                    title: "Delete", action: #selector(ConnectionsViewController.delete(_:)),
                    keyEquivalent: String(UnicodeScalar(NSBackspaceCharacter)!)),
            ]
            for item in connections { item.target = connectionsViewController }
            add([connections], to: menu)
            return
        }
        let close = NSMenuItem(title: detachedTab == nil ? "Close Tab" : "Close Window", action: #selector(closeTab(_:)), keyEquivalent: "w")
        close.keyEquivalentModifierMask = [.control, .option, .command]
        var ending = [close]
        if session.canDisconnect {
            ending.insert(NSMenuItem(title: "Disconnect", action: #selector(disconnectSession(_:)), keyEquivalent: ""), at: 0)
        }
        if session.control.canStop {
            ending.insert(NSMenuItem(title: "Stop Agent Control", action: #selector(stopAgentControl(_:)), keyEquivalent: ""), at: 0)
        }
        let groups = [
            displayItems(for: session),
            session.canChooseZoom ? Self.makeZoomItems() : [],
            Self.makeKeyboardItems(),
            Self.makeCaptureItems(),
            [NSMenuItem(title: "Send Ctrl-Alt-Delete", action: #selector(sendCtrlAltDelete(_:)), keyEquivalent: "")],
            ending,
        ]
        for item in groups.joined() { item.target = self }
        add(groups, to: menu)
    }

    /// Adds each group that has items after a separator.
    private func add(_ groups: [[NSMenuItem]], to menu: NSMenu) {
        for group in groups where !group.isEmpty {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            for item in group { menu.addItem(item) }
        }
    }

    /// The toolbar takes secondary clicks for its own menu before the strip's views see them.
    private func showTabMenu(for event: NSEvent) -> Bool {
        guard let id = tab(at: event) else { return false }
        NSMenu.popUpContextMenu(tabMenu(for: id), with: event, for: tabStrip)
        return true
    }

    /// Opens a tab's menu under the tab, for VoiceOver. The menu opens on the next turn of the main loop,
    /// because `popUp` returns only when the menu closes and the accessibility action must return before that.
    /// A run loop block carries it: a main-actor task would hold up every other task until the menu closes.
    private func showTabMenu(forTab id: UUID) {
        RunLoop.main.perform { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let frame = self.tabStripLayout.frame(of: id) else { return }
                self.tabMenu(for: id).popUp(positioning: nil, at: NSPoint(x: frame.minX, y: frame.maxY), in: self.tabStrip)
            }
        }
    }

    /// A tab's menu holds what a tab that is not showing may need: the agent control items, Stop Recording and
    /// Disconnect where they apply, Move Tab to New Window and Close Tab. Everything else is in the shown
    /// session's More menu.
    private func tabMenu(for id: UUID) -> NSMenu {
        let menu = NSMenu()
        let session = sessionTabs.session(for: id)
        func item(_ title: String, _ action: Selector) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = id
            return item
        }
        var recording: [NSMenuItem] = []
        if recordingCommand(for: session) == .stop { recording = [item("Stop Recording", #selector(stopRecording(_:)))] }
        add(
            [
                agentControlItems(for: id),
                recording,
                session?.canDisconnect == true ? [item("Disconnect", #selector(disconnectSession(_:)))] : [],
                [item("Move Tab to New Window", #selector(moveTabToNewWindow(_:))), item("Close Tab", #selector(closeTab(_:)))],
            ], to: menu)
        return menu
    }

    // MARK: Dragging tabs

    /// Drags a tab. Over the toolbar it is a picture of the tab, and dropped there it takes the place it was
    /// dropped at. Once it leaves the toolbar it is a window of its own that follows the pointer, and becomes a
    /// tab again if it comes back. No view takes the drop: this window places the tab when the drag ends.
    private func beginDrag(of id: UUID, with event: NSEvent) {
        guard let index = tabs.firstIndex(where: { $0.id == id }), let frame = tabStripLayout.frame(of: id),
            let session = sessionTabs.session(for: id)
        else { return }
        let tab = tabs[index]
        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setString(id.uuidString, forType: Self.tabType)
        let item = NSDraggingItem(pasteboardWriter: pasteboardItem)
        // A tab that shows only its icon drags with its title.
        let width = max(frame.width, SessionTabStrip.selectedMinimumTabWidth)
        let image = SessionTabStrip.dragImage(
            of: tab, isRecording: session.capture.recordingState.isWriting, size: CGSize(width: width, height: frame.height),
            scale: tabStrip.window?.backingScaleFactor ?? 2,
            isDark: tabStrip.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
        // The drag begins in the page and not in the strip: full screen keeps the toolbar in a window of its
        // own, which hides when the pointer leaves it and would end the drag.
        guard let window, let toolbarWindow = tabStrip.window else { return }
        let page = pageViewController.view
        let onScreen = toolbarWindow.convertToScreen(tabStrip.convert(frame.insetBy(dx: (frame.width - width) / 2, dy: 0), to: nil))
        item.setDraggingFrame(page.convert(window.convertFromScreen(onScreen), from: nil), contents: image)
        draggedTab = (id, session, index, selection, image)
        // A tab dropped outside the toolbar stays where it was dropped, in its new window.
        page.beginDraggingSession(with: [item], event: event, source: self).animatesToStartingPositionsOnCancelOrFail = false
    }

    /// The toolbar on screen, with the margin a dragged tab may stray into and stay a tab.
    private var tabZone: NSRect {
        guard let window else { return .zero }
        // Full screen keeps the toolbar in a window of its own. Otherwise it is the part above the content, also
        // while the strip is hidden because its last tab is the one being dragged.
        let ownToolbar = toolbarWindow.flatMap { $0 === window ? nil : $0.frame }
        let toolbar = ownToolbar ?? window.frame.divided(atDistance: window.contentLayoutRect.maxY, from: .minYEdge).remainder
        return toolbar.insetBy(dx: 0, dy: -Self.tearDistance)
    }

    /// Shows or hides the dragged tab's picture. A tab that is a window needs none.
    private func setDragImage(_ image: NSImage?, in session: NSDraggingSession) {
        session.enumerateDraggingItems(options: [], for: nil, classes: [NSPasteboardItem.self], searchOptions: [:]) { item, _, _ in
            item.setDraggingFrame(item.draggingFrame, contents: image)
        }
    }

    func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
        // A session that closed during the drag has nothing left to move.
        guard let draggedTab, sessionTabs.session(for: draggedTab.id) === draggedTab.session, let window else { return }
        let id = draggedTab.id
        // A full screen window has no desktop around it to put a window on, and a tab that waits to ask for a
        // password would ask from a window that is still moving. Both keep the picture until the drop.
        guard !window.styleMask.contains(.fullScreen), !tabs.contains(where: { $0.id == id && $0.needsAttention }) else { return }
        let point = NSEvent.mouseLocation
        let isOverToolbar = tabZone.contains(point)
        if isOverToolbar == sessionTabs.isDetached(id), sessionTabs.canMove(id) {
            if isOverToolbar {
                sessionTabs.attach(id, at: dropIndex(of: id, at: point))
            } else {
                sessionTabs.detach(id, at: point)
            }
            setDragImage(isOverToolbar ? draggedTab.image : nil, in: session)
        }
        guard !isOverToolbar else { return }
        let ownWindow = NSApplication.shared.windows.lazy.compactMap { $0.delegate as? TabWindowController }.first { $0.detachedTab == id }
        ownWindow?.moveTitle(to: point)
    }

    /// Moves the window so that its title is under a screen point: past the window buttons and halfway down
    /// the toolbar.
    func moveTitle(to point: NSPoint) {
        guard let window else { return }
        window.setFrameTopLeftPoint(NSPoint(x: point.x - 150, y: point.y + (window.frame.height - window.contentLayoutRect.height) / 2))
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        guard let draggedTab else { return }
        self.draggedTab = nil
        let id = draggedTab.id
        guard sessionTabs.session(for: id) === draggedTab.session else { return }
        let point = NSEvent.mouseLocation
        if NSEvent.pressedMouseButtons & 1 != 0 {
            // Escape ends the drag with the button still down, and the tab goes back where it was.
            sessionTabs.restore(id, at: draggedTab.index, showing: draggedTab.shown)
        } else if tabZone.contains(point) {
            sessionTabs.attach(id, at: dropIndex(of: id, at: point))
        } else {
            // A tab that is a window already stays where it is.
            sessionTabs.detach(id, at: point)
        }
    }

    /// The place a tab dropped at a screen point takes among the other tabs: before the first one whose middle
    /// is past the pointer, or nil for the place after the last.
    private func dropIndex(of id: UUID, at point: NSPoint) -> Int? {
        guard let toolbarWindow = tabStrip.window, !tabStrip.isHiddenOrHasHiddenAncestor else { return nil }
        let x = tabStrip.convert(toolbarWindow.convertPoint(fromScreen: point), from: nil).x
        return tabs.filter { $0.id != id }.firstIndex { tab in tabStripLayout.frame(of: tab.id).map { x < $0.midX } ?? false }
    }

    // MARK: Search

    @objc private func searchChanged(_ sender: NSSearchField) {
        updateSearchWidth()
        connectionsViewController?.searchText = sender.stringValue
    }

    /// The field is a button until it has the keyboard or a filter. In a compact toolbar a filter that is
    /// not being edited keeps a short field, so the tabs fit beside it.
    private var searchFieldWidth: CGFloat {
        let field = searchToolbarItem.searchField
        if field.currentEditor() != nil { return Self.expandedSearchWidth }
        if field.stringValue.isEmpty { return Self.collapsedSearchWidth }
        return isCompact ? Self.compactFilterWidth : Self.expandedSearchWidth
    }

    private func updateSearchWidth() {
        if searchFieldWidth != searchWidth.constant { updateChrome() }
    }

    /// Clears the search and closes the field when the page changes.
    private func resetSearch() {
        let field = searchToolbarItem.searchField
        let editing = field.currentEditor() != nil
        field.stringValue = ""
        connectionsViewController?.searchText = ""
        if editing { searchToolbarItem.endSearchInteraction() }
        updateSearchWidth()
    }

    /// Escape in the empty search field closes it. With text in it, the field clears the text first.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.cancelOperation(_:)), control.stringValue.isEmpty else { return false }
        window?.makeFirstResponder(connectionsViewController?.initialFirstResponder)
        return true
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        // Collapse once the field has given up the keyboard, unless a filter is active.
        Task { @MainActor [weak self] in
            guard let self, searchToolbarItem.searchField.currentEditor() == nil else { return }
            updateSearchWidth()
            if searchToolbarItem.searchField.stringValue.isEmpty { searchToolbarItem.endSearchInteraction() }
        }
    }

    // MARK: Window

    func windowDidBecomeKey(_ notification: Notification) {
        connectionsViewController?.refreshDates()
    }

    func windowDidBecomeMain(_ notification: Notification) { updateTabMenuItems() }
    func windowDidResignMain(_ notification: Notification) {
        for item in Self.tabMenuItems { item.isHidden = true }
    }

    /// Closing a tab's own window closes the tab, which closes the window.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let detachedTab else { return true }
        close(detachedTab)
        return false
    }

    /// A tab's own window closes for good, and lets go of a session that returned to the main window.
    func windowWillClose(_ notification: Notification) {
        guard detachedTab != nil else { return }
        showPage(nil)
        for page in pageViewController.children { page.removeFromParent() }
    }

    /// The toolbar hides in full screen and slides in when the pointer reaches the top of the screen.
    func window(
        _ window: NSWindow,
        willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions = []
    ) -> NSApplication.PresentationOptions {
        proposedOptions.union([.fullScreen, .autoHideMenuBar, .autoHideToolbar])
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        closeCallout()
        selectedSession?.windowWillTransition()
    }
    func windowWillExitFullScreen(_ notification: Notification) { selectedSession?.windowWillTransition() }
    func windowDidEnterFullScreen(_ notification: Notification) {
        selectedSession?.windowDidTransition()
        reportToolbarReveal()
    }
    func windowDidExitFullScreen(_ notification: Notification) {
        selectedSession?.windowDidTransition()
        reportToolbarReveal()
    }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { selectedSession?.windowDidTransition() }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { selectedSession?.windowDidTransition() }
    func windowDidEndLiveResize(_ notification: Notification) { selectedSession?.windowDidChangeSize() }
    func windowDidChangeScreen(_ notification: Notification) { selectedSession?.windowDidChangeSize() }

    /// AppKit sends this after every event. The search field takes the keyboard and the remote display
    /// changes without a notification of their own, so both are compared here with what the toolbar shows.
    func windowDidUpdate(_ notification: Notification) {
        updateSearchWidth()
        updateCaptureControls()
    }

    /// Crossing `compactWidth` changes which controls the toolbar holds.
    func windowDidResize(_ notification: Notification) {
        if isCompact != shownCompact { updateChrome() }
    }

    // MARK: Toolbar

    private func configureToolbarItems() {
        tabStrip.rootView = SessionTabStrip(
            tabs: sessionTabs,
            layout: tabStripLayout,
            onSelect: { [weak self] id in self?.select(id) },
            onClose: { [weak self] id in self?.close(id) },
            onStopRecording: { [weak self] id in
                guard let session = self?.sessionTabs.session(for: id) else { return }
                Task { await session.stopRecording() }
            },
            onShowMenu: { [weak self] id in self?.showTabMenu(forTab: id) }
        )
        tabStrip.sizingOptions = []
        tabStrip.safeAreaRegions = []
        tabStrip.translatesAutoresizingMaskIntoConstraints = false
        // The strip grows to its ideal width, then shrinks to fit the toolbar.
        NSLayoutConstraint.activate([
            tabStrip.heightAnchor.constraint(equalToConstant: SessionTabStrip.height),
            tabStrip.widthAnchor.constraint(greaterThanOrEqualToConstant: SessionTabStrip.minimumWidth),
            tabStripWidth,
        ])
        tabsToolbarItem.view = tabStrip
        // The strip draws its own track. The toolbar's glass belongs to the shown tab alone.
        tabsToolbarItem.isBordered = false
        tabsToolbarItem.label = "Tabs"
        tabsToolbarItem.visibilityPriority = .high

        // A button and not an image item, so it can draw pressed while the connections list shows
        // and carry an accessibility identifier.
        connectionsButton.image = NSImage(systemSymbolName: "list.bullet", accessibilityDescription: "Show Connections")
        connectionsButton.bezelStyle = .toolbar
        connectionsButton.setButtonType(.pushOnPushOff)
        connectionsButton.target = self
        connectionsButton.action = #selector(showHome(_:))
        connectionsButton.setAccessibilityIdentifier("showConnections")
        connectionsToolbarItem.view = connectionsButton
        connectionsButton.setAccessibilityLabel("Show Connections")
        connectionsToolbarItem.label = "Show Connections"
        connectionsToolbarItem.toolTip = "Show Connections"
        connectionsToolbarItem.visibilityPriority = .high

        agentButton.sizingOptions = .intrinsicContentSize
        agentToolbarItem.view = agentButton
        agentToolbarItem.label = "Agent Control"
        agentToolbarItem.visibilityPriority = .high

        captureControl.segmentCount = 3
        captureControl.trackingMode = .selectAny
        for (segment, (symbol, title)) in [("keyboard", "Capture Keyboard"), ("camera", "Take Screenshot")].enumerated() {
            captureControl.setImage(NSImage(systemSymbolName: symbol, accessibilityDescription: title), forSegment: segment)
            captureControl.setToolTip(title, forSegment: segment)
        }
        for segment in 0..<3 { captureControl.setWidth(38, forSegment: segment) }
        captureControl.target = self
        captureControl.action = #selector(captureControlClicked(_:))
        captureControl.setAccessibilityIdentifier("captureControls")
        captureToolbarItem.view = captureControl
        captureToolbarItem.label = "Capture"

        let field = searchToolbarItem.searchField
        field.setAccessibilityIdentifier("connectionsSearch")
        field.placeholderString = "Search"
        field.target = self
        field.action = #selector(searchChanged(_:))
        field.delegate = self
        // The item keeps an open field at least this wide for as long as the search lasts, so it is the short
        // width. `searchWidth` widens the field past it.
        searchToolbarItem.preferredWidthForSearchField = Self.compactFilterWidth
        searchWidth.priority = .init(500)
        searchWidth.isActive = true

        moreToolbarItem.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: "More")
        moreToolbarItem.label = "More"
        moreToolbarItem.toolTip = "More"
        moreToolbarItem.showsIndicator = true
        moreToolbarItem.menu.delegate = self
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        detachedTab != nil
            ? [.flexibleSpace, Self.agentItem, Self.captureItem, Self.moreItem]
            : [
                Self.connectionsItem, Self.tabsItem, .flexibleSpace,
                Self.agentItem, Self.captureItem, Self.searchItem, Self.moreItem,
            ]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch itemIdentifier {
        case Self.tabsItem: tabsToolbarItem
        case Self.connectionsItem: connectionsToolbarItem
        case Self.agentItem: agentToolbarItem
        case Self.captureItem: captureToolbarItem
        case Self.searchItem: searchToolbarItem
        case Self.moreItem: moreToolbarItem
        default: nil
        }
    }
}

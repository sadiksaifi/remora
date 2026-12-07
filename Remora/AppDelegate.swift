import AppKit
import RemoraControl
import RemoraCore
import SwiftUI
import os

@main @MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var mainWindowController: TabWindowController?
    /// The windows of the tabs that left the main window.
    private var tabWindowControllers: [SessionTabs.Window: TabWindowController] = [:]
    private let updater = AppUpdater()
    private lazy var settings = NSHostingSceneRepresentation { [updater] in Settings { SettingsView(updater: updater.sparkle) } }
    private var statusMenu: StatusMenu?
    private var shortcutsWindow: NSWindow?
    private var sessionTabs: SessionTabs?
    private var commandLineController: CommandLineController?
    private var configurationErrors: [String: String] = [:]
    private var terminationPending = false
    /// The command line launches Remora this way: no window and no Dock icon, only the menu bar icon.
    private static let launchedInBackground = CommandLine.arguments.contains("--cli-background")
    #if DEBUG
    private var rendererDemo: RendererDemo?
    private var shortcutCaptureDemo: ShortcutCaptureDemo?
    #endif

    static func main() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        application.setActivationPolicy(launchedInBackground ? .accessory : .regular)
        withExtendedLifetime(delegate) {
            application.run()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.addSceneRepresentation(settings)
        do {
            #if DEBUG
            if CommandLine.arguments.contains("--shortcut-capture-demo") {
                configureMenu()
                shortcutCaptureDemo = ShortcutCaptureDemo(renderer: try FrameRenderer())
                return
            }
            #endif
            let identity = AppIdentity.current
            let connectionStore = try ConnectionStore(
                fileURL: identity.configurationDirectory.appending(path: "connections.json"), schema: AppSettings.schema(for: "connections"),
                legacyURL: identity.supportDirectory.appending(path: "connections.json"),
                stateURL: identity.supportDirectory.appending(path: "connection-state.json"))
            let credentialStore = CredentialStore(service: AppIdentity.current.bundleIdentifier)
            let sessionTabs = SessionTabs(connectionStore: connectionStore, credentialStore: credentialStore)
            self.sessionTabs = sessionTabs
            AppSettings.setUpdater(updater.sparkle)
            try? AppSettings.reload()
            updater.start()
            let windowController = TabWindowController(
                connectionStore: connectionStore,
                credentialStore: credentialStore,
                sessionTabs: sessionTabs
            )
            mainWindowController = windowController
            windowController.onMoveToNewWindow = { [weak self] id, point in self?.moveToNewWindow(id, at: point) }
            sessionTabs.onSelectionChange = { [weak self] window, selection in self?.show(selection, in: window) }
            sessionTabs.onShow = { [weak self] window in self?.showWindow(window) }
            configureMenu()
            statusMenu = StatusMenu(
                sessionTabs: sessionTabs,
                windowController: windowController,
                updater: updater,
                onOpen: { [weak self] in self?.showMainWindow() },
                onShowTab: { [weak self] id in
                    guard let self, let window = sessionTabs.window(of: id) else { return }
                    showWindow(window)
                    controller(for: window)?.select(id)
                },
                onShowSettings: { [weak self] in self?.showSettings(nil) }
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowWillClose(_:)), name: NSWindow.willCloseNotification, object: nil
            )
            let controller = CommandLineController(sessions: sessionTabs, connectionStore: connectionStore, credentialStore: credentialStore)
            commandLineController = controller
            Task {
                do { try await controller.start() } catch {
                    Logger(subsystem: "com.peblon.remora", category: "Control").error(
                        "Control listener failed: \(error.localizedDescription, privacy: .public)")
                }
            }
            if !Self.launchedInBackground {
                showMainWindow()
                Task { reportConfigurationErrors() }
            }
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "RemoraRendererDemo") {
                rendererDemo = RendererDemo(renderer: try FrameRenderer())
                rendererDemo?.showWindow(nil)
            }
            #endif
        } catch {
            configureMenu()
            NSApplication.shared.presentError(error)
            NSApplication.shared.terminate(nil)
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        reportConfigurationErrors()
    }

    private func reportConfigurationErrors() {
        guard let sessionTabs else { return }
        checkConfiguration("settings") { try AppSettings.reload() }
        checkConfiguration("connections") { try sessionTabs.reloadConnections() }
    }

    private func checkConfiguration(_ name: String, reload: () throws -> Void) {
        do {
            try reload()
            configurationErrors[name] = nil
        } catch {
            guard configurationErrors[name] != error.localizedDescription else { return }
            configurationErrors[name] = error.localizedDescription
            NSApplication.shared.presentError(error)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let sessionTabs else { return .terminateNow }
        guard !terminationPending else { return .terminateLater }
        guard confirmQuit() else { return .terminateCancel }
        terminationPending = true
        Task { @MainActor in
            await sessionTabs.prepareToQuit()
            await commandLineController?.stop()
            if terminationPending {
                terminationPending = false
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        // Writers have their own eight-second cancellation deadline. This is the app-level bound.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(10))
            if terminationPending {
                let log = Logger(subsystem: "com.peblon.remora", category: "Capture")
                for url in sessionTabs.unfinishedCaptureURLs {
                    log.error(
                        "Quit timed out finishing \(url.path, privacy: .public). The reserved file and a hidden .Remora-*.partial.mov may remain in its folder."
                    )
                }
                terminationPending = false
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }

    /// Asks before quitting ends live sessions. Returns true to quit.
    private func confirmQuit() -> Bool {
        guard let sessionTabs else { return true }
        let live = sessionTabs.liveCount
        guard live > 0 else { return true }
        let alert = NSAlert()
        alert.messageText = "Quit \(AppIdentity.current.name) and disconnect \(live) \(live == 1 ? "session" : "sessions")?"
        if sessionTabs.isRecording { alert.informativeText = "Recordings in progress are saved." }
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        // Quit Remora in the menu bar menu can run with no window open.
        NSApplication.shared.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    func applicationWillTerminate(_ notification: Notification) {
        #if DEBUG
        rendererDemo?.stop()
        #endif
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return true
    }

    @objc private func newConnection(_ sender: Any?) {
        showMainWindow()
        mainWindowController?.newConnection(sender)
    }

    @objc private func showSettings(_ sender: Any?) {
        // SwiftUI may show the window later, so the Dock icon can't wait to find it.
        NSApplication.shared.setActivationPolicy(.regular)
        settings.environment.openSettings()
        NSApplication.shared.activate()
    }

    @objc private func showHelp(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "\(AppIdentity.current.name) Help"
        alert.informativeText = """
            Double-click a connection to open it in a tab. Each connection has at most one tab.

            Drag a tab out of the toolbar to give it a window of its own, or onto another window's toolbar to move it there. Closing that window returns its tabs to the main window.

            When the remote computer has several displays, a tab shows one. Choose it from the More menu in the toolbar.

            Help > Keyboard Shortcuts lists the shortcuts that stay on this Mac while a session has the keyboard.
            """
        alert.runModal()
    }

    @objc private func showKeyboardShortcuts(_ sender: Any?) {
        if shortcutsWindow == nil {
            let content = NSHostingController(rootView: KeyboardShortcutsView())
            content.sizingOptions = .preferredContentSize
            let window = NSWindow(contentViewController: content)
            window.title = "Keyboard Shortcuts"
            // A fixed list has nothing to gain from a resize or a zoom.
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.toolbar = NSToolbar()
            window.toolbarStyle = .unified
            window.isReleasedWhenClosed = false
            window.center()
            shortcutsWindow = window
        }
        shortcutsWindow?.makeKeyAndOrderFront(nil)
        updateActivationPolicy()
    }

    /// Shows the window with the connections list.
    @objc private func showConnections(_ sender: Any?) {
        showMainWindow()
        mainWindowController?.showHome(sender)
    }

    private func showMainWindow() {
        showWindow(.main)
    }

    // MARK: Tab windows

    private func controller(for window: SessionTabs.Window) -> TabWindowController? {
        window == .main ? mainWindowController : tabWindowControllers[window]
    }

    private func showWindow(_ window: SessionTabs.Window) {
        guard let controller = controller(for: window) else { return }
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        updateActivationPolicy()
        NSApplication.shared.activate()
    }

    /// Shows a window's selected page. A window other than the main one that has nothing to show has lost its
    /// last tab, and closes.
    private func show(_ selection: UUID?, in window: SessionTabs.Window) {
        if selection == nil, let emptied = tabWindowControllers.removeValue(forKey: window) {
            emptied.close()
        } else {
            controller(for: window)?.showPage(selection)
        }
    }

    /// Gives the tab a window of its own, the size of the window it leaves. A dropped tab's window has the tab
    /// under the pointer. Without a drop point the window sits a title bar's height down and right of the one
    /// it leaves, or up and left where the screen has no room, so it never covers that window exactly.
    private func moveToNewWindow(_ id: UUID, at point: NSPoint?) {
        guard let sessionTabs, let source = sessionTabs.window(of: id).flatMap(controller(for:)), let sourceWindow = source.window else { return }
        let isFullScreen = sourceWindow.styleMask.contains(.fullScreen)
        // A window's only tab already has the window to itself, so the window moves instead.
        guard source === mainWindowController || sessionTabs.tabs(in: source.tabWindow).count > 1 else {
            if let point, !isFullScreen { sourceWindow.setFrameTopLeftPoint(Self.topLeft(of: sourceWindow, withTabAt: point)) }
            return
        }
        let tabWindow = SessionTabs.Window()
        let controller = TabWindowController(sessionTabs: sessionTabs, tabWindow: tabWindow)
        controller.onMoveToNewWindow = { [weak self] id, point in self?.moveToNewWindow(id, at: point) }
        controller.onClose = { [weak self] in
            // A window that closed because it lost its last tab is gone from here already and has no tabs to return.
            guard let self, tabWindowControllers.removeValue(forKey: tabWindow) != nil else { return }
            sessionTabs.merge(tabWindow)
        }
        tabWindowControllers[tabWindow] = controller
        if let window = controller.window {
            if !isFullScreen { window.setContentSize(sourceWindow.contentLayoutRect.size) }
            if let point {
                window.setFrameTopLeftPoint(Self.topLeft(of: window, withTabAt: point))
            } else if isFullScreen {
                window.center()
            } else {
                let step = window.frame.height - window.contentLayoutRect.height
                var origin = NSPoint(x: sourceWindow.frame.minX + step, y: sourceWindow.frame.minY - step)
                if let visible = sourceWindow.screen?.visibleFrame, !visible.contains(NSRect(origin: origin, size: window.frame.size)) {
                    origin = NSPoint(x: sourceWindow.frame.minX - step, y: sourceWindow.frame.minY + step)
                }
                window.setFrameOrigin(origin)
            }
        }
        sessionTabs.move(id, to: tabWindow)
    }

    /// Where a window's top left corner goes so that its first tab is under the pointer: past the window buttons
    /// and halfway down the toolbar.
    private static func topLeft(of window: NSWindow, withTabAt point: NSPoint) -> NSPoint {
        NSPoint(x: point.x - 150, y: point.y + (window.frame.height - window.contentLayoutRect.height) / 2)
    }

    /// The Dock icon shows while the main window, a tab window, Settings or Keyboard Shortcuts is open, including minimized.
    private func updateActivationPolicy() {
        let windows = [mainWindowController?.window, NSApplication.shared.settingsWindow, shortcutsWindow] + tabWindowControllers.values.map(\.window)
        let windowOpen = windows.contains {
            guard let window = $0 else { return false }
            return window.isVisible || window.isMiniaturized
        }
        NSApplication.shared.setActivationPolicy(windowOpen ? .regular : .accessory)
    }

    /// A closing window is still visible here, so the policy updates once it has closed.
    @objc private func windowWillClose(_ notification: Notification) {
        Task { @MainActor in updateActivationPolicy() }
    }

    private func configureMenu() {
        let mainMenu = NSMenu()
        let appMenu = addMenu(AppIdentity.current.name, to: mainMenu)
        appMenu.addItem(withTitle: "About \(AppIdentity.current.name)", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        if let checkForUpdates = updater.makeMenuItem() { appMenu.addItem(checkForUpdates) }
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Settings…", action: #selector(showSettings(_:)), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        let services = NSMenu(title: "Services")
        let servicesItem = appMenu.addItem(withTitle: "Services", action: nil, keyEquivalent: "")
        servicesItem.submenu = services
        NSApplication.shared.servicesMenu = services
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide \(AppIdentity.current.name)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit \(AppIdentity.current.name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let fileMenu = addMenu("File", to: mainMenu)
        fileMenu.addItem(withTitle: "New Connection…", action: #selector(newConnection(_:)), keyEquivalent: "n").target = self
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Connect", action: #selector(ConnectionsViewController.connect(_:)), keyEquivalent: "o")
        fileMenu.addItem(withTitle: "Edit Connection…", action: #selector(ConnectionsViewController.editConnection(_:)), keyEquivalent: "")
        fileMenu.addItem(withTitle: "Duplicate", action: #selector(ConnectionsViewController.duplicateConnection(_:)), keyEquivalent: "d")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        let editMenu = addMenu("Edit", to: mainMenu)
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        let delete = editMenu.addItem(
            withTitle: "Delete",
            action: #selector(ConnectionsViewController.delete(_:)),
            keyEquivalent: String(UnicodeScalar(NSBackspaceCharacter)!)
        )
        delete.keyEquivalentModifierMask = .command
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Find…", action: #selector(TabWindowController.startSearch(_:)), keyEquivalent: "f")

        let viewMenu = addMenu("View", to: mainMenu)
        let fullScreen = viewMenu.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.command, .control]
        viewMenu.addItem(.separator())
        for item in TabWindowController.makeZoomItems() { viewMenu.addItem(item) }
        viewMenu.addItem(.separator())
        let arrows = [NSRightArrowFunctionKey, NSLeftArrowFunctionKey].map { String(UnicodeScalar(UInt16($0))!) }
        viewMenu.addItem(withTitle: "Show Next Display", action: #selector(TabWindowController.showNextDisplay(_:)), keyEquivalent: arrows[0])
            .keyEquivalentModifierMask = [.control, .option, .command]
        viewMenu.addItem(withTitle: "Show Previous Display", action: #selector(TabWindowController.showPreviousDisplay(_:)), keyEquivalent: arrows[1])
            .keyEquivalentModifierMask = [.control, .option, .command]

        // While a connected desktop has the keyboard, only Cmd-Q, Ctrl-Cmd-F, and the
        // Ctrl-Option-Cmd shortcuts stay local. Other shortcuts here act once it is released.
        let localChord: NSEvent.ModifierFlags = [.control, .option, .command]
        let sessionMenu = addMenu("Session", to: mainMenu)
        sessionMenu.addItem(withTitle: "Disconnect", action: #selector(TabWindowController.disconnectSession(_:)), keyEquivalent: "")
        sessionMenu.addItem(withTitle: "Reconnect", action: #selector(TabWindowController.reconnectSession(_:)), keyEquivalent: "r")
        sessionMenu.addItem(.separator())
        sessionMenu.addItem(withTitle: "Send Ctrl-Alt-Delete", action: #selector(TabWindowController.sendCtrlAltDelete(_:)), keyEquivalent: "")
        sessionMenu.addItem(.separator())
        for item in TabWindowController.makeKeyboardItems() { sessionMenu.addItem(item) }
        sessionMenu.addItem(
            withTitle: "Release Keyboard Capture",
            action: #selector(TabWindowController.releaseKeyboardCapture(_:)),
            keyEquivalent: "\u{1b}"
        ).keyEquivalentModifierMask = localChord
        sessionMenu.addItem(.separator())
        for item in TabWindowController.makeCaptureItems() { sessionMenu.addItem(item) }
        sessionMenu.addItem(.separator())
        sessionMenu.addItem(withTitle: "Take Over", action: #selector(TabWindowController.toggleAgentControl(_:)), keyEquivalent: "")
        sessionMenu.addItem(withTitle: "Stop Agent Control", action: #selector(TabWindowController.stopAgentControl(_:)), keyEquivalent: "")
        sessionMenu.addItem(withTitle: "Stop All Agent Control", action: #selector(TabWindowController.stopAllAgentControl(_:)), keyEquivalent: "")
        sessionMenu.addItem(.separator())
        sessionMenu.addItem(withTitle: "Close Tab", action: #selector(TabWindowController.closeTab(_:)), keyEquivalent: "w")
            .keyEquivalentModifierMask = localChord

        let windowMenu = addMenu("Window", to: mainMenu)
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        let connections = windowMenu.addItem(withTitle: "Connections", action: #selector(showConnections(_:)), keyEquivalent: "h")
        connections.keyEquivalentModifierMask = localChord
        connections.target = self
        windowMenu.addItem(withTitle: "Show Previous Tab", action: #selector(TabWindowController.showPreviousTab(_:)), keyEquivalent: "[")
            .keyEquivalentModifierMask = localChord
        windowMenu.addItem(withTitle: "Show Next Tab", action: #selector(TabWindowController.showNextTab(_:)), keyEquivalent: "]")
            .keyEquivalentModifierMask = localChord
        windowMenu.addItem(withTitle: "Move Tab to New Window", action: #selector(TabWindowController.moveTabToNewWindow(_:)), keyEquivalent: "")
        for item in TabWindowController.tabMenuItems { windowMenu.addItem(item) }
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        NSApplication.shared.windowsMenu = windowMenu

        let helpMenu = addMenu("Help", to: mainMenu)
        helpMenu.addItem(withTitle: "\(AppIdentity.current.name) Help", action: #selector(showHelp(_:)), keyEquivalent: "?").target = self
        helpMenu.addItem(withTitle: "Keyboard Shortcuts", action: #selector(showKeyboardShortcuts(_:)), keyEquivalent: "").target = self
        NSApplication.shared.helpMenu = helpMenu
        NSApplication.shared.mainMenu = mainMenu
    }

    private func addMenu(_ title: String, to mainMenu: NSMenu) -> NSMenu {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        item.submenu = menu
        mainMenu.addItem(item)
        return menu
    }
}

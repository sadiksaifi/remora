import AppKit
import RemoraControl
import RemoraCore

/// The menu bar icon and its menu, present while Remora runs. The menu lists the open tabs, then the app items.
/// It is built each time it opens, so it costs nothing while closed.
/// While an agent controls a session, the icon sits on the screen sharing purple and names the agent at first.
@MainActor
final class StatusMenu: NSObject, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let sessionTabs: SessionTabs
    /// Owns the agent control actions and their validation, which work while its window is closed.
    private let windowController: TabWindowController
    private let updater: AppUpdater
    private let onOpen: () -> Void
    private let onShowTab: (UUID) -> Void
    private let onShowSettings: () -> Void
    private static let dotConfiguration = NSImage.SymbolConfiguration(pointSize: 7, weight: .regular)
    private var badge = AgentControlBadge()
    /// The name in the pill, kept while it slides away.
    private var shownAgent = ""
    /// How far the name shows, from 0 (icon only) to 1.
    private var reveal: CGFloat = 0
    private var revealTarget: CGFloat = 0
    private var revealTask: Task<Void, Never>?
    private var deadlineTask: Task<Void, Never>?
    private var scheduledDeadline: ContinuousClock.Instant?
    /// The menu bar turns light or dark with the wallpaper, and the purple follows it.
    private var appearanceObservation: NSKeyValueObservation?
    /// The appearance the icon was last drawn for.
    private var iconAppearance: NSAppearance.Name?

    init(
        sessionTabs: SessionTabs,
        windowController: TabWindowController,
        updater: AppUpdater,
        onOpen: @escaping () -> Void,
        onShowTab: @escaping (UUID) -> Void,
        onShowSettings: @escaping () -> Void
    ) {
        self.sessionTabs = sessionTabs
        self.windowController = windowController
        self.updater = updater
        self.onOpen = onOpen
        self.onShowTab = onShowTab
        self.onShowSettings = onShowSettings
        super.init()
        observeTabs()
        appearanceObservation = statusItem.button?.observe(\.effectiveAppearance) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.appearanceDidChange() }
        }
        updater.onUpdateWaitingChange = { [weak self] in self?.updateIcon() }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let tabs = sessionTabs.tabs
        if tabs.isEmpty { menu.addItem(withTitle: "No Sessions", action: nil, keyEquivalent: "") }
        for tab in tabs { menu.addItem(sessionItem(for: tab)) }
        menu.addItem(.separator())
        addItem("Open \(AppIdentity.current.name)", #selector(open(_:)), to: menu)
        menu.addItem(
            withTitle: "Stop All Agent Control", action: #selector(TabWindowController.stopAllAgentControl(_:)),
            keyEquivalent: ""
        ).target = windowController
        menu.addItem(.separator())
        addItem("Settings…", #selector(showSettings(_:)), key: ",", to: menu)
        if let checkForUpdates = updater.makeMenuItem() { menu.addItem(checkForUpdates) }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit \(AppIdentity.current.name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            .target = NSApplication.shared
    }

    /// The tab's name, state and starter, with a submenu of the actions that apply to it.
    private func sessionItem(for tab: SessionTabs.Tab) -> NSMenuItem {
        let item = NSMenuItem(title: tab.title, action: nil, keyEquivalent: "")
        let state = tab.control == .paused ? "Paused" : tab.state.statusTitle
        item.subtitle = "\(state) · Started by \(sessionTabs.session(for: tab.id)?.startedBy ?? "you")"
        if tab.control == .idle {
            item.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(Self.dotConfiguration.applying(.init(paletteColors: [tab.state.statusColor])))
        } else {
            item.tag = tab.control == .active ? Self.activeAgentTag : Self.inactiveAgentTag
            item.image = Self.agentMarker(item, highlighted: false)
            item.image?.accessibilityDescription = tab.control.agentStatus(tab.agentName)
        }
        // The image carries the session state, so it shows even where macOS hides menu item images.
        if #available(macOS 27, *) { item.preferredImageVisibility = .visible }
        let submenu = NSMenu()
        addItem("Show", #selector(showTab(_:)), for: tab.id, to: submenu)
        let agentItems = windowController.agentControlItems(for: tab.id)
        if !agentItems.isEmpty { submenu.addItem(.separator()) }
        for agentItem in agentItems { submenu.addItem(agentItem) }
        if tab.state.isLive {
            submenu.addItem(.separator())
            addItem("Disconnect", #selector(disconnect(_:)), for: tab.id, to: submenu)
        }
        item.submenu = submenu
        return item
    }

    // MARK: Agent badge

    private func observeTabs() {
        let tabs = withObservationTracking {
            sessionTabs.tabs
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeTabs() }
        }
        badge.update(tabs.map { .init(id: $0.id, control: $0.control, owner: $0.controlOwner, agent: $0.agentName) }, at: .now)
        badgeDidChange()
    }

    /// Wakes when the name's time is up, and slides the name in or out to match the badge.
    /// Tab changes that leave the badge as it was keep the running timer and animation.
    private func badgeDidChange() {
        if badge.deadline != scheduledDeadline {
            scheduledDeadline = badge.deadline
            deadlineTask?.cancel()
            if let deadline = badge.deadline {
                deadlineTask = Task { [weak self] in
                    try? await Task.sleep(until: deadline)
                    guard !Task.isCancelled, let self else { return }
                    badge.advance(to: .now)
                    badgeDidChange()
                }
            }
        }
        if let agent = badge.announcedAgent { shownAgent = agent }
        let target: CGFloat = badge.announcedAgent == nil ? 0 : 1
        if !badge.isTinted {
            revealTask?.cancel()
            revealTask = nil
            reveal = 0
            revealTarget = 0
        } else if target != revealTarget {
            revealTarget = target
            return animateReveal(to: target)
        }
        // A running animation draws the new name or tint on its next frame.
        if revealTask == nil { updateIcon() }
    }

    /// Grows or shrinks the pill over a quarter second. Reduce Motion shows or hides the name at once.
    private func animateReveal(to target: CGFloat) {
        revealTask?.cancel()
        revealTask = nil
        guard reveal != target, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            reveal = target
            updateIcon()
            return
        }
        let from = reveal
        let start = ContinuousClock.now
        revealTask = Task { [weak self] in
            while !Task.isCancelled, let self {
                let progress = min(1, (ContinuousClock.now - start) / Self.revealDuration)
                // Ease out, so the pill settles into its size.
                reveal = from + (target - from) * (1 - pow(1 - progress, 3))
                updateIcon()
                if progress >= 1 {
                    revealTask = nil
                    return
                }
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    private static let revealDuration: Duration = .milliseconds(250)

    /// Setting the button's image notifies the appearance observer again, even when the appearance stays the same.
    /// Redrawing only for a new appearance keeps that from becoming a loop that holds a CPU core.
    private func appearanceDidChange() {
        let appearance = statusItem.button?.effectiveAppearance.name
        guard appearance != iconAppearance else { return }
        iconAppearance = appearance
        updateIcon()
    }

    private func updateIcon() {
        let icon = Self.barIcon(marked: updater.updateWaiting)
        guard badge.isTinted, let icon else {
            statusItem.button?.image = icon
            return
        }
        let image = Self.agentPill(icon: icon, agent: shownAgent, reveal: reveal)
        let agents = sessionTabs.tabs.filter { $0.control == .active }.map(\.agentName)
        image.accessibilityDescription = "\(icon.accessibilityDescription ?? ""), \(ListFormatter.localizedString(byJoining: agents)) in control"
        statusItem.button?.image = image
    }

    /// The purple of the system's screen capture indicator, because an agent that watches and drives a screen shares it.
    /// The menu bar lightens what it draws, so these values show as the indicator's #7B7AEE on a dark menu bar
    /// and #6B69D0 on a light one.
    private static let screenSharingPurple = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua, .vibrantLight, .vibrantDark]).map { [.darkAqua, .vibrantDark].contains($0) } ?? true
            ? NSColor(srgbRed: 0x63 / 255, green: 0x62 / 255, blue: 0xF0 / 255, alpha: 1)
            : NSColor(srgbRed: 0x53 / 255, green: 0x51 / 255, blue: 0xCD / 255, alpha: 1)
    }

    private static let maxNameWidth: CGFloat = 120

    /// The bar icon in white on a purple rounded rectangle, with the agent's name after it as far as `reveal` shows it.
    private static func agentPill(icon: NSImage, agent: String, reveal: CGFloat) -> NSImage {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let name = NSAttributedString(
            string: agent,
            attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white.withAlphaComponent(reveal),
                .paragraphStyle: paragraph,
            ])
        let padding: CGFloat = 5
        let gap: CGFloat = 4
        let height: CGFloat = 20
        // A long client name ends in an ellipsis, so the pill keeps its place in a full menu bar.
        let nameWidth = min(ceil(name.size().width), maxNameWidth)
        let width = ceil(padding * 2 + icon.size.width + (gap + nameWidth) * reveal)
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { bounds in
            let pill = NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6)
            screenSharingPurple.setFill()
            pill.fill()
            pill.addClip()
            let iconRect = NSRect(origin: CGPoint(x: padding, y: (height - icon.size.height) / 2), size: icon.size)
            // The bar icon is a black template. Drawing it, then filling over it, makes it white.
            let white = NSImage(size: icon.size, flipped: false) { rect in
                icon.draw(in: rect)
                NSColor.white.set()
                rect.fill(using: .sourceAtop)
                return true
            }
            white.draw(in: iconRect)
            if reveal > 0 {
                let nameHeight = ceil(name.size().height)
                name.draw(in: NSRect(x: iconRect.maxX + gap, y: (height - nameHeight) / 2, width: nameWidth, height: nameHeight))
            }
            return true
        }
        image.isTemplate = false
        return image
    }

    /// The menu bar icon: the display symbol with the pointer over its lower right corner, as in the app icon.
    /// No system symbol pairs the two, so both are drawn into one template image.
    /// A dot in the upper right corner marks an update that waits for the user.
    private static func barIcon(marked: Bool) -> NSImage? {
        func symbol(_ name: String, _ pointSize: CGFloat, _ colors: [NSColor]) -> NSImage? {
            NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: pointSize, weight: .medium).applying(.init(paletteColors: colors)))
        }
        // The clear second color empties the screen, which the display symbol otherwise fills.
        guard let display = symbol("display", 13, [.black, .clear]), let pointer = symbol("pointer.arrow", 8, [.black]) else { return nil }
        let gap: CGFloat = 1
        let pointerRect = NSRect(origin: CGPoint(x: 10.5, y: gap), size: pointer.size)
        let displayRect = NSRect(origin: CGPoint(x: 0, y: pointerRect.maxY + 6 - display.size.height), size: display.size)
        let image = NSImage(size: displayRect.union(pointerRect.insetBy(dx: -gap, dy: -gap)).size, flipped: false) { _ in
            display.draw(in: displayRect)
            // Erase a ring around the pointer so it stays apart from the display at menu bar size.
            for step in 0..<8 {
                let angle = CGFloat(step) * .pi / 4
                pointer.draw(in: pointerRect.offsetBy(dx: gap * cos(angle), dy: gap * sin(angle)), from: .zero, operation: .destinationOut, fraction: 1)
            }
            pointer.draw(in: pointerRect)
            if marked {
                let dot = NSRect(x: displayRect.maxX - 5, y: displayRect.maxY - 5, width: 5, height: 5)
                NSColor.black.setFill()
                NSGraphicsContext.current?.compositingOperation = .destinationOut
                NSBezierPath(ovalIn: dot.insetBy(dx: -gap, dy: -gap)).fill()
                NSGraphicsContext.current?.compositingOperation = .sourceOver
                NSBezierPath(ovalIn: dot).fill()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = marked ? "\(AppIdentity.current.name), update available" : AppIdentity.current.name
        return image
    }

    private static let activeAgentTag = 1
    private static let inactiveAgentTag = 2

    /// Blue while the agent has control, gray otherwise, and white on the highlighted row.
    private static func agentMarker(_ item: NSMenuItem, highlighted: Bool) -> NSImage? {
        let color: NSColor = highlighted ? .white : item.tag == activeAgentTag ? .systemBlue : .systemGray
        return NSImage(systemSymbolName: "pointer.arrow.motionlines", accessibilityDescription: item.image?.accessibilityDescription)?
            .withSymbolConfiguration(.init(paletteColors: [color]))
    }

    func menu(_ menu: NSMenu, willHighlight highlighted: NSMenuItem?) {
        for item in menu.items where item.tag == Self.activeAgentTag || item.tag == Self.inactiveAgentTag {
            item.image = Self.agentMarker(item, highlighted: item === highlighted)
        }
    }

    private func addItem(_ title: String, _ action: Selector, key: String = "", for id: UUID? = nil, to menu: NSMenu) {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
        item.target = self
        item.representedObject = id
    }

    @objc private func open(_ sender: NSMenuItem) { onOpen() }
    @objc private func showSettings(_ sender: NSMenuItem) { onShowSettings() }

    @objc private func showTab(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        onShowTab(id)
    }

    @objc private func disconnect(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        sessionTabs.disconnect(id)
    }
}
